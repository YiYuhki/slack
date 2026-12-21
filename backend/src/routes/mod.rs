mod channels;
mod files;
mod messages;
mod users;
mod workspaces;

use axum::{
    extract::DefaultBodyLimit,
    routing::{get, post, put},
    Router,
};
use sqlx::PgPool;
use uuid::Uuid;

use crate::{
    error::{bad, AppError, AppResult},
    ws, AppState,
};

pub fn router() -> Router<AppState> {
    let api = Router::new()
        .route("/auth/register", post(users::register))
        .route("/auth/login", post(users::login))
        .route("/me", get(users::me).patch(users::update_me))
        .route(
            "/workspaces",
            get(workspaces::list).post(workspaces::create),
        )
        .route("/workspaces/join", post(workspaces::join))
        .route("/workspaces/{id}/members", get(workspaces::members))
        .route(
            "/workspaces/{id}/channels",
            get(channels::list).post(channels::create),
        )
        .route("/workspaces/{id}/channels/browse", get(channels::browse))
        .route("/workspaces/{id}/dms", post(channels::open_dm))
        .route("/workspaces/{id}/search", get(messages::search))
        .route("/workspaces/{id}/mentions", get(messages::mentions))
        .route("/workspaces/{id}/threads", get(messages::threads))
        .route("/workspaces/{id}/saved", get(messages::saved))
        .route("/channels/{id}", axum::routing::patch(channels::update))
        .route("/channels/{id}/join", post(channels::join))
        .route("/channels/{id}/leave", post(channels::leave))
        .route("/channels/{id}/read", post(channels::mark_read))
        .route("/channels/{id}/star", put(channels::star))
        .route(
            "/channels/{id}/members",
            get(channels::members).post(channels::add_members),
        )
        .route(
            "/channels/{id}/messages",
            get(messages::list).post(messages::send),
        )
        .route("/channels/{id}/pins", get(messages::pins))
        .route(
            "/messages/{id}",
            axum::routing::patch(messages::edit).delete(messages::delete),
        )
        .route("/messages/{id}/thread", get(messages::thread))
        .route("/messages/{id}/reactions", post(messages::react))
        .route("/messages/{id}/pin", put(messages::pin))
        .route("/messages/{id}/save", put(messages::save))
        .route(
            "/files",
            post(files::upload).layer(DefaultBodyLimit::max(files::MAX_BYTES + 64 * 1024)),
        )
        .route("/files/{id}", get(files::download));
    Router::new()
        .route("/health", get(|| async { "ok" }))
        .route("/ws", get(ws::handler))
        .nest("/api", api)
}

/// Trims `value` and checks it is 1..=max characters.
fn required(value: &str, max: usize, label: &str) -> AppResult<String> {
    let value = value.trim();
    if value.is_empty() || value.chars().count() > max {
        return Err(bad(&format!("{label}: 1~{max}자로 입력해 주세요")));
    }
    Ok(value.to_owned())
}

async fn require_workspace(db: &PgPool, workspace: Uuid, user: Uuid) -> AppResult<()> {
    let ok: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM workspace_members WHERE workspace_id = $1 AND user_id = $2)",
    )
    .bind(workspace)
    .bind(user)
    .fetch_one(db)
    .await?;
    ok.then_some(()).ok_or(AppError::Forbidden)
}

#[derive(sqlx::FromRow)]
struct Access {
    workspace_id: Uuid,
    kind: String,
    is_default: bool,
    is_member: bool,
}

/// Public channels are readable by the whole workspace; everything else needs membership.
/// Channels the caller cannot see are reported as missing.
async fn channel_access(db: &PgPool, channel: Uuid, user: Uuid) -> AppResult<Access> {
    let access: Access = sqlx::query_as(
        "SELECT c.workspace_id, c.kind, c.is_default, cm.user_id IS NOT NULL AS is_member
         FROM channels c
         JOIN workspace_members wm ON wm.workspace_id = c.workspace_id AND wm.user_id = $2
         LEFT JOIN channel_members cm ON cm.channel_id = c.id AND cm.user_id = $2
         WHERE c.id = $1",
    )
    .bind(channel)
    .bind(user)
    .fetch_one(db)
    .await?;
    if access.is_member || access.kind == "public" {
        Ok(access)
    } else {
        Err(AppError::NotFound)
    }
}

async fn require_member(db: &PgPool, channel: Uuid, user: Uuid) -> AppResult<Access> {
    let access = channel_access(db, channel, user).await?;
    if access.is_member {
        Ok(access)
    } else {
        Err(AppError::Forbidden)
    }
}
