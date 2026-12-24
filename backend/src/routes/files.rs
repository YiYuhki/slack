use axum::{
    body::Body,
    extract::{Multipart, Path, State},
    http::header::{CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_TYPE, X_CONTENT_TYPE_OPTIONS},
    response::{IntoResponse, Response},
    Json,
};
use std::{io::Read, path::PathBuf, time::Duration};
use tokio::io::AsyncWriteExt;
use tokio_util::io::ReaderStream;
use uuid::Uuid;

use super::{channel_access, messages::FileInfo};
use crate::{
    auth::{throttle, AuthUser},
    error::{bad, AppError, AppResult},
    AppState,
};

pub const MAX_BYTES: usize = 25 * 1024 * 1024;
const MAX_PIXELS: usize = 50_000_000;

pub async fn upload(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    mut form: Multipart,
) -> AppResult<Json<FileInfo>> {
    throttle(&st, &format!("upload:{user}"), 200, 60).await?;
    let mut field = form
        .next_field()
        .await
        .map_err(|e| AppError::BadRequest(e.body_text()))?
        .ok_or_else(|| bad("파일이 없습니다"))?;
    let filename: String = field
        .file_name()
        .unwrap_or("file")
        .chars()
        .filter(|c| !c.is_control() && !turns_text(*c))
        .take(200)
        .collect();
    let claimed = field.content_type().unwrap_or("").to_owned();
    // Straight to disk: a few large uploads at once would otherwise use up all memory.
    let incoming = Incoming(incoming_dir(&st).join(Uuid::new_v4().to_string()));
    let mut file = tokio::fs::File::create(&incoming.0).await?;
    let mut size = 0;
    while let Some(chunk) = field
        .chunk()
        .await
        .map_err(|e| AppError::BadRequest(e.body_text()))?
    {
        size += chunk.len();
        if size > MAX_BYTES {
            return Err(bad("파일은 25MB까지 올릴 수 있습니다"));
        }
        file.write_all(&chunk).await?;
    }
    file.flush().await?;
    drop(file);
    // Clients preview what is called an image, so it must be one they can handle.
    let trusted =
        !claimed.is_empty() && (!claimed.starts_with("image/") || incoming.is_viewable().await);
    let content_type = if trusted {
        claimed
    } else {
        "application/octet-stream".into()
    };
    let mut tx = st.db.begin().await?;
    let info: FileInfo = sqlx::query_as(
        "INSERT INTO files (uploader_id, filename, content_type, size) VALUES ($1, $2, $3, $4)
         RETURNING id, message_id, filename, content_type, size",
    )
    .bind(user)
    .bind(filename)
    .bind(content_type)
    .bind(size as i64)
    .fetch_one(&mut *tx)
    .await?;
    // Stored under the generated id, so the client-supplied name never touches the filesystem.
    tokio::fs::rename(&incoming.0, st.cfg.upload_dir.join(info.id.to_string())).await?;
    tx.commit().await?;
    Ok(Json(info))
}

pub fn incoming_dir(st: &AppState) -> PathBuf {
    st.cfg.upload_dir.join("incoming")
}

/// A file being received. Goes away with the request, unless it has been moved to its place.
struct Incoming(PathBuf);

impl Incoming {
    /// A small file can claim enormous dimensions, which would exhaust a viewer's memory.
    async fn is_viewable(&self) -> bool {
        use imagesize::ImageType::{Gif, Jpeg, Png, Webp};
        let path = self.0.clone();
        let look = move || {
            let mut head = Vec::new();
            let file = std::fs::File::open(&path).ok()?;
            file.take(64).read_to_end(&mut head).ok()?;
            let known = matches!(imagesize::image_type(&head), Ok(Png | Jpeg | Gif | Webp));
            let size = imagesize::size(&path).ok()?;
            Some(known && size.width.saturating_mul(size.height) <= MAX_PIXELS)
        };
        matches!(tokio::task::spawn_blocking(look).await, Ok(Some(true)))
    }
}

impl Drop for Incoming {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// Characters that change the direction of text make "a\u{202e}gpj.exe" look like a picture.
fn turns_text(c: char) -> bool {
    matches!(c, '\u{61c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

/// Deletes uploads that were never sent, and pictures that have been replaced.
pub async fn remove_unused(st: &AppState) -> AppResult<()> {
    let gone: Vec<Uuid> = sqlx::query_scalar(
        "DELETE FROM files WHERE message_id IS NULL AND id IN (
             SELECT id FROM files f
             WHERE message_id IS NULL AND created_at < now() - interval '1 day'
               AND NOT EXISTS (SELECT 1 FROM users WHERE avatar_file = f.id)
               AND NOT EXISTS (SELECT 1 FROM custom_emoji WHERE file_id = f.id)
             LIMIT 100)
         RETURNING id",
    )
    .fetch_all(&st.db)
    .await?;
    for id in gone {
        remove_from_disk(st, id).await;
    }
    // What was being received when a server stopped.
    let mut dir = tokio::fs::read_dir(incoming_dir(st)).await?;
    while let Some(file) = dir.next_entry().await? {
        let age = file.metadata().await.and_then(|m| m.modified());
        let age = age.ok().and_then(|at| at.elapsed().ok());
        if age.is_some_and(|age| age > Duration::from_secs(24 * 3600)) {
            let _ = tokio::fs::remove_file(file.path()).await; // or another server did
        }
    }
    Ok(())
}

pub async fn remove_from_disk(st: &AppState, id: Uuid) {
    if let Err(e) = tokio::fs::remove_file(st.cfg.upload_dir.join(id.to_string())).await {
        tracing::warn!("removing file {id}: {e}");
    }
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
    let file = tokio::fs::File::open(st.cfg.upload_dir.join(id.to_string())).await?;
    let size = file.metadata().await?.len();
    // Uploads are untrusted: never let a browser render them inline or sniff a type.
    Ok((
        [
            (CONTENT_TYPE, content_type),
            (CONTENT_LENGTH, size.to_string()),
            (CONTENT_DISPOSITION, "attachment".to_owned()),
            (X_CONTENT_TYPE_OPTIONS, "nosniff".to_owned()),
        ],
        Body::from_stream(ReaderStream::with_capacity(file, 64 * 1024)),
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
