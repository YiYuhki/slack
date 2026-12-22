use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sqlx::PgConnection;
use uuid::Uuid;

use super::{
    calls, messages::limit_writes, require_admin, require_workspace, required, role_of,
    users::random_token,
};
use crate::{
    auth::{throttle, AuthUser},
    error::{bad, AppError, AppResult},
    AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct Workspace {
    id: Uuid,
    name: String,
    invite_code: String,
    ai_enabled: bool,
}

pub async fn list(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
) -> AppResult<Json<Vec<Workspace>>> {
    let rows = sqlx::query_as(
        "SELECT w.id, w.name, w.invite_code, w.ai_enabled FROM workspaces w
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
    limit_writes(&st, user).await?;
    let name = required(&req.name, 80, "워크스페이스 이름")?;
    let code = random_token(16);
    let mut tx = st.db.begin().await?;
    let ws: Workspace = sqlx::query_as(
        "INSERT INTO workspaces (name, invite_code) VALUES ($1, $2)
         RETURNING id, name, invite_code, ai_enabled",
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
    throttle(&st, &format!("join:{user}"), 20, 15).await?;
    let mut tx = st.db.begin().await?;
    let ws: Workspace = sqlx::query_as(
        // Waits for a change of the code in progress, which may close the workspace for good.
        "SELECT id, name, invite_code, ai_enabled FROM workspaces WHERE invite_code = $1 FOR SHARE",
    )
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
        sqlx::query("DELETE FROM former_members WHERE workspace_id = $1 AND user_id = $2")
            .bind(ws.id)
            .bind(user)
            .execute(&mut *tx)
            .await?;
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
        emit_member(&st, ws.id, user).await?;
    }
    Ok(Json(ws))
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Member {
    id: Uuid,
    display_name: String,
    email: String,
    avatar_color: i32,
    avatar_file: Option<Uuid>,
    status_emoji: String,
    status_text: String,
    role: String,
    online: bool,
}

/// Includes people who left, with the role `former` and no address, so that what they wrote
/// keeps its author. They come first: where names clash, clients let the current member win.
pub async fn members(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Vec<Member>>> {
    require_workspace(&st.db, id, user).await?;
    Ok(Json(load_members(&st, id, None).await?))
}

/// Tells the workspace about one member who came, left or has a new role. Carries the member:
/// thousands of people must not refetch the whole list for it.
pub async fn emit_member(st: &AppState, ws: Uuid, user: Uuid) -> AppResult<()> {
    for member in load_members(st, ws, Some(user)).await? {
        let event = json!({ "type": "member_changed", "workspace_id": ws, "member": member });
        st.emit_workspace(ws, event).await?;
    }
    Ok(())
}

pub async fn load_members(st: &AppState, id: Uuid, only: Option<Uuid>) -> AppResult<Vec<Member>> {
    Ok(sqlx::query_as(
        "SELECT * FROM (
         SELECT u.id, u.display_name, u.email, u.avatar_color, u.avatar_file, u.status_emoji,
                u.status_text, m.role,
                EXISTS (SELECT 1 FROM live_users l WHERE l.user_id = u.id) AS online
         FROM workspace_members m JOIN users u ON u.id = m.user_id
         WHERE m.workspace_id = $1
         UNION ALL
         SELECT u.id, u.display_name, '', u.avatar_color, NULL, '', '', 'former', false
         FROM former_members f JOIN users u ON u.id = f.user_id
         WHERE f.workspace_id = $1
         ) everyone WHERE $2::uuid IS NULL OR id = $2 ORDER BY role <> 'former', display_name, id",
    )
    .bind(id)
    .bind(only)
    .fetch_all(&st.db)
    .await?)
}

pub async fn rename(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Create>,
) -> AppResult<StatusCode> {
    limit_writes(&st, user).await?;
    require_admin(&st.db, id, user).await?;
    sqlx::query("UPDATE workspaces SET name = $2 WHERE id = $1")
        .bind(id)
        .bind(required(&req.name, 80, "워크스페이스 이름")?)
        .execute(&st.db)
        .await?;
    st.emit_workspace(id, json!({ "type": "workspaces_changed" }))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Replaces the invite code; the old one stops working at once.
pub async fn rotate_invite(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    limit_writes(&st, user).await?;
    require_admin(&st.db, id, user).await?;
    new_invite(&st, id).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn new_invite(st: &AppState, id: Uuid) -> AppResult<()> {
    sqlx::query("UPDATE workspaces SET invite_code = $2 WHERE id = $1")
        .bind(id)
        .bind(random_token(16))
        .execute(&st.db)
        .await?;
    st.emit_workspace(id, json!({ "type": "workspaces_changed" }))
        .await
}

#[derive(Deserialize)]
pub struct SetRole {
    role: String,
}

/// Only the owner changes roles. Naming a new owner makes the old one an admin.
pub async fn set_role(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path((id, target)): Path<(Uuid, Uuid)>,
    Json(req): Json<SetRole>,
) -> AppResult<StatusCode> {
    limit_writes(&st, user).await?;
    if role_of(&st.db, id, user).await? != "owner" {
        return Err(AppError::Forbidden);
    }
    if !["owner", "admin", "member"].contains(&req.role.as_str()) {
        return Err(bad("알 수 없는 역할입니다"));
    }
    if target == user {
        return Err(bad(
            "소유자는 다른 멤버에게 소유권을 넘겨야 역할을 바꿀 수 있습니다",
        ));
    }
    let mut tx = st.db.begin().await?;
    let owner_changed = req.role == "owner";
    if owner_changed {
        // Conditional, so two concurrent transfers cannot leave two owners.
        let demoted = sqlx::query(
            "UPDATE workspace_members SET role = 'admin'
             WHERE workspace_id = $1 AND user_id = $2 AND role = 'owner'",
        )
        .bind(id)
        .bind(user)
        .execute(&mut *tx)
        .await?;
        if demoted.rows_affected() == 0 {
            return Err(AppError::Forbidden);
        }
    }
    let n = sqlx::query(
        "UPDATE workspace_members SET role = $3 WHERE workspace_id = $1 AND user_id = $2",
    )
    .bind(id)
    .bind(target)
    .bind(req.role)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if n == 0 {
        return Err(AppError::NotFound);
    }
    tx.commit().await?;
    emit_member(&st, id, target).await?;
    if owner_changed {
        emit_member(&st, id, user).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// Removes someone, or leaves when `target` is the caller. DM memberships stay (their history
/// is waiting if the person returns) but give no access without workspace membership.
pub async fn remove_member(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path((id, target)): Path<(Uuid, Uuid)>,
) -> AppResult<StatusCode> {
    let mine = role_of(&st.db, id, user).await?;
    let theirs = role_of(&st.db, id, target)
        .await
        .map_err(|_| AppError::NotFound)?;
    if theirs == "owner" {
        return Err(bad(
            "소유자는 내보낼 수 없습니다. 먼저 소유권을 넘겨 주세요",
        ));
    }
    let allowed = target == user || mine == "owner" || (mine == "admin" && theirs == "member");
    if !allowed {
        return Err(AppError::Forbidden);
    }
    let mut tx = st.db.begin().await?;
    let removed = sqlx::query(
        "DELETE FROM workspace_members WHERE workspace_id = $1 AND user_id = $2 AND role = $3",
    )
    .bind(id)
    .bind(target)
    .bind(theirs)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if removed == 0 {
        // Made owner a moment ago, for instance.
        return Err(AppError::Conflict(
            "그 사이 역할이 바뀌었습니다. 다시 시도해 주세요".into(),
        ));
    }
    let channels = clear_membership(&mut tx, id, target).await?;
    tx.commit().await?;
    calls::kick(&st, target, channels);
    if target != user {
        new_invite(&st, id).await?; // they know the current code
    }
    st.publish(&[target], json!({ "type": "workspaces_changed" }))
        .await?;
    emit_member(&st, id, target).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Takes someone who is no longer a member out of the channels but keeps their name on what they
/// wrote. Returns the channels they were in.
pub async fn clear_membership(
    conn: &mut PgConnection,
    ws: Uuid,
    user: Uuid,
) -> AppResult<Vec<Uuid>> {
    sqlx::query(
        "INSERT INTO former_members (workspace_id, user_id) VALUES ($1, $2) ON CONFLICT DO NOTHING",
    )
    .bind(ws)
    .bind(user)
    .execute(&mut *conn)
    .await?;
    let channels: Vec<Uuid> = sqlx::query_scalar(
        "SELECT cm.channel_id FROM channel_members cm JOIN channels c ON c.id = cm.channel_id
         WHERE c.workspace_id = $1 AND cm.user_id = $2",
    )
    .bind(ws)
    .bind(user)
    .fetch_all(&mut *conn)
    .await?;
    sqlx::query(
        "DELETE FROM channel_members cm USING channels c
         WHERE c.id = cm.channel_id AND c.workspace_id = $1 AND c.kind <> 'dm' AND cm.user_id = $2",
    )
    .bind(ws)
    .bind(user)
    .execute(&mut *conn)
    .await?;
    Ok(channels)
}
