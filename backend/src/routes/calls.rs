//! Voice, video and screen sharing. Media flows through LiveKit; this only hands out access
//! tokens and tracks who is in which call.
use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::{json, Value};
use uuid::Uuid;

use super::require_member;
use crate::{
    auth::AuthUser,
    error::{AppError, AppResult},
    push, AppState,
};

async fn changed(st: &AppState, channel: Uuid, started_by: Option<Uuid>) -> AppResult<()> {
    let users: Vec<Uuid> =
        sqlx::query_scalar("SELECT user_id FROM call_participants WHERE channel_id = $1")
            .bind(channel)
            .fetch_all(&st.db)
            .await?;
    let event = json!({
        "type": "call_changed", "channel_id": channel, "user_ids": users, "started_by": started_by,
    });
    st.emit_channel(channel, event).await
}

pub async fn join(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<Json<Value>> {
    let lk = st.cfg.livekit.as_ref().ok_or(AppError::NotFound)?;
    let access = require_member(&st.db, channel, user).await?;
    let (name, others): (String, i64) = sqlx::query_as(
        "SELECT display_name, (SELECT count(*) FROM call_participants WHERE channel_id = $2)
         FROM users WHERE id = $1",
    )
    .bind(user)
    .bind(channel)
    .fetch_one(&st.db)
    .await?;
    let now = chrono::Utc::now().timestamp();
    // Short-lived: it is only needed to connect, not to stay connected.
    let claims = json!({
        "iss": lk.key,
        "sub": user,
        "name": name,
        "nbf": now - 10,
        "exp": now + 300,
        "video": { "room": channel, "roomJoin": true, "canPublish": true, "canSubscribe": true },
    });
    let key = EncodingKey::from_secret(lk.secret.as_bytes());
    let token =
        encode(&Header::default(), &claims, &key).map_err(|e| AppError::Internal(e.into()))?;
    touch(&st, channel, user).await?;
    changed(&st, channel, (others == 0).then_some(user)).await?;
    if others == 0 && access.kind == "dm" {
        let mut callees = st.channel_audience(channel).await?;
        callees.retain(|u| *u != user);
        let note = push::Note {
            workspace_id: access.workspace_id,
            channel_id: Some(channel),
            title: name,
            body: "통화를 시작했습니다".into(),
        };
        push::notify(&st, callees, note);
    }
    Ok(Json(json!({ "url": lk.url, "token": token })))
}

async fn touch(st: &AppState, channel: Uuid, user: Uuid) -> AppResult<()> {
    sqlx::query(
        "INSERT INTO call_participants (channel_id, user_id) VALUES ($1, $2)
         ON CONFLICT (channel_id, user_id) DO UPDATE SET seen_at = now()",
    )
    .bind(channel)
    .bind(user)
    .execute(&st.db)
    .await?;
    Ok(())
}

/// Clients repeat this while connected; it also restores an entry that expired.
pub async fn keep_alive(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<StatusCode> {
    require_member(&st.db, channel, user).await?;
    touch(&st, channel, user).await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn leave(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<StatusCode> {
    let left = sqlx::query("DELETE FROM call_participants WHERE channel_id = $1 AND user_id = $2")
        .bind(channel)
        .bind(user)
        .execute(&st.db)
        .await?
        .rows_affected();
    if left > 0 {
        changed(&st, channel, None).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// Drops people whose app vanished without leaving.
pub async fn expire(st: &AppState) -> AppResult<()> {
    let mut gone: Vec<Uuid> = sqlx::query_scalar(
        "DELETE FROM call_participants WHERE seen_at < now() - interval '45 seconds'
         RETURNING channel_id",
    )
    .fetch_all(&st.db)
    .await?;
    gone.sort();
    gone.dedup();
    for channel in gone {
        changed(st, channel, None).await?;
    }
    Ok(())
}
