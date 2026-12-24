//! Everything read from the environment. Optional services are off until configured.
use std::path::PathBuf;

use anyhow::Context;
use lettre::{message::Mailbox, AsyncSmtpTransport, Tokio1Executor};

use crate::{ai::Ai, push::Push};

pub struct Google {
    pub client_id: String,
    pub client_secret: String,
    pub auth_url: String,
    pub token_url: String,
}

pub struct Mail {
    pub smtp: AsyncSmtpTransport<Tokio1Executor>,
    pub from: Mailbox,
}

pub struct LiveKit {
    /// Where the apps connect.
    pub url: String,
    /// Where this server reaches it, which from inside a container may be another address.
    pub api_url: String,
    pub key: String,
    pub secret: String,
}

pub struct Config {
    pub jwt_secret: String,
    pub upload_dir: PathBuf,
    /// Address users reach the server at; needed for the Google redirect.
    pub public_url: String,
    /// Believe `X-Real-IP`; only safe behind a proxy that sets it.
    pub trust_proxy: bool,
    /// Lets webhooks and link previews reach private addresses. For tests only.
    pub allow_private_urls: bool,
    /// For the services configured here, never for addresses users supply.
    pub http: reqwest::Client,
    pub google: Option<Google>,
    pub mail: Option<Mail>,
    pub livekit: Option<LiveKit>,
    pub push: Option<Push>,
    pub ai: Option<Ai>,
}

fn var(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|v| !v.trim().is_empty())
}

fn need(name: &str) -> anyhow::Result<String> {
    var(name).with_context(|| format!("{name} is required"))
}

impl Config {
    pub fn from_env() -> anyhow::Result<Self> {
        let jwt_secret = need("JWT_SECRET")?;
        anyhow::ensure!(
            jwt_secret.len() >= 32,
            "JWT_SECRET must be at least 32 bytes"
        );
        let google = match var("GOOGLE_CLIENT_ID") {
            Some(client_id) => Some(Google {
                client_id,
                client_secret: need("GOOGLE_CLIENT_SECRET")?,
                auth_url: var("GOOGLE_AUTH_URL")
                    .unwrap_or_else(|| "https://accounts.google.com/o/oauth2/v2/auth".into()),
                token_url: var("GOOGLE_TOKEN_URL")
                    .unwrap_or_else(|| "https://oauth2.googleapis.com/token".into()),
            }),
            None => None,
        };
        let mail = match var("SMTP_URL") {
            Some(url) => Some(Mail {
                smtp: AsyncSmtpTransport::<Tokio1Executor>::from_url(&url)
                    .context("SMTP_URL")?
                    .build(),
                from: need("MAIL_FROM")?.parse().context("MAIL_FROM")?,
            }),
            None => None,
        };
        let livekit = match var("LIVEKIT_API_KEY") {
            Some(key) => Some(LiveKit {
                key,
                secret: need("LIVEKIT_API_SECRET")?,
                api_url: match var("LIVEKIT_API_URL") {
                    Some(url) => url,
                    None => need("LIVEKIT_URL")?,
                },
                url: need("LIVEKIT_URL")?,
            }),
            None => None,
        };
        let push = match var("FCM_SERVICE_ACCOUNT") {
            Some(path) => Some(Push::from_file(&path, var("FCM_API_URL"))?),
            None => None,
        };
        let ai = match var("ANTHROPIC_API_KEY") {
            Some(_) => Some(Ai::from_env(
                var("AI_MODEL").unwrap_or_else(|| "claude-opus-5-6".into()),
                match var("AI_DAILY_LIMIT") {
                    Some(n) => n.parse().context("AI_DAILY_LIMIT")?,
                    None => 50,
                },
            )?),
            None => None,
        };
        Ok(Self {
            jwt_secret,
            upload_dir: var("UPLOAD_DIR")
                .unwrap_or_else(|| "./uploads".into())
                .into(),
            public_url: var("PUBLIC_URL")
                .unwrap_or_else(|| "http://localhost:8080".into())
                .trim_end_matches('/')
                .into(),
            trust_proxy: var("TRUST_PROXY").is_some_and(|v| v == "1"),
            allow_private_urls: var("ALLOW_PRIVATE_URLS").is_some_and(|v| v == "1"),
            http: reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(10))
                .build()?,
            google,
            mail,
            livekit,
            push,
            ai,
        })
    }
}
