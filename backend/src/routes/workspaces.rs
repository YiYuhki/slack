use axum::{
    extract::{Path, State},
    Json,
};
use rand::{distributions::Alphanumeric, Rng};
use serde::{Deserialize, Serialize};
use serde_json::json;
use uuid::Uuid;

use super::{require_workspace, required};
use crate::{
    auth::AuthUser,
    error::{AppError, AppResult},
    AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct Workspace {
    id: Uuid,
    name: String,
    invite_code: String,
}

pub async fn list(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
) -> AppResult<Json<Vec<Workspace>>> {
    let rows = sqlx::query_as(
        "SELECT w.id, w.name, w.invite_code FROM workspaces w
         JOIN workspace_members m ON m.workspace_id = w.id
         WHERE m.user_id = $1 ORDER BY m.joined_at",
    )
    .bind(user)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

#[derive(Deserialize)]
pub struct Create {
    name: String,
}

pub async fn create(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<Create>,
) -> AppResult<Json<Workspace>> {
    let name = required(&req.name, 80, "워크스페이스 이름")?;
    let code: String = rand::thread_rng()
        .sample_iter(&Alphanumeric)
        .take(16)
        .map(char::from)
        .collect();
    let mut tx = st.db.begin().await?;
    let ws: Workspace = sqlx::query_as(
        "INSERT INTO workspaces (name, invite_code) VALUES ($1, $2)
         RETURNING id, name, invite_code",
    )
    .bind(name)
    .bind(code)
    .fetch_one(&mut *tx)
    .await?;
    sqlx::query(
        "INSERT INTO workspace_members (workspace_id, user_id, role) VALUES ($1, $2, 'owner')",
    )
    .bind(ws.id)
    .bind(user)
    .execute(&mut *tx)
    .await?;
    sqlx::query(
        "WITH c AS (
             INSERT INTO channels (workspace_id, kind, name, topic, is_default)
             VALUES ($1, 'public', '전체', '모두에게 알리는 공지와 업무 이야기', true),
                    ($1, 'public', '잡담', '가벼운 이야기를 나누는 곳', true)
             RETURNING id)
         INSERT INTO channel_members (channel_id, user_id) SELECT id, $2 FROM c",
    )
    .bind(ws.id)
    .bind(user)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(Json(ws))
}

#[derive(Deserialize)]
pub struct Join {
    invite_code: String,
}

pub async fn join(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<Join>,
) -> AppResult<Json<Workspace>> {
    let mut tx = st.db.begin().await?;
    let ws: Workspace =
        sqlx::query_as("SELECT id, name, invite_code FROM workspaces WHERE invite_code = $1")
            .bind(req.invite_code.trim())
            .fetch_optional(&mut *tx)
            .await?
            .ok_or_else(|| AppError::BadRequest("초대 코드가 올바르지 않습니다".into()))?;
    let added = sqlx::query(
        "INSERT INTO workspace_members (workspace_id, user_id) VALUES ($1, $2) ON CONFLICT DO NOTHING",
    )
    .bind(ws.id)
    .bind(user)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if added > 0 {
        sqlx::query(
            "INSERT INTO channel_members (channel_id, user_id)
             SELECT id, $2 FROM channels WHERE workspace_id = $1 AND is_default
             ON CONFLICT DO NOTHING",
        )
        .bind(ws.id)
        .bind(user)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    if added > 0 {
        st.emit_workspace(ws.id, json!({ "type": "members_changed" }))
            .await?;
    }
    Ok(Json(ws))
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Member {
    id: Uuid,
    display_name: String,
    email: String,
    avatar_color: i32,
    status_emoji: String,
    status_text: String,
    role: String,
    #[sqlx(default)]
    online: bool,
}

pub async fn members(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Vec<Member>>> {
    require_workspace(&st.db, id, user).await?;
    let mut rows: Vec<Member> = sqlx::query_as(
        "SELECT u.id, u.display_name, u.email, u.avatar_color, u.status_emoji, u.status_text, m.role
         FROM workspace_members m JOIN users u ON u.id = m.user_id
         WHERE m.workspace_id = $1 ORDER BY u.display_name, u.id",
    )
    .bind(id)
    .fetch_all(&st.db)
    .await?;
    for m in &mut rows {
        m.online = st.hub.is_online(m.id);
    }
    Ok(Json(rows))
}
