//! Incoming webhooks (including GitHub's), outgoing webhooks for bots, and custom emoji.
use axum::{
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::Sha256;
use url::Url;
use uuid::Uuid;

use super::{
    messages::{self, New},
    require_admin, require_member, require_workspace, required,
    users::random_token,
};
use crate::{
    auth::{throttle, AuthUser},
    error::{bad, AppError, AppResult},
    net, AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct Webhook {
    id: Uuid,
    channel_id: Uuid,
    name: String,
    secret: String,
    url: Option<String>,
}

#[derive(Deserialize)]
pub struct NewWebhook {
    name: String,
    /// Makes it an outgoing hook that posts the channel's messages to this address.
    url: Option<String>,
}

pub async fn create_webhook(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Json(req): Json<NewWebhook>,
) -> AppResult<Json<Webhook>> {
    messages::limit_writes(&st, user).await?;
    let access = require_member(&st.db, channel, user).await?;
    let name = required(&req.name, 80, "이름")?;
    let url = req.url.filter(|u| !u.trim().is_empty());
    if let Some(url) = &url {
        // Sends a whole channel elsewhere, so it is not up to every member.
        require_admin(&st.db, access.workspace_id, user).await?;
        let parsed = Url::parse(url.trim()).map_err(|_| bad("주소가 올바르지 않습니다"))?;
        if !net::allowed(&parsed, st.cfg.allow_private_urls) {
            return Err(bad("외부에서 접근할 수 있는 주소만 사용할 수 있습니다"));
        }
    }
    let row = sqlx::query_as(
        "INSERT INTO webhooks (channel_id, created_by, name, secret, url)
         VALUES ($1, $2, $3, $4, $5) RETURNING id, channel_id, name, secret, url",
    )
    .bind(channel)
    .bind(user)
    .bind(name)
    .bind(random_token(40))
    .bind(url.map(|u| u.trim().to_owned()))
    .fetch_one(&st.db)
    .await?;
    Ok(Json(row))
}

/// Admins manage every hook of the channel; others see the ones they made.
const MANAGEABLE: &str = "(w.created_by = $2 OR EXISTS (
    SELECT 1 FROM workspace_members m JOIN channels c USING (workspace_id)
    WHERE c.id = w.channel_id AND m.user_id = $2 AND m.role IN ('owner', 'admin')))";

