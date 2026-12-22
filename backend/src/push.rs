//! Mobile push through Firebase Cloud Messaging (HTTP v1).
use anyhow::Context;
use chrono::{DateTime, Duration, Utc};
use futures_util::{stream, StreamExt};
use jsonwebtoken::{encode, Algorithm, EncodingKey, Header};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::Mutex;
use uuid::Uuid;

use crate::AppState;

#[derive(Deserialize)]
struct Account {
    project_id: String,
    client_email: String,
    private_key: String,
    token_uri: String,
}

pub struct Push {
    account: Account,
    key: EncodingKey,
    api: String,
    http: reqwest::Client,
    access: Mutex<Option<(String, DateTime<Utc>)>>,
}

impl Push {
    pub fn from_file(path: &str, api: Option<String>) -> anyhow::Result<Self> {
        let text = std::fs::read_to_string(path).with_context(|| format!("reading {path}"))?;
        let account: Account = serde_json::from_str(&text).context("FCM_SERVICE_ACCOUNT")?;
        Ok(Self {
            key: EncodingKey::from_rsa_pem(account.private_key.as_bytes())?,
            account,
            api: api.unwrap_or_else(|| "https://fcm.googleapis.com".into()),
            http: reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(10))
                .build()?,
            access: Mutex::default(),
        })
    }

    async fn access_token(&self) -> anyhow::Result<String> {
        let mut cached = self.access.lock().await;
        let now = Utc::now();
        if let Some((token, expires)) = &*cached {
            if *expires > now {
                return Ok(token.clone());
            }
        }
        let claims = json!({
            "iss": self.account.client_email,
            "scope": "https://www.googleapis.com/auth/firebase.messaging",
            "aud": self.account.token_uri,
            "iat": now.timestamp(),
            "exp": now.timestamp() + 3600,
        });
        let assertion = encode(&Header::new(Algorithm::RS256), &claims, &self.key)?;
        let reply: Value = self
            .http
            .post(&self.account.token_uri)
            .form(&[
                ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
                ("assertion", &assertion),
            ])
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let token = reply["access_token"]
            .as_str()
            .context("no access_token")?
            .to_owned();
        *cached = Some((token.clone(), now + Duration::minutes(50)));
        Ok(token)
    }

    /// Returns false when the device token is no longer valid.
    async fn send(&self, device: &str, note: &Note) -> anyhow::Result<bool> {
        let url = format!(
            "{}/v1/projects/{}/messages:send",
            self.api, self.account.project_id
        );
        let data = json!({
            "channel_id": note.channel_id.map(|c| c.to_string()).unwrap_or_default(),
            "workspace_id": note.workspace_id.to_string(),
        });
        let res = self
            .http
            .post(url)
            .bearer_auth(self.access_token().await?)
            .json(&json!({ "message": {
                "token": device,
                "notification": { "title": note.title, "body": note.body },
                "data": data,
                "android": { "priority": "HIGH" },
                "apns": { "payload": { "aps": { "sound": "default" } } },
            }}))
            .send()
            .await?;
        if res.status() == reqwest::StatusCode::NOT_FOUND {
            return Ok(false);
        }
        res.error_for_status()?;
        Ok(true)
    }
}

pub struct Note {
    pub workspace_id: Uuid,
    pub channel_id: Option<Uuid>,
    pub title: String,
    pub body: String,
}

/// Best effort, in the background: a failed push must never fail the message itself.
pub fn notify(st: &AppState, users: Vec<Uuid>, note: Note) {
    if st.cfg.push.is_none() || users.is_empty() {
        return;
    }
    let st = st.clone();
    tokio::spawn(async move {
        let Some(push) = &st.cfg.push else { return };
        let devices: Vec<String> =
            sqlx::query_scalar("SELECT token FROM device_tokens WHERE user_id = ANY($1)")
                .bind(&users)
                .fetch_all(&st.db)
                .await
                .unwrap_or_default();
        // Several at a time: one by one, the last of a large channel would hear minutes later.
        let send = async |device: String| match push.send(&device, &note).await {
            Ok(true) => {}
            Ok(false) => {
                let _ = sqlx::query("DELETE FROM device_tokens WHERE token = $1")
                    .bind(&device)
                    .execute(&st.db)
                    .await;
            }
            Err(e) => tracing::warn!("push: {e:#}"),
        };
        stream::iter(devices).for_each_concurrent(32, send).await;
    });
}
