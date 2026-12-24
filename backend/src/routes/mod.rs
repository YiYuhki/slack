mod ai;
pub mod calls;
mod channels;
mod docs;
mod export;
pub mod files;
mod integrations;
pub mod later;
pub mod messages;
mod users;
mod workspaces;

use axum::{
    extract::DefaultBodyLimit,
    routing::{delete, get, post, put},
    Router,
};
use sqlx::PgPool;
use tokio::sync::{Semaphore, SemaphorePermit};
use uuid::Uuid;

use crate::{
    error::{bad, AppError, AppResult},
    live, AppState,
};

pub fn router() -> Router<AppState> {
    let api = Router::new()
        .route("/auth/register", post(users::register))
        .route("/auth/login", post(users::login))
        .route("/config", get(users::server_config))
        .route("/auth/forgot", post(users::forgot))
        .route("/auth/reset", post(users::reset))
        .route("/auth/logout", post(users::logout))
        .route("/auth/verify", post(users::verify))
        .route("/auth/google", post(users::google_start))
        .route("/auth/google/callback", get(users::google_callback))
        .route("/auth/google/finish", post(users::google_finish))
        .route("/me/password", put(users::change_password))
        .route("/me/avatar", put(users::set_avatar))
        .route("/me/quiet", put(users::set_quiet))
        .route("/me/delete", post(users::delete_account))
        .route("/me/devices", post(users::add_device))
        .route("/me/devices/{token}", delete(users::remove_device))
        .route("/me", get(users::me).patch(users::update_me))
        .route(
            "/workspaces",
            get(workspaces::list).post(workspaces::create),
        )
        .route("/workspaces/join", post(workspaces::join))
        .route("/workspaces/{id}", axum::routing::patch(workspaces::rename))
        .route("/workspaces/{id}/invite", post(workspaces::rotate_invite))
        .route("/workspaces/{id}/ai", put(ai::set_enabled))
        .route("/workspaces/{id}/ask", post(ai::ask))
        .route("/channels/{id}/summary", post(ai::summary))
        .route("/channels/{id}/tasks", post(ai::tasks))
        .route("/messages/{id}/translate", post(ai::translate))
        .route("/workspaces/{id}/export", post(export::start))
        .route("/exports/{token}", get(export::download))
        .route("/channels/{id}/docs", get(docs::list).post(docs::create))
        .route(
            "/docs/{id}",
            get(docs::get).put(docs::save).delete(docs::delete),
        )
        .route("/docs/{id}/revisions", get(docs::revisions))
        .route("/docs/{id}/revisions/{revision}", get(docs::revision))
        .route("/messages/{id}/vote", post(messages::vote))
        .route("/messages/{id}/poll", put(messages::close_poll))
        .route("/workspaces/{id}/members", get(workspaces::members))
        .route(
            "/workspaces/{id}/members/{user}",
            axum::routing::patch(workspaces::set_role).delete(workspaces::remove_member),
        )
        .route(
            "/workspaces/{id}/emoji",
            get(integrations::list_emoji).post(integrations::add_emoji),
        )
        .route(
            "/workspaces/{id}/emoji/{name}",
            delete(integrations::delete_emoji),
        )
        .route("/workspaces/{id}/scheduled", get(later::list_scheduled))
        .route("/scheduled/{id}", delete(later::cancel_scheduled))
        .route(
            "/workspaces/{id}/reminders",
            get(later::list_reminders).post(later::remind),
        )
        .route("/reminders/{id}", delete(later::delete_reminder))
        .route("/channels/{id}/scheduled", post(later::schedule))
        .route("/channels/{id}/notify", put(channels::set_notify))
        .route(
            "/channels/{id}/call",
            post(calls::join)
                .put(calls::keep_alive)
                .delete(calls::leave),
        )
        .route(
            "/channels/{id}/webhooks",
            get(integrations::list_webhooks).post(integrations::create_webhook),
        )
        .route("/webhooks/{id}", delete(integrations::delete_webhook))
        .route("/hooks/{secret}", post(integrations::receive))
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
        .route("/workspaces/{id}/saved/ids", get(messages::saved_ids))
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
        .route("/ws", get(live::handler))
        .nest("/api", api)
}

/// For what takes the database long. Few at once: one person's flood of searches would otherwise
/// hold every connection of the pool, and everybody else would wait.
static HEAVY: Semaphore = Semaphore::const_new(5);

async fn heavy() -> SemaphorePermit<'static> {
    HEAVY.acquire().await.expect("is never closed")
}

/// Trims `value` and checks it is 1..=max characters.
fn required(value: &str, max: usize, label: &str) -> AppResult<String> {
    let value = value.trim();
    if value.is_empty() || value.chars().count() > max {
        return Err(bad(&format!("{label}: 1~{max}자로 입력해 주세요")));
    }
    Ok(value.to_owned())
}

async fn role_of(db: &PgPool, workspace: Uuid, user: Uuid) -> AppResult<String> {
    sqlx::query_scalar(
        "SELECT role FROM workspace_members WHERE workspace_id = $1 AND user_id = $2",
    )
    .bind(workspace)
    .bind(user)
    .fetch_optional(db)
    .await?
    .ok_or(AppError::Forbidden)
}

async fn require_admin(db: &PgPool, workspace: Uuid, user: Uuid) -> AppResult<()> {
    match role_of(db, workspace, user).await?.as_str() {
        "owner" | "admin" => Ok(()),
        _ => Err(AppError::Forbidden),
    }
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
