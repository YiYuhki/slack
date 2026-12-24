use std::{collections::HashMap, sync::LazyLock};

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sqlx::{PgConnection, PgPool, QueryBuilder};
use uuid::Uuid;

use super::{
    channel_access, files, heavy, integrations, require_admin, require_member, require_workspace,
    required,
};
use crate::{
    auth::{throttle, AuthUser},
    clock::Moment,
    error::{bad, AppError, AppResult},
    net, push, AppState,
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

#[derive(Serialize)]
struct PollOption {
    text: String,
    user_ids: Vec<Uuid>,
}

#[derive(Serialize)]
pub struct Poll {
    options: Vec<PollOption>,
    multiple: bool,
    closed: bool,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Message {
    pub id: Uuid,
    pub channel_id: Uuid,
    pub user_id: Uuid,
    pub parent_id: Option<Uuid>,
    pub body: String,
    /// Set when an integration posted it; `user_id` is then whoever set that up.
    bot_name: Option<String>,
    previews: serde_json::Value,
    broadcast: bool,
    pinned: bool,
    deleted: bool,
    reply_count: i32,
    last_reply_at: Option<Moment>,
    created_at: Moment,
    edited_at: Option<Moment>,
    #[sqlx(skip)]
    reactions: Vec<Reaction>,
    #[sqlx(skip)]
    pub files: Vec<FileInfo>,
    /// The body is its question.
    #[sqlx(skip)]
    poll: Option<Poll>,
}

/// Attaches reactions, files and polls with one query each, whatever the page size.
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
    let polls: Vec<(Uuid, Vec<String>, bool, bool)> = sqlx::query_as(
        "SELECT message_id, options, multiple, closed FROM polls WHERE message_id = ANY($1)",
    )
    .bind(&ids)
    .fetch_all(db)
    .await?;
    let votes: Vec<(Uuid, i32, Vec<Uuid>)> = if polls.is_empty() {
        vec![]
    } else {
        sqlx::query_as(
            "SELECT message_id, choice, array_agg(user_id ORDER BY created_at)
             FROM poll_votes WHERE message_id = ANY($1) GROUP BY message_id, choice",
        )
        .bind(&ids)
        .fetch_all(db)
        .await?
    };
    let index: HashMap<Uuid, usize> = ids.into_iter().enumerate().map(|(i, id)| (id, i)).collect();
    for r in reactions {
        rows[index[&r.message_id]].reactions.push(r);
    }
    for f in files {
        if let Some(id) = f.message_id {
            rows[index[&id]].files.push(f);
        }
    }
    for (id, options, multiple, closed) in polls {
        let options = options.into_iter().map(|text| PollOption {
            text,
            user_ids: vec![],
        });
        rows[index[&id]].poll = Some(Poll {
            options: options.collect(),
            multiple,
            closed,
        });
    }
    for (id, choice, user_ids) in votes {
        let poll = rows[index[&id]].poll.as_mut();
        if let Some(option) = poll.and_then(|p| p.options.get_mut(choice as usize)) {
            option.user_ids = user_ids;
        }
    }
    Ok(rows)
}

/// In the order of `ids`.
pub async fn by_ids(st: &AppState, ids: &[Uuid]) -> AppResult<Vec<Message>> {
    let rows = sqlx::query_as(
        "SELECT * FROM messages WHERE id = ANY($1) AND NOT deleted
         ORDER BY array_position($1, id)",
    )
    .bind(ids)
    .fetch_all(&st.db)
    .await?;
    hydrate(&st.db, rows).await
}

/// Everything in a channel, replies included, oldest first and a page at a time.
pub async fn page_for_export(
    st: &AppState,
    channel: Uuid,
    after: Option<Uuid>,
) -> AppResult<Vec<Message>> {
    let rows = sqlx::query_as(
        "SELECT * FROM messages WHERE channel_id = $1 AND ($2::uuid IS NULL OR id > $2)
         ORDER BY id LIMIT 1000",
    )
    .bind(channel)
    .bind(after)
    .fetch_all(&st.db)
    .await?;
    hydrate(&st.db, rows).await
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

/// Tells the channel what one person did to a message, not the whole message with everybody's
/// votes and reactions: in a large channel that adds up. The caller gets the message.
async fn emit_change(st: &AppState, id: Uuid, event: Value) -> AppResult<Message> {
    let msg = load(&st.db, id).await?;
    st.emit_channel(msg.channel_id, event).await?;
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

/// At most one of these; none means the latest messages.
#[derive(Deserialize)]
pub struct Page {
    before: Option<Uuid>,
    after: Option<Uuid>,
    around: Option<Uuid>,
}

const PAGE: i64 = 50;

/// Always returned oldest to newest. A page shorter than 50 means that end was reached;
/// `around` returns up to 25 on each side of the message, plus the message itself.
pub async fn list(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Query(page): Query<Page>,
) -> AppResult<Json<Vec<Message>>> {
    channel_access(&st.db, channel, user).await?;
    let rows = match page {
        Page {
            around: Some(id), ..
        } => {
            let mut rows = older(&st, channel, Some(id), PAGE / 2).await?;
            rows.extend(newer(&st, channel, id, ">=", PAGE / 2 + 1).await?);
            rows
        }
        Page {
            after: Some(id), ..
        } => newer(&st, channel, id, ">", PAGE).await?,
        Page { before, .. } => older(&st, channel, before, PAGE).await?,
    };
    Ok(Json(hydrate(&st.db, rows).await?))
}

async fn older(
    st: &AppState,
    channel: Uuid,
    before: Option<Uuid>,
    limit: i64,
) -> AppResult<Vec<Message>> {
    let mut rows: Vec<Message> = sqlx::query_as(
        "SELECT * FROM messages
         WHERE channel_id = $1 AND (parent_id IS NULL OR broadcast)
           AND ($2::uuid IS NULL OR
                (created_at, id) < (SELECT created_at, id FROM messages WHERE id = $2))
         ORDER BY created_at DESC, id DESC LIMIT $3",
    )
    .bind(channel)
    .bind(before)
    .bind(limit)
    .fetch_all(&st.db)
    .await?;
    rows.reverse();
    Ok(rows)
}

async fn newer(
    st: &AppState,
    channel: Uuid,
    from: Uuid,
    op: &str,
    limit: i64,
) -> AppResult<Vec<Message>> {
    Ok(sqlx::query_as(&format!(
        "SELECT * FROM messages
         WHERE channel_id = $1 AND (parent_id IS NULL OR broadcast)
           AND (created_at, id) {op} (SELECT created_at, id FROM messages WHERE id = $2)
         ORDER BY created_at, id LIMIT $3"
    ))
    .bind(channel)
    .bind(from)
    .bind(limit)
    .fetch_all(&st.db)
    .await?)
}

#[derive(Deserialize)]
pub struct Replies {
    before: Option<Uuid>,
}

const REPLIES: i64 = 200;

/// The first message and then up to 200 replies, oldest first: the latest, or those before one.
/// Fewer mean that the beginning was reached.
pub async fn thread(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Query(page): Query<Replies>,
) -> AppResult<Json<Vec<Message>>> {
    let mut rows: Vec<Message> = sqlx::query_as("SELECT * FROM messages WHERE id = $1")
        .bind(id)
        .fetch_all(&st.db)
        .await?;
    let parent = rows.first().ok_or(AppError::NotFound)?;
    channel_access(&st.db, parent.channel_id, user).await?;
    let mut replies: Vec<Message> = sqlx::query_as(
        "SELECT * FROM messages
         WHERE parent_id = $1 AND ($2::uuid IS NULL OR
               (created_at, id) < (SELECT created_at, id FROM messages WHERE id = $2))
         ORDER BY created_at DESC, id DESC LIMIT $3",
    )
    .bind(id)
    .bind(page.before)
    .bind(REPLIES)
    .fetch_all(&st.db)
    .await?;
    replies.reverse();
    rows.append(&mut replies);
    Ok(Json(hydrate(&st.db, rows).await?))
}

pub fn check_body(body: &str) -> AppResult<&str> {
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

static USER_MENTION: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"<@([0-9a-fA-F-]{36})>").unwrap());

/// Mentions are stored as `<@uuid>` and `<!channel>` so renames never break them.
fn parse_mentions(body: &str) -> Mentions {
    Mentions {
        users: USER_MENTION
            .captures_iter(body)
            .filter_map(|c| c[1].parse().ok())
            .collect(),
        everyone: body.contains("<!channel>"),
    }
}

/// Only people in the channel can be mentioned; others could not open the message. Nobody mentions
/// themselves, but an integration may mention whoever set it up.
async fn store_mentions(conn: &mut PgConnection, message: Uuid, body: &str) -> AppResult<()> {
    let m = parse_mentions(body);
    sqlx::query("DELETE FROM mentions WHERE message_id = $1")
        .bind(message)
        .execute(&mut *conn)
        .await?;
    sqlx::query(
        "INSERT INTO mentions (message_id, user_id, channel_id, created_at)
         SELECT m.id, cm.user_id, m.channel_id, m.created_at
         FROM messages m JOIN channel_members cm ON cm.channel_id = m.channel_id
         WHERE m.id = $1 AND (cm.user_id <> m.user_id OR m.bot_name IS NOT NULL)
           AND ($2 OR cm.user_id = ANY($3))",
    )
    .bind(message)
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
    poll: Option<NewPoll>,
}

#[derive(Deserialize)]
pub struct NewPoll {
    options: Vec<String>,
    #[serde(default)]
    multiple: bool,
}

pub async fn send(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Json(req): Json<Send>,
) -> AppResult<Json<Message>> {
    limit_writes(&st, user).await?;
    let new = New {
        parent_id: req.parent_id,
        broadcast: req.broadcast,
        file_ids: req.file_ids,
        poll: req.poll,
        ..New::text(channel, user, req.body)
    };
    Ok(Json(create(&st, new).await?))
}

/// Far above what a person does by hand; every write reaches a whole channel or workspace.
pub async fn limit_writes(st: &AppState, user: Uuid) -> AppResult<()> {
    throttle(st, &format!("write:{user}"), 240, 1).await
}

pub struct New {
    pub channel_id: Uuid,
    pub user_id: Uuid,
    pub body: String,
    pub parent_id: Option<Uuid>,
    pub broadcast: bool,
    pub file_ids: Vec<Uuid>,
    pub bot_name: Option<String>,
    pub poll: Option<NewPoll>,
}

impl New {
    pub fn text(channel_id: Uuid, user_id: Uuid, body: String) -> Self {
        Self {
            channel_id,
            user_id,
            body,
            parent_id: None,
            broadcast: false,
            file_ids: vec![],
            bot_name: None,
            poll: None,
        }
    }
}

/// The single way a message comes into being, whoever or whatever wrote it.
pub async fn create(st: &AppState, new: New) -> AppResult<Message> {
    let access = require_member(&st.db, new.channel_id, new.user_id).await?;
    let body = check_body(&new.body)?;
    if body.is_empty() && new.file_ids.is_empty() {
        return Err(bad("메시지를 입력해 주세요"));
    }
    if let Some(poll) = &new.poll {
        if body.is_empty() || !(2..=10).contains(&poll.options.len()) {
            return Err(bad("투표에는 질문과 2~10개의 항목이 필요합니다"));
        }
    }
    let mut tx = st.db.begin().await?;
    if let Some(parent) = new.parent_id {
        let updated = sqlx::query(
            "UPDATE messages SET reply_count = reply_count + 1, last_reply_at = now()
             WHERE id = $1 AND channel_id = $2 AND parent_id IS NULL AND NOT deleted",
        )
        .bind(parent)
        .bind(new.channel_id)
        .execute(&mut *tx)
        .await?
        .rows_affected();
        if updated == 0 {
            return Err(bad("답글을 달 수 없는 메시지입니다"));
        }
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO messages (channel_id, user_id, parent_id, body, broadcast, bot_name)
         VALUES ($1, $2, $3, $4, $5, $6) RETURNING id",
    )
    .bind(new.channel_id)
    .bind(new.user_id)
    .bind(new.parent_id)
    .bind(body)
    .bind(new.broadcast && new.parent_id.is_some())
    .bind(&new.bot_name)
    .fetch_one(&mut *tx)
    .await?;
    if !new.file_ids.is_empty() {
        let attached = sqlx::query(
            "UPDATE files f SET message_id = $1
             WHERE id = ANY($2) AND uploader_id = $3 AND message_id IS NULL
               AND NOT EXISTS (SELECT 1 FROM users WHERE avatar_file = f.id)
               AND NOT EXISTS (SELECT 1 FROM custom_emoji WHERE file_id = f.id)",
        )
        .bind(id)
        .bind(&new.file_ids)
        .bind(new.user_id)
        .execute(&mut *tx)
        .await?
        .rows_affected();
        if attached as usize != new.file_ids.len() {
            return Err(bad("첨부할 수 없는 파일입니다"));
        }
    }
    if let Some(poll) = &new.poll {
        let options: Vec<String> = poll
            .options
            .iter()
            .map(|o| required(o, 100, "투표 항목"))
            .collect::<AppResult<_>>()?;
        sqlx::query("INSERT INTO polls (message_id, options, multiple) VALUES ($1, $2, $3)")
            .bind(id)
            .bind(options)
            .bind(poll.multiple)
            .execute(&mut *tx)
            .await?;
    }
    store_mentions(&mut tx, id, body).await?;
    tx.commit().await?;

    let msg = load(&st.db, id).await?;
    let mentioned: Vec<Uuid> =
        sqlx::query_scalar("SELECT user_id FROM mentions WHERE message_id = $1")
            .bind(id)
            .fetch_all(&st.db)
            .await?;
    let notify = recipients(st, &msg).await?;
    // For those looking at another workspace, who do not know its members.
    let names =
        mentioned_names(st, access.workspace_id, std::iter::once(msg.body.as_str())).await?;
    st.emit_channel(
        new.channel_id,
        json!({
            "type": "message_created", "workspace_id": access.workspace_id, "message": msg,
            "mentioned": mentioned, "notify": notify, "names": names,
        }),
    )
    .await?;
    if let Some(parent) = new.parent_id {
        emit_updated(st, parent).await?;
    }
    let (author, channel, text): (String, Option<String>, String) = sqlx::query_as(
        "SELECT u.display_name, c.name, $3::text FROM users u, channels c
         WHERE u.id = $1 AND c.id = $2",
    )
    .bind(new.user_id)
    .bind(new.channel_id)
    .bind(brief(&msg.body, &names))
    .fetch_one(&st.db)
    .await?;
    let sender = new.bot_name.clone().unwrap_or_else(|| author.clone());
    let note = push::Note {
        workspace_id: access.workspace_id,
        channel_id: Some(new.channel_id),
        title: channel.map_or(sender.clone(), |c| format!("{sender} (#{c})")),
        body: if text.is_empty() {
            "파일을 보냈습니다".into()
        } else {
            text
        },
    };
    push::notify(st, notify, note);
    if new.bot_name.is_none() {
        integrations::send_out(st, &msg, author);
    }
    add_previews(st, &msg);
    Ok(msg)
}

/// Who should be alerted: everyone in a DM, people mentioned or taking part in the thread, and
/// those who asked for every message; minus muted channels and people in quiet hours.
async fn recipients(st: &AppState, m: &Message) -> AppResult<Vec<Uuid>> {
    Ok(sqlx::query_scalar(
        "SELECT cm.user_id FROM channel_members cm
         JOIN channels c ON c.id = cm.channel_id
         JOIN workspace_members wm ON wm.workspace_id = c.workspace_id AND wm.user_id = cm.user_id
         JOIN users u ON u.id = cm.user_id
         CROSS JOIN LATERAL (
             SELECT (floor(extract(epoch FROM now()) / 60)::bigint + u.utc_offset + 1440) % 1440 AS minute
         ) t
         WHERE cm.channel_id = $1 AND (cm.user_id <> $2 OR $5) AND cm.notify <> 'none'
           AND (c.kind = 'dm' OR (cm.notify = 'all' AND $4::uuid IS NULL)
                OR EXISTS (SELECT 1 FROM mentions n WHERE n.message_id = $3 AND n.user_id = cm.user_id)
                OR EXISTS (SELECT 1 FROM messages r
                           WHERE (r.id = $4 OR r.parent_id = $4) AND r.user_id = cm.user_id))
           AND (u.snooze_until IS NULL OR u.snooze_until < now())
           AND NOT coalesce(CASE WHEN u.quiet_start <= u.quiet_end
                    THEN t.minute >= u.quiet_start AND t.minute < u.quiet_end
                    ELSE t.minute >= u.quiet_start OR t.minute < u.quiet_end END, false)",
    )
    .bind(m.channel_id)
    .bind(m.user_id)
    .bind(m.id)
    .bind(m.parent_id)
    .bind(m.bot_name.is_some()) // a bot's owner did not write the message
    .fetch_all(&st.db)
    .await?)
}

/// Names of the workspace's people mentioned in the texts, for `with_names`. Anybody else's id
/// can be typed too, but tells nothing.
pub async fn mentioned_names(
    st: &AppState,
    ws: Uuid,
    bodies: impl Iterator<Item = &str>,
) -> AppResult<HashMap<Uuid, String>> {
    let ids: Vec<Uuid> = bodies.flat_map(|b| parse_mentions(b).users).collect();
    let names: Vec<(Uuid, String)> =
        sqlx::query_as(
            "SELECT id, display_name FROM users u WHERE id = ANY($1) AND (
                 EXISTS (SELECT 1 FROM workspace_members WHERE user_id = u.id AND workspace_id = $2)
                 OR EXISTS (SELECT 1 FROM former_members WHERE user_id = u.id AND workspace_id = $2))",
        )
            .bind(&ids)
            .bind(ws)
            .fetch_all(&st.db)
            .await?;
    Ok(names.into_iter().collect())
}

/// Mentions written out as names.
pub fn with_names(body: &str, names: &HashMap<Uuid, String>) -> String {
    let text = USER_MENTION.replace_all(body, |c: &regex::Captures| {
        match c[1].parse().ok().and_then(|id: Uuid| names.get(&id)) {
            Some(name) => format!("@{name}"),
            None => c[0].to_owned(),
        }
    });
    text.replace("<!channel>", "@채널")
}

/// For notifications.
pub fn brief(body: &str, names: &HashMap<Uuid, String>) -> String {
    with_names(body, names).chars().take(300).collect()
}

/// Fetches link previews in the background and updates the message when any are found.
fn add_previews(st: &AppState, msg: &Message) {
    let links = net::links(&msg.body);
    if links.is_empty() {
        return;
    }
    let (st, id, body) = (st.clone(), msg.id, msg.body.clone());
    tokio::spawn(async move {
        let mut found = vec![];
        for url in &links {
            found.extend(net::preview(&st.untrusted_http, url, st.cfg.allow_private_urls).await);
        }
        if found.is_empty() {
            return;
        }
        // Unless the message was edited or deleted meanwhile.
        let saved = sqlx::query(
            "UPDATE messages SET previews = $2 WHERE id = $1 AND body = $3 AND NOT deleted",
        )
        .bind(id)
        .bind(json!(found))
        .bind(body)
        .execute(&st.db)
        .await;
        if saved.is_ok_and(|r| r.rows_affected() > 0) {
            let _ = emit_updated(&st, id).await;
        }
    });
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
    limit_writes(&st, user).await?;
    let msg = actionable(&st, id, user).await?;
    if msg.user_id != user || msg.bot_name.is_some() {
        return Err(AppError::Forbidden);
    }
    let body = check_body(&req.body)?;
    if body.is_empty() && msg.files.is_empty() {
        return Err(bad("메시지를 입력해 주세요"));
    }
    let mut tx = st.db.begin().await?;
    let edited = sqlx::query(
        "UPDATE messages SET body = $2, previews = '[]', edited_at = now()
         WHERE id = $1 AND NOT deleted",
    )
    .bind(id)
    .bind(body)
    .execute(&mut *tx)
    .await?;
    if edited.rows_affected() == 0 {
        return Err(AppError::NotFound); // deleted a moment ago
    }
    store_mentions(&mut tx, id, body).await?;
    tx.commit().await?;
    let msg = emit_updated(&st, id).await?;
    add_previews(&st, &msg);
    Ok(Json(msg))
}

/// Only its author and administrators may do some things to a message.
async fn require_control(st: &AppState, msg: &Message, user: Uuid) -> AppResult<()> {
    if msg.user_id == user {
        return Ok(());
    }
    let access = require_member(&st.db, msg.channel_id, user).await?;
    require_admin(&st.db, access.workspace_id, user).await
}

/// Authors delete their own messages; workspace admins can delete any.
/// The row stays as a tombstone so that threads keep their root.
pub async fn delete(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    limit_writes(&st, user).await?;
    let msg = actionable(&st, id, user).await?;
    require_control(&st, &msg, user).await?;
    let mut tx = st.db.begin().await?;
    let deleted = sqlx::query(
        "UPDATE messages SET deleted = true, body = '', previews = '[]', pinned = false WHERE id = $1 AND NOT deleted",
    )
    .bind(id)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if deleted == 0 {
        return Err(AppError::NotFound);
    }
    for table in ["mentions", "reactions", "saved_items", "files", "polls"] {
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
        files::remove_from_disk(&st, f.id).await;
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

/// A Unicode emoji, or `:name:` of one the message's workspace has added.
async fn is_emoji(st: &AppState, emoji: &str, message: Uuid) -> AppResult<bool> {
    if let Some(name) = emoji.strip_prefix(':').and_then(|e| e.strip_suffix(':')) {
        return Ok(sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM custom_emoji e JOIN channels c USING (workspace_id)
             JOIN messages m ON m.channel_id = c.id WHERE m.id = $1 AND e.name = $2)",
        )
        .bind(message)
        .bind(name)
        .fetch_one(&st.db)
        .await?);
    }
    Ok(looks_like_emoji(emoji))
}

fn looks_like_emoji(s: &str) -> bool {
    // Letters in these blocks, such as the "A" blood type, are emoji.
    let symbol = |c: char| matches!(c as u32, 0x2100..=0x27bf | 0x1f000..=0x1ffff);
    let ok = |c: char| symbol(c) || !(c.is_alphabetic() || c.is_whitespace() || c.is_control());
    s.chars().count() <= 16 && !s.is_ascii() && s.chars().all(ok)
}

pub async fn react(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<React>,
) -> AppResult<Json<Message>> {
    limit_writes(&st, user).await?;
    actionable(&st, id, user).await?;
    let emoji = req.emoji.trim();
    if !is_emoji(&st, emoji, id).await? {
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
        let full: bool = sqlx::query_scalar(
            "SELECT count(DISTINCT emoji) >= 50 AND NOT bool_or(emoji = $2)
             FROM reactions WHERE message_id = $1",
        )
        .bind(id)
        .bind(emoji)
        .fetch_one(&st.db)
        .await?;
        if full {
            return Err(bad("이 메시지에는 반응을 더 추가할 수 없습니다"));
        }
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
    let event = json!({
        "type": "reacted", "message_id": id, "user_id": user, "emoji": emoji, "on": removed == 0,
    });
    Ok(Json(emit_change(&st, id, event).await?))
}

#[derive(Deserialize)]
pub struct Vote {
    choice: i32,
}

/// Casts a vote or takes it back. In a poll with one choice it replaces the previous one.
pub async fn vote(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Vote>,
) -> AppResult<Json<Message>> {
    limit_writes(&st, user).await?;
    actionable(&st, id, user).await?;
    let mut tx = st.db.begin().await?;
    // Locked, so that two clicks at once cannot leave two votes.
    let (count, multiple, closed): (i32, bool, bool) = sqlx::query_as(
        "SELECT cardinality(options), multiple, closed FROM polls WHERE message_id = $1 FOR UPDATE",
    )
    .bind(id)
    .fetch_one(&mut *tx)
    .await?;
    if closed {
        return Err(bad("마감된 투표입니다"));
    }
    if !(0..count).contains(&req.choice) {
        return Err(bad("없는 항목입니다"));
    }
    let removed: Vec<i32> = sqlx::query_scalar(
        "DELETE FROM poll_votes WHERE message_id = $1 AND user_id = $2 AND (choice = $3 OR NOT $4)
         RETURNING choice",
    )
    .bind(id)
    .bind(user)
    .bind(req.choice)
    .bind(multiple)
    .fetch_all(&mut *tx)
    .await?;
    if !removed.contains(&req.choice) {
        sqlx::query("INSERT INTO poll_votes (message_id, user_id, choice) VALUES ($1, $2, $3)")
            .bind(id)
            .bind(user)
            .bind(req.choice)
            .execute(&mut *tx)
            .await?;
    }
    let choices: Vec<i32> =
        sqlx::query_scalar("SELECT choice FROM poll_votes WHERE message_id = $1 AND user_id = $2")
            .bind(id)
            .bind(user)
            .fetch_all(&mut *tx)
            .await?;
    tx.commit().await?;
    let event = json!({ "type": "voted", "message_id": id, "user_id": user, "choices": choices });
    Ok(Json(emit_change(&st, id, event).await?))
}

/// Ends a poll, or opens it again.
pub async fn close_poll(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Flag>,
) -> AppResult<Json<Message>> {
    limit_writes(&st, user).await?;
    let msg = actionable(&st, id, user).await?;
    require_control(&st, &msg, user).await?;
    sqlx::query("UPDATE polls SET closed = $2 WHERE message_id = $1")
        .bind(id)
        .bind(req.value)
        .execute(&st.db)
        .await?;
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
    limit_writes(&st, user).await?;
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
    Query(page): Query<Earlier>,
) -> AppResult<Json<Vec<Message>>> {
    channel_access(&st.db, channel, user).await?;
    let rows = sqlx::query_as(
        "SELECT * FROM messages WHERE channel_id = $1 AND pinned
           AND ($2::timestamptz IS NULL OR created_at < $2)
         ORDER BY created_at DESC LIMIT 100",
    )
    .bind(channel)
    .bind(page.before)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(hydrate(&st.db, rows).await?))
}

/// Lists come 100 at a time, latest first. The next page is what was before the last one's time.
#[derive(Deserialize)]
pub struct Earlier {
    before: Option<Moment>,
}

/// Messages in the caller's channels of one workspace, narrowed by `filter` (uses `$2` = user)
/// and sorted by the time in the column `by`.
async fn collect(
    st: &AppState,
    ws: Uuid,
    user: Uuid,
    page: Earlier,
    by: &str,
    filter: &str,
) -> AppResult<Json<Vec<Message>>> {
    require_workspace(&st.db, ws, user).await?;
    let _turn = heavy().await;
    let sql = format!(
        "{COLLECT} AND {filter} AND ($3::timestamptz IS NULL OR m.{by} < $3)
         ORDER BY m.{by} DESC LIMIT 100"
    );
    let rows = sqlx::query_as(&sql)
        .bind(ws)
        .bind(user)
        .bind(page.before)
        .fetch_all(&st.db)
        .await?;
    Ok(Json(hydrate(&st.db, rows).await?))
}

const COLLECT: &str = "SELECT m.* FROM messages m
    JOIN channels c ON c.id = m.channel_id AND c.workspace_id = $1
    JOIN channel_members cm ON cm.channel_id = c.id AND cm.user_id = $2
    WHERE NOT m.deleted";

#[derive(Deserialize)]
pub struct Search {
    #[serde(default)]
    q: String,
    pub from: Option<Uuid>,
    pub channel: Option<Uuid>,
    pub after: Option<Moment>,
    pub before: Option<Moment>,
    #[serde(default)]
    has_file: bool,
}

impl Search {
    pub fn text(q: &str) -> Self {
        Self {
            q: q.into(),
            from: None,
            channel: None,
            after: None,
            before: None,
            has_file: false,
        }
    }
}

pub async fn search(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Query(req): Query<Search>,
) -> AppResult<Json<Vec<Message>>> {
    require_workspace(&st.db, ws, user).await?;
    // The most expensive read there is.
    throttle(&st, &format!("search:{user}"), 60, 1).await?;
    let found = matches(&st, ws, user, &req).await?;
    let ids: Vec<Uuid> = found.into_iter().map(|(id, _)| id).collect();
    Ok(Json(by_ids(&st, &ids).await?))
}

/// The latest matches in the caller's channels, newest first. Substring match: unlike word-based
/// full-text search it works for Korean without a dictionary.
pub async fn matches(
    st: &AppState,
    ws: Uuid,
    user: Uuid,
    req: &Search,
) -> AppResult<Vec<(Uuid, Moment)>> {
    let _turn = heavy().await;
    let q = req.q.trim();
    let pattern = (!q.is_empty()).then(|| format!("%{}%", escape_like(q)));
    let in_files = "EXISTS (SELECT 1 FROM files f WHERE f.message_id = m.id";
    // One subquery per place to look: a single one with OR could not use the text indexes.
    let mut sql = QueryBuilder::new("SELECT id, created_at FROM messages WHERE id IN (");
    let places = if pattern.is_some() { 2 } else { 1 };
    for place in 0..places {
        if place > 0 {
            sql.push(" UNION ALL ");
        }
        sql.push(
            "(SELECT m.id FROM messages m
              JOIN channels c ON c.id = m.channel_id
              JOIN channel_members cm ON cm.channel_id = c.id
              WHERE NOT m.deleted AND c.workspace_id = ",
        )
        .push_bind(ws)
        .push(" AND cm.user_id = ")
        .push_bind(user);
        if let Some(from) = req.from {
            sql.push(" AND m.bot_name IS NULL AND m.user_id = ")
                .push_bind(from);
        }
        if let Some(channel) = req.channel {
            sql.push(" AND m.channel_id = ").push_bind(channel);
        }
        if let Some(after) = req.after {
            sql.push(" AND m.created_at >= ").push_bind(after);
        }
        if let Some(before) = req.before {
            sql.push(" AND m.created_at < ").push_bind(before);
        }
        if req.has_file {
            sql.push(format!(" AND {in_files})"));
        }
        match (&pattern, place) {
            (Some(p), 0) => {
                sql.push(" AND m.body ILIKE ").push_bind(p);
                // Too short for the trigram index; see the migration that adds this one.
                if q.chars().count() == 2 {
                    sql.push(" AND bigrams(m.body) @> ARRAY[lower(")
                        .push_bind(q)
                        .push(")]");
                }
                &mut sql
            }
            (Some(p), _) => sql
                .push(" AND m.id IN (SELECT message_id FROM files WHERE filename ILIKE ")
                .push_bind(p)
                .push(")"),
            (None, _) => &mut sql,
        };
        sql.push(" ORDER BY m.created_at DESC LIMIT 100)");
    }
    sql.push(") ORDER BY created_at DESC LIMIT 100");
    // Not kept as a prepared statement: the best plan depends on how common the text is.
    Ok(sql
        .build_query_as()
        .persistent(false)
        .fetch_all(&st.db)
        .await?)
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
    Query(page): Query<Earlier>,
) -> AppResult<Json<Vec<Message>>> {
    let filter = "EXISTS
        (SELECT 1 FROM mentions n WHERE n.message_id = m.id AND n.user_id = $2)";
    collect(&st, ws, user, page, "created_at", filter).await
}

pub async fn threads(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Query(page): Query<Earlier>,
) -> AppResult<Json<Vec<Message>>> {
    // Starts from the caller's own messages, of which there are far fewer than threads.
    let filter = "m.reply_count > 0 AND m.id IN
        (SELECT coalesce(r.parent_id, r.id) FROM messages r WHERE r.user_id = $2 AND NOT r.deleted
           AND (r.parent_id IS NOT NULL OR r.reply_count > 0))";
    collect(&st, ws, user, page, "last_reply_at", filter).await
}

pub async fn saved(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
    Query(page): Query<Earlier>,
) -> AppResult<Json<Vec<Message>>> {
    let filter = "EXISTS
        (SELECT 1 FROM saved_items s WHERE s.message_id = m.id AND s.user_id = $2)";
    collect(&st, ws, user, page, "created_at", filter).await
}

/// All of them, to mark saved messages wherever they are shown.
pub async fn saved_ids(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Vec<Uuid>>> {
    require_workspace(&st.db, ws, user).await?;
    let ids = sqlx::query_scalar(
        "SELECT s.message_id FROM saved_items s JOIN messages m ON m.id = s.message_id
         JOIN channels c ON c.id = m.channel_id WHERE s.user_id = $1 AND c.workspace_id = $2",
    )
    .bind(user)
    .bind(ws)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(ids))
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
    fn accepts_only_emoji() {
        for e in ["👍", "❤️", "👨‍👩‍👧‍👦", "🇰🇷", "🅰️", "#️⃣", "🏴󠁧󠁢󠁥󠁮󠁧󠁿"]
        {
            assert!(looks_like_emoji(e), "{e}");
        }
        for e in ["", "abc", "가", "1", "👍 👍"] {
            assert!(!looks_like_emoji(e), "{e}");
        }
    }

    #[test]
    fn escapes_like_wildcards() {
        assert_eq!(escape_like(r"50%_\"), r"50\%\_\\");
    }
}
