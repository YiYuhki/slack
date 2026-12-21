use std::{collections::HashMap, sync::LazyLock};

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use chrono::{DateTime, Utc};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

use super::{channel_access, require_member, require_workspace};
use crate::{
    auth::AuthUser,
    error::{bad, AppError, AppResult},
    AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct FileInfo {
    pub id: Uuid,
    #[serde(skip)]
    pub message_id: Option<Uuid>,
    pub filename: String,
    pub content_type: String,
    pub size: i64,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Reaction {
    #[serde(skip)]
    message_id: Uuid,
    emoji: String,
    user_ids: Vec<Uuid>,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Message {
    id: Uuid,
    channel_id: Uuid,
    user_id: Uuid,
    parent_id: Option<Uuid>,
    body: String,
    broadcast: bool,
    pinned: bool,
    deleted: bool,
    reply_count: i32,
    last_reply_at: Option<DateTime<Utc>>,
    created_at: DateTime<Utc>,
    edited_at: Option<DateTime<Utc>>,
    #[sqlx(skip)]
    reactions: Vec<Reaction>,
    #[sqlx(skip)]
    files: Vec<FileInfo>,
}

/// Attaches reactions and files with one query each, whatever the page size.
async fn hydrate(db: &PgPool, mut rows: Vec<Message>) -> AppResult<Vec<Message>> {
    let ids: Vec<Uuid> = rows.iter().map(|m| m.id).collect();
    let reactions: Vec<Reaction> = sqlx::query_as(
        "SELECT message_id, emoji, array_agg(user_id ORDER BY created_at) AS user_ids
         FROM reactions WHERE message_id = ANY($1)
         GROUP BY message_id, emoji ORDER BY min(created_at)",
    )
    .bind(&ids)
    .fetch_all(db)
    .await?;
    let files: Vec<FileInfo> = sqlx::query_as(
        "SELECT id, message_id, filename, content_type, size
         FROM files WHERE message_id = ANY($1) ORDER BY id",
    )
    .bind(&ids)
    .fetch_all(db)
    .await?;
    let index: HashMap<Uuid, usize> = ids.into_iter().enumerate().map(|(i, id)| (id, i)).collect();
    for r in reactions {
        rows[index[&r.message_id]].reactions.push(r);
    }
    for f in files {
        if let Some(id) = f.message_id {
            rows[index[&id]].files.push(f);
        }
    }
    Ok(rows)
}

async fn load(db: &PgPool, id: Uuid) -> AppResult<Message> {
    let row = sqlx::query_as("SELECT * FROM messages WHERE id = $1")
        .bind(id)
        .fetch_one(db)
        .await?;
    Ok(hydrate(db, vec![row]).await?.remove(0))
}

async fn emit_updated(st: &AppState, id: Uuid) -> AppResult<Message> {
    let msg = load(&st.db, id).await?;
    st.emit_channel(
        msg.channel_id,
        json!({ "type": "message_updated", "message": msg }),
    )
    .await?;
    Ok(msg)
}

/// Loads a live message the caller may act on (i.e. they are in its channel).
async fn actionable(st: &AppState, id: Uuid, user: Uuid) -> AppResult<Message> {
    let msg = load(&st.db, id).await?;
    require_member(&st.db, msg.channel_id, user).await?;
    if msg.deleted {
        return Err(AppError::NotFound);
    }
    Ok(msg)
}

#[derive(Deserialize)]
pub struct Page {
    before: Option<Uuid>,
}

/// Newest page first in time, returned oldest-to-newest. Fewer than 50 rows means the start.
pub async fn list(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Query(page): Query<Page>,
) -> AppResult<Json<Vec<Message>>> {
    channel_access(&st.db, channel, user).await?;
    let mut rows: Vec<Message> = sqlx::query_as(
        "SELECT * FROM messages
         WHERE channel_id = $1 AND (parent_id IS NULL OR broadcast)
           AND ($2::uuid IS NULL OR
                (created_at, id) < (SELECT created_at, id FROM messages WHERE id = $2))
         ORDER BY created_at DESC, id DESC LIMIT 50",
    )
    .bind(channel)
    .bind(page.before)
    .fetch_all(&st.db)
    .await?;
    rows.reverse();
    Ok(Json(hydrate(&st.db, rows).await?))
}

pub async fn thread(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Vec<Message>>> {
    let parent = load(&st.db, id).await?;
    channel_access(&st.db, parent.channel_id, user).await?;
    let rows = sqlx::query_as(
        "SELECT * FROM messages WHERE id = $1 OR parent_id = $1
         ORDER BY parent_id IS NOT NULL, created_at, id",
    )
    .bind(id)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(hydrate(&st.db, rows).await?))
}

fn check_body(body: &str) -> AppResult<&str> {
    let body = body.trim();
    if body.chars().count() > 12_000 {
        return Err(bad("메시지는 12,000자까지 보낼 수 있습니다"));
    }
    Ok(body)
}

#[derive(Debug, PartialEq)]
struct Mentions {
    users: Vec<Uuid>,
    everyone: bool,
}

/// Mentions are stored as `<@uuid>` and `<!channel>` so renames never break them.
fn parse_mentions(body: &str) -> Mentions {
    static USER: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"<@([0-9a-fA-F-]{36})>").unwrap());
    Mentions {
        users: USER
            .captures_iter(body)
            .filter_map(|c| c[1].parse().ok())
            .collect(),
        everyone: body.contains("<!channel>"),
    }
}

/// Only people in the channel can be mentioned; others could not open the message.
async fn store_mentions(
    conn: &mut PgConnection,
    message: Uuid,
    channel: Uuid,
    body: &str,
) -> AppResult<()> {
    let m = parse_mentions(body);
    sqlx::query("DELETE FROM mentions WHERE message_id = $1")
        .bind(message)
        .execute(&mut *conn)
        .await?;
    sqlx::query(
        "INSERT INTO mentions (message_id, user_id)
         SELECT $1, user_id FROM channel_members
         WHERE channel_id = $2 AND ($3 OR user_id = ANY($4))",
    )
    .bind(message)
    .bind(channel)
    .bind(m.everyone)
    .bind(&m.users)
    .execute(conn)
    .await?;
    Ok(())
}

#[derive(Deserialize)]
pub struct Send {
    body: String,
    parent_id: Option<Uuid>,
    #[serde(default)]
    broadcast: bool,
    #[serde(default)]
    file_ids: Vec<Uuid>,
}

pub async fn send(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Json(req): Json<Send>,
) -> AppResult<Json<Message>> {
    require_member(&st.db, channel, user).await?;
    let body = check_body(&req.body)?;
    if body.is_empty() && req.file_ids.is_empty() {
        return Err(bad("메시지를 입력해 주세요"));
    }
    let mut tx = st.db.begin().await?;
    if let Some(parent) = req.parent_id {
        let updated = sqlx::query(
            "UPDATE messages SET reply_count = reply_count + 1, last_reply_at = now()
             WHERE id = $1 AND channel_id = $2 AND parent_id IS NULL AND NOT deleted",
        )
        .bind(parent)
        .bind(channel)
        .execute(&mut *tx)
        .await?
        .rows_affected();
        if updated == 0 {
            return Err(bad("답글을 달 수 없는 메시지입니다"));
        }
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO messages (channel_id, user_id, parent_id, body, broadcast)
         VALUES ($1, $2, $3, $4, $5) RETURNING id",
    )
    .bind(channel)
    .bind(user)
    .bind(req.parent_id)
    .bind(body)
    .bind(req.broadcast && req.parent_id.is_some())
    .fetch_one(&mut *tx)
    .await?;
    if !req.file_ids.is_empty() {
        let attached = sqlx::query(
            "UPDATE files SET message_id = $1
             WHERE id = ANY($2) AND uploader_id = $3 AND message_id IS NULL",
        )
        .bind(id)
        .bind(&req.file_ids)
        .bind(user)
        .execute(&mut *tx)
        .await?
        .rows_affected();
        if attached as usize != req.file_ids.len() {
            return Err(bad("첨부할 수 없는 파일입니다"));
        }
    }
    store_mentions(&mut tx, id, channel, body).await?;
    tx.commit().await?;

    let msg = load(&st.db, id).await?;
    let mentioned: Vec<Uuid> =
        sqlx::query_scalar("SELECT user_id FROM mentions WHERE message_id = $1")
            .bind(id)
            .fetch_all(&st.db)
            .await?;
    st.emit_channel(
        channel,
        json!({ "type": "message_created", "message": msg, "mentioned": mentioned }),
    )
    .await?;
    if let Some(parent) = req.parent_id {
        emit_updated(&st, parent).await?;
    }
    Ok(Json(msg))
}

#[derive(Deserialize)]
pub struct Edit {
    body: String,
}

pub async fn edit(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Edit>,
) -> AppResult<Json<Message>> {
    let msg = actionable(&st, id, user).await?;
    if msg.user_id != user {
        return Err(AppError::Forbidden);
    }
    let body = check_body(&req.body)?;
    if body.is_empty() && msg.files.is_empty() {
        return Err(bad("메시지를 입력해 주세요"));
    }
    let mut tx = st.db.begin().await?;
    sqlx::query("UPDATE messages SET body = $2, edited_at = now() WHERE id = $1 AND NOT deleted")
        .bind(id)
        .bind(body)
        .execute(&mut *tx)
        .await?;
    store_mentions(&mut tx, id, msg.channel_id, body).await?;
    tx.commit().await?;
    Ok(Json(emit_updated(&st, id).await?))
}

/// Authors delete their own messages; workspace owners can delete any.
/// The row stays as a tombstone so that threads keep their root.
pub async fn delete(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    let msg = actionable(&st, id, user).await?;
    if msg.user_id != user {
        let owner: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM channels c JOIN workspace_members m USING (workspace_id)
             WHERE c.id = $1 AND m.user_id = $2 AND m.role = 'owner')",
        )
        .bind(msg.channel_id)
        .bind(user)
        .fetch_one(&st.db)
        .await?;
        if !owner {
            return Err(AppError::Forbidden);
        }
    }
    let mut tx = st.db.begin().await?;
    let deleted = sqlx::query(
        "UPDATE messages SET deleted = true, body = '', pinned = false WHERE id = $1 AND NOT deleted",
    )
    .bind(id)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if deleted == 0 {
        return Err(AppError::NotFound);
    }
    for table in ["mentions", "reactions", "saved_items", "files"] {
        sqlx::query(&format!("DELETE FROM {table} WHERE message_id = $1"))
            .bind(id)
            .execute(&mut *tx)
            .await?;
    }
    if let Some(parent) = msg.parent_id {
        sqlx::query(
            "UPDATE messages SET reply_count = reply_count - 1, last_reply_at =
                (SELECT max(created_at) FROM messages WHERE parent_id = $1 AND NOT deleted)
             WHERE id = $1",
        )
        .bind(parent)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    for f in &msg.files {
        if let Err(e) = tokio::fs::remove_file(st.upload_dir.join(f.id.to_string())).await {
            tracing::warn!("removing file {}: {e}", f.id);
        }
    }
    emit_updated(&st, id).await?;
    if let Some(parent) = msg.parent_id {
        emit_updated(&st, parent).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct React {
    emoji: String,
}

pub async fn react(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<React>,
) -> AppResult<Json<Message>> {
    actionable(&st, id, user).await?;
    let emoji = req.emoji.trim();
    if emoji.is_empty() || emoji.chars().count() > 16 || emoji.chars().any(char::is_alphabetic) {
        return Err(bad("올바른 이모지가 아닙니다"));
    }
    let removed =
        sqlx::query("DELETE FROM reactions WHERE message_id = $1 AND user_id = $2 AND emoji = $3")
            .bind(id)
            .bind(user)
            .bind(emoji)
            .execute(&st.db)
            .await?
            .rows_affected();
    if removed == 0 {
        sqlx::query(
            "INSERT INTO reactions (message_id, user_id, emoji) VALUES ($1, $2, $3)
             ON CONFLICT DO NOTHING",
        )
        .bind(id)
        .bind(user)
        .bind(emoji)
        .execute(&st.db)
        .await?;
    }
    Ok(Json(emit_updated(&st, id).await?))
}

#[derive(Deserialize)]
pub struct Flag {
    value: bool,
}

pub async fn pin(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Flag>,
) -> AppResult<Json<Message>> {
    actionable(&st, id, user).await?;
    sqlx::query("UPDATE messages SET pinned = $2 WHERE id = $1 AND NOT deleted")
        .bind(id)
        .bind(req.value)
        .execute(&st.db)
        .await?;
    Ok(Json(emit_updated(&st, id).await?))
}

pub async fn save(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Flag>,
) -> AppResult<StatusCode> {
    actionable(&st, id, user).await?;
    let sql = if req.value {
        "INSERT INTO saved_items (user_id, message_id) VALUES ($1, $2) ON CONFLICT DO NOTHING"
    } else {
        "DELETE FROM saved_items WHERE user_id = $1 AND message_id = $2"
    };
    sqlx::query(sql).bind(user).bind(id).execute(&st.db).await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn pins(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<Json<Vec<Message>>> {
    channel_access(&st.db, channel, user).await?;
    let rows = sqlx::query_as(
        "SELECT * FROM messages WHERE channel_id = $1 AND pinned ORDER BY created_at DESC LIMIT 100",
    )
    .bind(channel)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(hydrate(&st.db, rows).await?))
}

/// Messages in the caller's channels of one workspace, narrowed by `filter` (uses `$2` = user).
async fn collect(
    st: &AppState,
    ws: Uuid,
    user: Uuid,
    filter: &str,
    arg: Option<String>,
) -> AppResult<Json<Vec<Message>>> {
    require_workspace(&st.db, ws, user).await?;
    let sql = format!(
        "SELECT m.* FROM messages m
         JOIN channels c ON c.id = m.channel_id AND c.workspace_id = $1
         JOIN channel_members cm ON cm.channel_id = c.id AND cm.user_id = $2
         WHERE NOT m.deleted AND ($3::text IS NULL OR m.body ILIKE $3) AND {filter} LIMIT 100"
    );
    let rows = sqlx::query_as(&sql)
        .bind(ws)
        .bind(user)
        .bind(arg)
        .fetch_all(&st.db)
        .await?;
    Ok(Json(hydrate(&st.db, rows).await?))
}

#[derive(Deserialize)]
pub struct Search {
    q: String,
}

/// Substring match: unlike word-based full-text search it works for Korean without a dictionary.
pub async fn search(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Query(req): Query<Search>,
) -> AppResult<Json<Vec<Message>>> {
    let q = req.q.trim();
    if q.is_empty() {
        return Ok(Json(vec![]));
    }
    let pattern = format!("%{}%", escape_like(q));
    collect(
        &st,
        ws,
        user,
        "true ORDER BY m.created_at DESC",
        Some(pattern),
    )
    .await
}

fn escape_like(q: &str) -> String {
    q.replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}

pub async fn mentions(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Message>>> {
    let filter = "m.user_id <> $2 AND EXISTS
        (SELECT 1 FROM mentions n WHERE n.message_id = m.id AND n.user_id = $2)
        ORDER BY m.created_at DESC";
    collect(&st, ws, user, filter, None).await
}

pub async fn threads(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Message>>> {
    let filter = "m.reply_count > 0 AND (m.user_id = $2 OR EXISTS
        (SELECT 1 FROM messages r WHERE r.parent_id = m.id AND r.user_id = $2 AND NOT r.deleted))
        ORDER BY m.last_reply_at DESC";
    collect(&st, ws, user, filter, None).await
}

pub async fn saved(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Message>>> {
    let filter = "EXISTS
        (SELECT 1 FROM saved_items s WHERE s.message_id = m.id AND s.user_id = $2)
        ORDER BY m.created_at DESC";
    collect(&st, ws, user, filter, None).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_mentions() {
        let id = Uuid::new_v4();
        let m = parse_mentions(&format!("hi <@{id}> and <@nope>"));
        assert_eq!(
            m,
            Mentions {
                users: vec![id],
                everyone: false
            }
        );
        assert!(parse_mentions("<!channel> hello").everyone);
    }

    #[test]
    fn escapes_like_wildcards() {
        assert_eq!(escape_like(r"50%_\"), r"50\%\_\\");
    }
}