pub async fn list_webhooks(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<Json<Vec<Webhook>>> {
    require_member(&st.db, channel, user).await?;
    let rows = sqlx::query_as(&format!(
        "SELECT w.id, w.channel_id, w.name, w.secret, w.url FROM webhooks w
         WHERE w.channel_id = $1 AND {MANAGEABLE} ORDER BY w.id"
    ))
    .bind(channel)
    .bind(user)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

pub async fn delete_webhook(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    let n = sqlx::query(&format!(
        "DELETE FROM webhooks w WHERE w.id = $1 AND {MANAGEABLE}"
    ))
    .bind(id)
    .bind(user)
    .execute(&st.db)
    .await?
    .rows_affected();
    if n == 0 {
        return Err(AppError::NotFound);
    }
    Ok(StatusCode::NO_CONTENT)
}

pub async fn receive(
    State(st): State<AppState>,
    Path(secret): Path<String>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> AppResult<StatusCode> {
    let (id, channel, owner, name): (Uuid, Uuid, Uuid, String) = sqlx::query_as(
        "SELECT id, channel_id, created_by, name FROM webhooks WHERE secret = $1 AND url IS NULL",
    )
    .bind(secret)
    .fetch_one(&st.db)
    .await?;
    throttle(&st, &format!("hook:{id}"), 60, 1).await?;
    let event = headers.get("x-github-event").and_then(|v| v.to_str().ok());
    let text = match event {
        // Anyone can open an issue on a public repository; that must not page the channel.
        Some(event) => github_text(event, &body)
            .map(|t| t.replace("<!", "<\u{200b}!").replace("<@", "<\u{200b}@")),
        None => Some(
            body["text"]
                .as_str()
                .filter(|t| !t.trim().is_empty())
                .ok_or_else(|| bad("text가 필요합니다"))?
                .to_owned(),
        ),
    };
    if let Some(text) = text {
        let bot = body["username"]
            .as_str()
            .map(str::trim)
            .filter(|n| event.is_none() && !n.is_empty())
            .unwrap_or(&name);
        let bot: String = bot.chars().take(80).collect();
        let new = New {
            bot_name: Some(bot),
            ..New::text(channel, owner, text)
        };
        messages::create(&st, new).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// One line per GitHub event worth reading; None for the many that are not.
fn github_text(event: &str, b: &Value) -> Option<String> {
    let s = |v: &Value| v.as_str().unwrap_or("").to_owned();
    let repo = s(&b["repository"]["full_name"]);
    let who = s(&b["sender"]["login"]);
    let action = s(&b["action"]);
    match event {
        "ping" => Some(format!("*{repo}* 저장소와 연결되었습니다")),
        "push" => {
            let commits = b["commits"].as_array()?;
            if commits.is_empty() {
                return None;
            }
            let branch = s(&b["ref"]).replace("refs/heads/", "");
            let mut text = format!(
                "*{repo}* `{branch}`에 {who}님이 커밋 {}개를 푸시했습니다 {}",
                commits.len(),
                s(&b["compare"])
            );
            for c in commits.iter().take(5) {
                let id: String = s(&c["id"]).chars().take(7).collect();
                let message = s(&c["message"]);
                text += &format!("\n`{id}` {}", message.lines().next().unwrap_or(""));
            }
            Some(text)
        }
        "pull_request" | "issues" => {
            let (item, kind) = match event {
                "issues" => (&b["issue"], "이슈"),
                _ => (&b["pull_request"], "PR"),
            };
            let verb = match action.as_str() {
                "opened" => "열었습니다",
                "reopened" => "다시 열었습니다",
                "closed" if item["merged"] == true => "병합했습니다",
                "closed" => "닫았습니다",
                _ => return None,
            };
            Some(format!(
                "*{repo}* {who}님이 {kind} #{}을(를) {verb}: {} {}",
                item["number"],
                s(&item["title"]),
                s(&item["html_url"])
            ))
        }
        "issue_comment" if action == "created" => Some(format!(
            "*{repo}* {who}님이 #{}에 댓글을 남겼습니다 {}",
            b["issue"]["number"],
            s(&b["comment"]["html_url"])
        )),
        "release" if action == "published" => Some(format!(
            "*{repo}* {} 릴리스가 나왔습니다 {}",
            s(&b["release"]["tag_name"]),
            s(&b["release"]["html_url"])
        )),
        "workflow_run" if action == "completed" => {
            let run = &b["workflow_run"];
            let icon = if run["conclusion"] == "success" {
                "✅"
            } else {
                "❌"
            };
            Some(format!(
                "{icon} *{repo}* {} ({}) {}",
                s(&run["name"]),
                s(&run["head_branch"]),
                s(&run["html_url"])
            ))
        }
        _ => None,
    }
}

/// Posts a person's message to the channel's outgoing hooks. A `{"text": ...}` reply is
/// posted back as the bot; bot messages are never sent out, so bots cannot loop.
pub fn send_out(st: &AppState, message: &messages::Message, author: String) {
    let (st, channel) = (st.clone(), message.channel_id);
    let parent = message.parent_id;
    let payload = json!({
        "event": "message",
        "message_id": message.id,
        "channel_id": channel,
        "parent_id": parent,
        "user_id": message.user_id,
        "user_name": author,
        "text": message.body,
    })
    .to_string();
    tokio::spawn(async move {
        let hooks: Vec<(Uuid, String, String, String)> = sqlx::query_as(
            // Only while its creator could still set it up: someone who was removed must not go
            // on receiving the channel.
            "SELECT w.created_by, w.name, w.secret, w.url FROM webhooks w
             JOIN channels c ON c.id = w.channel_id
             JOIN channel_members cm ON cm.channel_id = c.id AND cm.user_id = w.created_by
             JOIN workspace_members wm ON wm.workspace_id = c.workspace_id
                  AND wm.user_id = w.created_by AND wm.role IN ('owner', 'admin')
             WHERE w.channel_id = $1 AND w.url IS NOT NULL",
        )
        .bind(channel)
        .fetch_all(&st.db)
        .await
        .unwrap_or_default();
        for (owner, name, secret, url) in hooks {
            let mut mac =
                Hmac::<Sha256>::new_from_slice(secret.as_bytes()).expect("any key length");
            mac.update(payload.as_bytes());
            let signature = hex::encode(mac.finalize().into_bytes());
            let sent = st
                .untrusted_http
                .post(&url)
                .header("content-type", "application/json")
                .header("x-maru-signature", format!("sha256={signature}"))
                .body(payload.clone())
                .send()
                .await;
            let reply = match sent {
                Ok(res) if res.status().is_success() => net::read_limited(res, 64 * 1024).await,
                Ok(res) => {
                    tracing::warn!("outgoing webhook: {}", res.status());
                    None
                }
                Err(e) => {
                    tracing::warn!("outgoing webhook: {e}");
                    None
                }
            };
            let text = reply
                .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
                .and_then(|v| v["text"].as_str().map(str::to_owned))
                .filter(|t| !t.trim().is_empty());
            if let Some(text) = text {
                let new = New {
                    bot_name: Some(name),
                    parent_id: parent,
                    ..New::text(channel, owner, text)
                };
                if let Err(e) = messages::create(&st, new).await {
                    tracing::warn!("bot reply: {e}");
                }
            }
        }
    });
}

// ---- custom emoji ---------------------------------------------------------

#[derive(Serialize, sqlx::FromRow)]
pub struct Emoji {
    name: String,
    file_id: Uuid,
}

#[derive(Deserialize)]
pub struct NewEmoji {
    name: String,
    file_id: Uuid,
}

pub fn valid_emoji_name(name: &str) -> bool {
    let len = name.chars().count();
    (1..=32).contains(&len)
        && name.chars().all(|c| {
            c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '-' | '가'..='힣')
        })
}

pub async fn list_emoji(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Emoji>>> {
    require_workspace(&st.db, ws, user).await?;
    let rows = sqlx::query_as(
        "SELECT name, file_id FROM custom_emoji WHERE workspace_id = $1 ORDER BY name",
    )
    .bind(ws)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

pub async fn add_emoji(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Json(req): Json<NewEmoji>,
) -> AppResult<StatusCode> {
    messages::limit_writes(&st, user).await?;
    require_workspace(&st.db, ws, user).await?;
    let name = req.name.trim().trim_matches(':').to_lowercase();
    if !valid_emoji_name(&name) {
        return Err(bad(
            "이모지 이름은 한글, 영문 소문자, 숫자, -, _ 로 32자까지 쓸 수 있습니다",
        ));
    }
    super::files::require_own_image(&st, req.file_id, user).await?;
    sqlx::query(
        "INSERT INTO custom_emoji (workspace_id, name, file_id, created_by) VALUES ($1, $2, $3, $4)",
    )
    .bind(ws)
    .bind(name)
    .bind(req.file_id)
    .bind(user)
    .execute(&st.db)
    .await?;
    st.emit_workspace(ws, json!({ "type": "emoji_changed" }))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn delete_emoji(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path((ws, name)): Path<(Uuid, String)>,
) -> AppResult<StatusCode> {
    messages::limit_writes(&st, user).await?;
    require_workspace(&st.db, ws, user).await?;
    let mine: bool = sqlx::query_scalar(
        "SELECT created_by = $3 FROM custom_emoji WHERE workspace_id = $1 AND name = $2",
    )
    .bind(ws)
    .bind(&name)
    .bind(user)
    .fetch_one(&st.db)
    .await?;
    if !mine {
        require_admin(&st.db, ws, user).await?;
    }
    sqlx::query("DELETE FROM custom_emoji WHERE workspace_id = $1 AND name = $2")
        .bind(ws)
        .bind(&name)
        .execute(&st.db)
        .await?;
    st.emit_workspace(ws, json!({ "type": "emoji_changed" }))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_github_events() {
        let pr = json!({
            "action": "closed", "repository": {"full_name": "a/b"}, "sender": {"login": "kim"},
            "pull_request": {"number": 7, "title": "Fix", "merged": true, "html_url": "https://x.y"},
        });
        assert_eq!(
            github_text("pull_request", &pr).unwrap(),
            "*a/b* kim님이 PR #7을(를) 병합했습니다: Fix https://x.y"
        );
        assert!(github_text("star", &pr).is_none());
    }

    #[test]
    fn checks_emoji_names() {
        assert!(valid_emoji_name("party_곰"));
        assert!(!valid_emoji_name("a:b") && !valid_emoji_name("") && !valid_emoji_name("A"));
    }
}
