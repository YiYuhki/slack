use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use uuid::Uuid;

use super::{
    calls, channel_access, messages::limit_writes, require_member, require_workspace, required,
};
use crate::{
    auth::AuthUser,
    clock::Moment,
    error::{bad, AppError, AppResult},
    AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct Channel {
    id: Uuid,
    kind: String,
    name: Option<String>,
    topic: String,
    is_default: bool,
    starred: bool,
    last_read_at: Moment,
    notify: String,
    call_user_ids: Vec<Uuid>,
    unread_count: i64,
    mention_count: i64,
    /// Everyone in the conversation; only filled for DMs.
    dm_user_ids: Vec<Uuid>,
}

/// `$1` workspace, `$2` user, `$3` optional single channel. Counting what is unread stops at
/// 100, which clients show as "99+", so channels nobody reads do not slow the list down.
const MY_CHANNELS: &str = "
    WITH mine AS (
        SELECT c.*, cm.starred, cm.last_read_at, cm.notify FROM channels c
        JOIN channel_members cm ON cm.channel_id = c.id AND cm.user_id = $2
        WHERE c.workspace_id = $1 AND ($3::uuid IS NULL OR c.id = $3)
    )
    SELECT c.id, c.kind, c.name, c.topic, c.is_default, c.starred, c.last_read_at, c.notify,
        ARRAY(SELECT user_id FROM call_participants p WHERE p.channel_id = c.id) AS call_user_ids,
        (SELECT count(*) FROM (
            SELECT 1 FROM messages m
            WHERE m.channel_id = c.id AND (m.parent_id IS NULL OR m.broadcast)
              AND m.created_at > c.last_read_at AND NOT m.deleted
              AND (m.user_id <> $2 OR m.bot_name IS NOT NULL)
            LIMIT 100) unread) AS unread_count,
        (SELECT count(*) FROM (
            SELECT 1 FROM mentions x
            WHERE x.user_id = $2 AND x.channel_id = c.id AND x.created_at > c.last_read_at
            LIMIT 100) mentioned) AS mention_count,
        CASE WHEN c.kind = 'dm'
            THEN ARRAY(SELECT user_id FROM channel_members WHERE channel_id = c.id ORDER BY user_id)
            ELSE '{}'::uuid[] END AS dm_user_ids
    FROM mine c
    ORDER BY c.is_default DESC, CASE WHEN c.is_default THEN c.id END, c.name NULLS LAST, c.id";

async fn load(st: &AppState, ws: Uuid, user: Uuid, channel: Uuid) -> AppResult<Json<Channel>> {
    let row = sqlx::query_as(MY_CHANNELS)
        .bind(ws)
        .bind(user)
        .bind(channel)
        .fetch_one(&st.db)
        .await?;
    Ok(Json(row))
}

pub async fn list(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Channel>>> {
    require_workspace(&st.db, ws, user).await?;
    let rows = sqlx::query_as(MY_CHANNELS)
        .bind(ws)
        .bind(user)
        .bind(None::<Uuid>)
        .fetch_all(&st.db)
        .await?;
    Ok(Json(rows))
}

#[derive(Serialize, sqlx::FromRow)]
pub struct BrowseRow {
    id: Uuid,
    name: String,
    topic: String,
    member_count: i64,
    joined: bool,
}

pub async fn browse(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<BrowseRow>>> {
    require_workspace(&st.db, ws, user).await?;
    let rows = sqlx::query_as(
        "SELECT c.id, c.name, c.topic, count(cm.user_id) AS member_count,
                coalesce(bool_or(cm.user_id = $2), false) AS joined
         FROM channels c LEFT JOIN channel_members cm ON cm.channel_id = c.id
         WHERE c.workspace_id = $1 AND c.kind = 'public'
         GROUP BY c.id ORDER BY c.name",
    )
    .bind(ws)
    .bind(user)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

/// "Project Plan" -> "project-plan"; letters of any script are allowed.
fn normalize_name(raw: &str) -> AppResult<String> {
    let name = raw.trim().trim_start_matches('#').to_lowercase();
    let name = name.split_whitespace().collect::<Vec<_>>().join("-");
    if !name
        .chars()
        .all(|c| c.is_alphanumeric() || c == '-' || c == '_')
    {
        return Err(bad("채널 이름에는 문자, 숫자, -, _ 만 쓸 수 있습니다"));
    }
    required(&name, 80, "채널 이름")
}

fn name_taken(e: sqlx::Error) -> AppError {
    match AppError::from(e) {
        AppError::Conflict(_) => AppError::Conflict("이미 사용 중인 채널 이름입니다".into()),
        other => other,
    }
}

#[derive(Deserialize)]
pub struct Create {
    name: String,
    #[serde(default)]
    topic: String,
    #[serde(default)]
    private: bool,
}

pub async fn create(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Json(req): Json<Create>,
) -> AppResult<Json<Channel>> {
    limit_writes(&st, user).await?;
    require_workspace(&st.db, ws, user).await?;
    let name = normalize_name(&req.name)?;
    let topic = check_topic(&req.topic)?;
    let mut tx = st.db.begin().await?;
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO channels (workspace_id, kind, name, topic) VALUES ($1, $2, $3, $4) RETURNING id",
    )
    .bind(ws)
    .bind(if req.private { "private" } else { "public" })
    .bind(name)
    .bind(topic)
    .fetch_one(&mut *tx)
    .await
    .map_err(name_taken)?;
    sqlx::query("INSERT INTO channel_members (channel_id, user_id) VALUES ($1, $2)")
        .bind(id)
        .bind(user)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    st.publish(&[user], json!({ "type": "channels_changed" }))
        .await?;
    load(&st, ws, user, id).await
}

fn check_topic(topic: &str) -> AppResult<&str> {
    let topic = topic.trim();
    if topic.chars().count() > 250 {
        return Err(bad("주제는 250자까지 입력할 수 있습니다"));
    }
    Ok(topic)
}

#[derive(Deserialize)]
pub struct Update {
    name: String,
    topic: String,
}

pub async fn update(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Update>,
) -> AppResult<Json<Channel>> {
    limit_writes(&st, user).await?;
    let access = require_member(&st.db, id, user).await?;
    if access.kind == "dm" {
        return Err(bad("다이렉트 메시지는 수정할 수 없습니다"));
    }
    let (name, topic) = (normalize_name(&req.name)?, check_topic(&req.topic)?);
    sqlx::query("UPDATE channels SET name = $2, topic = $3 WHERE id = $1")
        .bind(id)
        .bind(&name)
        .bind(topic)
        .execute(&st.db)
        .await
        .map_err(name_taken)?;
    let event = json!({
        "type": "channel_renamed", "channel_id": id, "name": name, "topic": topic,
    });
    st.emit_channel(id, event).await?;
    load(&st, access.workspace_id, user, id).await
}

#[derive(Deserialize)]
pub struct Users {
    user_ids: Vec<Uuid>,
}

async fn all_in_workspace(st: &AppState, ws: Uuid, users: &[Uuid]) -> AppResult<()> {
    let n: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM workspace_members WHERE workspace_id = $1 AND user_id = ANY($2)",
    )
    .bind(ws)
    .bind(users)
    .fetch_one(&st.db)
    .await?;
    if n as usize != users.len() {
        return Err(bad("워크스페이스 멤버가 아닌 사용자가 있습니다"));
    }
    Ok(())
}

pub async fn open_dm(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Json(req): Json<Users>,
) -> AppResult<Json<Channel>> {
    limit_writes(&st, user).await?;
    require_workspace(&st.db, ws, user).await?;
    let mut users = req.user_ids;
    users.push(user);
    users.sort();
    users.dedup();
    if users.len() > 9 {
        return Err(bad("그룹 대화는 최대 9명까지 가능합니다"));
    }
    all_in_workspace(&st, ws, &users).await?;
    let key = users
        .iter()
        .map(Uuid::to_string)
        .collect::<Vec<_>>()
        .join(",");

    let mut tx = st.db.begin().await?;
    let created: Option<Uuid> = sqlx::query_scalar(
        "INSERT INTO channels (workspace_id, kind, dm_key) VALUES ($1, 'dm', $2)
         ON CONFLICT (workspace_id, dm_key) DO NOTHING RETURNING id",
    )
    .bind(ws)
    .bind(&key)
    .fetch_optional(&mut *tx)
    .await?;
    let id = match created {
        Some(id) => {
            sqlx::query(
                "INSERT INTO channel_members (channel_id, user_id) SELECT $1, unnest($2::uuid[])",
            )
            .bind(id)
            .bind(&users)
            .execute(&mut *tx)
            .await?;
            id
        }
        None => {
            sqlx::query_scalar("SELECT id FROM channels WHERE workspace_id = $1 AND dm_key = $2")
                .bind(ws)
                .bind(&key)
                .fetch_one(&mut *tx)
                .await?
        }
    };
    tx.commit().await?;
    if created.is_some() {
        st.publish(&users, json!({ "type": "channels_changed" }))
            .await?;
    }
    load(&st, ws, user, id).await
}

async fn insert_members(st: &AppState, channel: Uuid, users: &[Uuid]) -> AppResult<()> {
    sqlx::query(
        "INSERT INTO channel_members (channel_id, user_id) SELECT $1, unnest($2::uuid[])
         ON CONFLICT DO NOTHING",
    )
    .bind(channel)
    .bind(users)
    .execute(&st.db)
    .await?;
    st.publish(users, json!({ "type": "channels_changed" }))
        .await?;
    Ok(())
}

pub async fn join(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Channel>> {
    limit_writes(&st, user).await?;
    // channel_access only succeeds for non-members when the channel is public.
    let access = channel_access(&st.db, id, user).await?;
    insert_members(&st, id, &[user]).await?;
    load(&st, access.workspace_id, user, id).await
}

pub async fn leave(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    limit_writes(&st, user).await?;
    let access = require_member(&st.db, id, user).await?;
    if access.kind == "dm" || access.is_default {
        return Err(bad("이 대화에서는 나갈 수 없습니다"));
    }
    sqlx::query("DELETE FROM channel_members WHERE channel_id = $1 AND user_id = $2")
        .bind(id)
        .bind(user)
        .execute(&st.db)
        .await?;
    st.publish(&[user], json!({ "type": "channels_changed" }))
        .await?;
    calls::kick(&st, user, vec![id]);
    Ok(StatusCode::NO_CONTENT)
}

pub async fn members(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Vec<Uuid>>> {
    channel_access(&st.db, id, user).await?;
    Ok(Json(st.channel_audience(id).await?))
}

pub async fn add_members(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Users>,
) -> AppResult<StatusCode> {
    limit_writes(&st, user).await?;
    let access = require_member(&st.db, id, user).await?;
    if access.kind == "dm" {
        return Err(bad("다이렉트 메시지에는 멤버를 추가할 수 없습니다"));
    }
    let mut users = req.user_ids;
    users.sort();
    users.dedup();
    all_in_workspace(&st, access.workspace_id, &users).await?;
    insert_members(&st, id, &users).await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn mark_read(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    sqlx::query(
        "UPDATE channel_members SET last_read_at = now() WHERE channel_id = $1 AND user_id = $2",
    )
    .bind(id)
    .bind(user)
    .execute(&st.db)
    .await?;
    // Clears the badge on the user's other devices.
    st.publish(&[user], json!({ "type": "read", "channel_id": id }))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct Star {
    value: bool,
}

pub async fn star(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Star>,
) -> AppResult<StatusCode> {
    require_member(&st.db, id, user).await?;
    sqlx::query("UPDATE channel_members SET starred = $3 WHERE channel_id = $1 AND user_id = $2")
        .bind(id)
        .bind(user)
        .bind(req.value)
        .execute(&st.db)
        .await?;
    st.publish(&[user], json!({ "type": "channels_changed" }))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct Notify {
    level: String,
}

pub async fn set_notify(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Notify>,
) -> AppResult<StatusCode> {
    require_member(&st.db, id, user).await?;
    if !["all", "mentions", "none"].contains(&req.level.as_str()) {
        return Err(bad("알 수 없는 알림 설정입니다"));
    }
    sqlx::query("UPDATE channel_members SET notify = $3 WHERE channel_id = $1 AND user_id = $2")
        .bind(id)
        .bind(user)
        .bind(req.level)
        .execute(&st.db)
        .await?;
    st.publish(&[user], json!({ "type": "channels_changed" }))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::normalize_name;

    #[test]
    fn normalizes_channel_names() {
        assert_eq!(normalize_name("#Project  Plan").unwrap(), "project-plan");
        assert_eq!(normalize_name(" 디자인 팀 ").unwrap(), "디자인-팀");
        assert!(normalize_name("a/b").is_err());
        assert!(normalize_name("  ").is_err());
    }
}
