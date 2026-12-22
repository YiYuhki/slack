//! Scheduled messages and reminders. `jobs` delivers them.
use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::{
    channel_access,
    messages::{check_body, limit_writes},
    require_member, require_workspace,
};
use crate::{
    auth::AuthUser,
    error::{bad, AppError, AppResult},
    AppState,
};

fn check_time(at: DateTime<Utc>) -> AppResult<()> {
    let now = Utc::now();
    if at < now || at > now + Duration::days(366) {
        return Err(bad("지금부터 1년 이내의 시각을 선택해 주세요"));
    }
    Ok(())
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Scheduled {
    id: Uuid,
    channel_id: Uuid,
    parent_id: Option<Uuid>,
    body: String,
    send_at: DateTime<Utc>,
}

#[derive(Deserialize)]
pub struct NewScheduled {
    body: String,
    parent_id: Option<Uuid>,
    send_at: DateTime<Utc>,
}

pub async fn schedule(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Json(req): Json<NewScheduled>,
) -> AppResult<Json<Scheduled>> {
    limit_writes(&st, user).await?;
    require_member(&st.db, channel, user).await?;
    check_time(req.send_at)?;
    let body = check_body(&req.body)?;
    if body.is_empty() {
        return Err(bad("메시지를 입력해 주세요"));
    }
    if let Some(parent) = req.parent_id {
        let ok: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM messages
             WHERE id = $1 AND channel_id = $2 AND parent_id IS NULL AND NOT deleted)",
        )
        .bind(parent)
        .bind(channel)
        .fetch_one(&st.db)
        .await?;
        if !ok {
            return Err(bad("답글을 달 수 없는 메시지입니다"));
        }
    }
    let row = sqlx::query_as(
        "INSERT INTO scheduled_messages (user_id, channel_id, parent_id, body, send_at)
         VALUES ($1, $2, $3, $4, $5) RETURNING id, channel_id, parent_id, body, send_at",
    )
    .bind(user)
    .bind(channel)
    .bind(req.parent_id)
    .bind(body)
    .bind(req.send_at)
    .fetch_one(&st.db)
    .await?;
    Ok(Json(row))
}

pub async fn list_scheduled(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Scheduled>>> {
    require_workspace(&st.db, ws, user).await?;
    let rows = sqlx::query_as(
        "SELECT s.id, s.channel_id, s.parent_id, s.body, s.send_at FROM scheduled_messages s
         JOIN channels c ON c.id = s.channel_id
         WHERE s.user_id = $1 AND c.workspace_id = $2 ORDER BY s.send_at",
    )
    .bind(user)
    .bind(ws)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

pub async fn cancel_scheduled(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    remove(&st, "scheduled_messages", id, user).await
}

async fn remove(st: &AppState, table: &str, id: Uuid, user: Uuid) -> AppResult<StatusCode> {
    let n = sqlx::query(&format!(
        "DELETE FROM {table} WHERE id = $1 AND user_id = $2"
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

#[derive(Serialize, sqlx::FromRow)]
pub struct Reminder {
    pub id: Uuid,
    pub workspace_id: Uuid,
    /// Set together with `message_id`: where the message is.
    pub channel_id: Option<Uuid>,
    pub message_id: Option<Uuid>,
    /// Set when that message is a reply.
    parent_id: Option<Uuid>,
    pub body: String,
    pub remind_at: DateTime<Utc>,
    pub delivered: bool,
}

const REMINDER: &str =
    "SELECT r.id, r.workspace_id, m.channel_id, r.message_id, m.parent_id, r.body,
    r.remind_at, r.delivered FROM reminders r LEFT JOIN messages m ON m.id = r.message_id";

impl Reminder {
    pub async fn load(st: &AppState, id: Uuid) -> AppResult<Self> {
        Ok(sqlx::query_as(&format!("{REMINDER} WHERE r.id = $1"))
            .bind(id)
            .fetch_one(&st.db)
            .await?)
    }
}

#[derive(Deserialize)]
pub struct NewReminder {
    message_id: Option<Uuid>,
    body: String,
    remind_at: DateTime<Utc>,
}

pub async fn remind(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Json(req): Json<NewReminder>,
) -> AppResult<Json<Reminder>> {
    limit_writes(&st, user).await?;
    require_workspace(&st.db, ws, user).await?;
    check_time(req.remind_at)?;
    let body = super::required(&req.body, 500, "내용")?;
    if let Some(message) = req.message_id {
        let channel: Uuid = sqlx::query_scalar("SELECT channel_id FROM messages WHERE id = $1")
            .bind(message)
            .fetch_one(&st.db)
            .await?;
        if channel_access(&st.db, channel, user).await?.workspace_id != ws {
            return Err(AppError::NotFound);
        }
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO reminders (user_id, workspace_id, message_id, body, remind_at)
         VALUES ($1, $2, $3, $4, $5) RETURNING id",
    )
    .bind(user)
    .bind(ws)
    .bind(req.message_id)
    .bind(body)
    .bind(req.remind_at)
    .fetch_one(&st.db)
    .await?;
    Ok(Json(Reminder::load(&st, id).await?))
}

pub async fn list_reminders(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Reminder>>> {
    require_workspace(&st.db, ws, user).await?;
    let rows = sqlx::query_as(&format!(
        "{REMINDER} WHERE r.user_id = $1 AND r.workspace_id = $2 ORDER BY r.remind_at"
    ))
    .bind(user)
    .bind(ws)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

pub async fn delete_reminder(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    remove(&st, "reminders", id, user).await
}
