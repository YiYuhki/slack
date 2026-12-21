use axum::{
    extract::{Multipart, Path, State},
    http::header::{CONTENT_DISPOSITION, CONTENT_TYPE, X_CONTENT_TYPE_OPTIONS},
    response::{IntoResponse, Response},
    Json,
};
use uuid::Uuid;

use super::{channel_access, messages::FileInfo};
use crate::{
    auth::AuthUser,
    error::{bad, AppError, AppResult},
    AppState,
};

pub const MAX_BYTES: usize = 25 * 1024 * 1024;

pub async fn upload(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    mut form: Multipart,
) -> AppResult<Json<FileInfo>> {
    let field = form
        .next_field()
        .await
        .map_err(|e| AppError::BadRequest(e.body_text()))?
        .ok_or_else(|| bad("파일이 없습니다"))?;
    let filename: String = field
        .file_name()
        .unwrap_or("file")
        .chars()
        .filter(|c| !c.is_control())
        .take(200)
        .collect();
    let content_type = field
        .content_type()
        .unwrap_or("application/octet-stream")
        .to_owned();
    let bytes = field
        .bytes()
        .await
        .map_err(|e| AppError::BadRequest(e.body_text()))?;
    if bytes.len() > MAX_BYTES {
        return Err(bad("파일은 25MB까지 올릴 수 있습니다"));
    }
    let mut tx = st.db.begin().await?;
    let info: FileInfo = sqlx::query_as(
        "INSERT INTO files (uploader_id, filename, content_type, size) VALUES ($1, $2, $3, $4)
         RETURNING id, message_id, filename, content_type, size",
    )
    .bind(user)
    .bind(filename)
    .bind(content_type)
    .bind(bytes.len() as i64)
    .fetch_one(&mut *tx)
    .await?;
    // Stored under the generated id, so the client-supplied name never touches the filesystem.
    tokio::fs::write(st.cfg.upload_dir.join(info.id.to_string()), &bytes).await?;
    tx.commit().await?;
    Ok(Json(info))
}

pub async fn download(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Response> {
    let (uploader, channel, content_type): (Uuid, Option<Uuid>, String) = sqlx::query_as(
        "SELECT f.uploader_id, m.channel_id, f.content_type
         FROM files f LEFT JOIN messages m ON m.id = f.message_id WHERE f.id = $1",
    )
    .bind(id)
    .fetch_one(&st.db)
    .await?;
    match channel {
        Some(channel) => drop(channel_access(&st.db, channel, user).await?),
        None if uploader == user => {}
        None if is_shared_image(&st, id, user).await? => {}
        None => return Err(AppError::NotFound),
    }
    let bytes = tokio::fs::read(st.cfg.upload_dir.join(id.to_string())).await?;
    // Uploads are untrusted: never let a browser render them inline or sniff a type.
    Ok((
        [
            (CONTENT_TYPE, content_type),
            (CONTENT_DISPOSITION, "attachment".to_owned()),
            (X_CONTENT_TYPE_OPTIONS, "nosniff".to_owned()),
        ],
        bytes,
    )
        .into_response())
}

/// Avatars and custom emoji are visible to everyone who shares the workspace.
async fn is_shared_image(st: &AppState, file: Uuid, user: Uuid) -> AppResult<bool> {
    Ok(sqlx::query_scalar(
        "SELECT EXISTS (
             SELECT 1 FROM users u JOIN workspace_members a ON a.user_id = u.id
             JOIN workspace_members b USING (workspace_id)
             WHERE u.avatar_file = $1 AND b.user_id = $2)
         OR EXISTS (
             SELECT 1 FROM custom_emoji e JOIN workspace_members b USING (workspace_id)
             WHERE e.file_id = $1 AND b.user_id = $2)",
    )
    .bind(file)
    .bind(user)
    .fetch_one(&st.db)
    .await?)
}

/// An unattached image the user uploaded, small enough to show all over the interface.
pub async fn require_own_image(st: &AppState, file: Uuid, user: Uuid) -> AppResult<()> {
    let ok: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM files WHERE id = $1 AND uploader_id = $2
         AND message_id IS NULL AND size <= 2097152
         AND content_type IN ('image/png', 'image/jpeg', 'image/gif', 'image/webp'))",
    )
    .bind(file)
    .bind(user)
    .fetch_one(&st.db)
    .await?;
    ok.then_some(())
        .ok_or_else(|| bad("2MB 이하의 PNG, JPG, GIF, WebP 이미지를 선택해 주세요"))
}
