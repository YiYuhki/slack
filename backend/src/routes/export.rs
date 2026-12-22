//! A ZIP of a workspace for its owner: public channels and those the owner is in, with their
//! files and documents, but no direct messages.
use std::collections::HashSet;

use async_zip::{tokio::write::ZipFileWriter, Compression, ZipDateTimeBuilder, ZipEntryBuilder};
use axum::{
    body::Body,
    extract::{Path, State},
    http::header::{CONTENT_DISPOSITION, CONTENT_TYPE, X_CONTENT_TYPE_OPTIONS},
    response::{IntoResponse, Response},
    Json,
};
use futures_util::{stream, AsyncWriteExt, StreamExt};
use serde_json::{json, Value};
use tokio::io::DuplexStream;
use tokio_util::io::ReaderStream;
use uuid::Uuid;

use super::{messages, role_of, users::random_token, workspaces};
use crate::{
    auth::{self, throttle, AuthUser},
    clock::Moment,
    error::{AppError, AppResult},
    AppState,
};

async fn require_owner(st: &AppState, ws: Uuid, user: Uuid) -> AppResult<()> {
    match role_of(&st.db, ws, user).await?.as_str() {
        "owner" => Ok(()),
        _ => Err(AppError::Forbidden),
    }
}

/// Returns a path that works once, within five minutes, without signing in.
pub async fn start(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(ws): Path<Uuid>,
) -> AppResult<Json<Value>> {
    require_owner(&st, ws, user).await?;
    throttle(&st, &format!("export:{user}"), 10, 60).await?;
    let token = random_token(40);
    sqlx::query(
        "INSERT INTO export_tickets (token_hash, workspace_id, user_id) VALUES ($1, $2, $3)",
    )
    .bind(auth::sha256(&token))
    .bind(ws)
    .bind(user)
    .execute(&st.db)
    .await?;
    Ok(Json(json!({ "path": format!("/api/exports/{token}") })))
}

pub async fn download(
    State(st): State<AppState>,
    Path(token): Path<String>,
) -> AppResult<Response> {
    let (ws, user): (Uuid, Uuid) = sqlx::query_as(
        "DELETE FROM export_tickets
         WHERE token_hash = $1 AND created_at > now() - interval '5 minutes'
         RETURNING workspace_id, user_id",
    )
    .bind(auth::sha256(&token))
    .fetch_one(&st.db)
    .await?;
    require_owner(&st, ws, user).await?;
    let (writer, reader) = tokio::io::duplex(256 * 1024);
    let task = tokio::spawn(async move {
        let done = write(&st, ws, user, writer).await;
        if let Err(e) = &done {
            tracing::warn!("export: {e:#}");
        }
        done
    });
    // Ends the download with an error, not as if complete, when writing failed half-way.
    let outcome = stream::once(async move {
        match task.await {
            Ok(Ok(())) => None,
            _ => Some(Err(std::io::Error::other("export failed"))),
        }
    })
    .filter_map(|e| async move { e });
    Ok((
        [
            (CONTENT_TYPE, "application/zip"),
            (
                CONTENT_DISPOSITION,
                "attachment; filename=\"maru-export.zip\"",
            ),
            (X_CONTENT_TYPE_OPTIONS, "nosniff"),
        ],
        Body::from_stream(ReaderStream::new(reader).chain(outcome)),
    )
        .into_response())
}

fn entry(name: String) -> ZipEntryBuilder {
    compressed(name, Compression::Deflate)
}

fn compressed(name: String, how: Compression) -> ZipEntryBuilder {
    let now = Moment::now().0;
    let date = ZipDateTimeBuilder::new()
        .year(now.year())
        .month(u8::from(now.month()).into())
        .day(now.day().into())
        .hour(now.hour().into())
        .minute(now.minute().into())
        .second(now.second().into());
    ZipEntryBuilder::new(name.into(), how).last_modification_date(date.build())
}

async fn write(st: &AppState, ws: Uuid, user: Uuid, out: DuplexStream) -> anyhow::Result<()> {
    let mut zip = ZipFileWriter::with_tokio(out);
    let name: String = sqlx::query_scalar("SELECT name FROM workspaces WHERE id = $1")
        .bind(ws)
        .fetch_one(&st.db)
        .await?;
    let about = json!({
        "name": name,
        "exported_at": Moment::now(),
        "members": workspaces::load_members(st, ws, None).await?,
    });
    zip.write_entry_whole(
        entry("workspace.json".into()),
        &serde_json::to_vec_pretty(&about)?,
    )
    .await?;

    let channels: Vec<(Uuid, String, String, String)> = sqlx::query_as(
        "SELECT id, name, kind, topic FROM channels c
         WHERE workspace_id = $1 AND kind <> 'dm' AND (kind = 'public' OR EXISTS
             (SELECT 1 FROM channel_members m WHERE m.channel_id = c.id AND m.user_id = $2))
         ORDER BY name",
    )
    .bind(ws)
    .bind(user)
    .fetch_all(&st.db)
    .await?;
    let mut used = HashSet::new();
    for (id, name, kind, topic) in channels {
        let folder = unique(&mut used, &format!("channels/{}", file_name(&name)), "", id);
        let mut stream = zip
            .write_entry_stream(entry(format!("{folder}/messages.json")))
            .await?;
        let head = json!({ "id": id, "name": name, "kind": kind, "topic": topic }).to_string();
        let head = head.strip_suffix('}').unwrap_or(&head);
        stream.write_all(head.as_bytes()).await?;
        stream.write_all(b",\"messages\":[").await?;
        let (mut last, mut files, mut first) = (None, vec![], true);
        loop {
            let page = messages::page_for_export(st, id, last).await?;
            let Some(end) = page.last() else { break };
            last = Some(end.id);
            for m in &page {
                stream.write_all(if first { b"\n" } else { b",\n" }).await?;
                first = false;
                stream.write_all(&serde_json::to_vec(m)?).await?;
                files.extend(m.files.iter().map(|f| (f.id, f.filename.clone())));
            }
        }
        stream.write_all(b"\n]}\n").await?;
        stream.close().await?;

        for (file, filename) in files {
            let path = st.cfg.upload_dir.join(file.to_string());
            let Ok(bytes) = tokio::fs::read(path).await else {
                continue; // deleted since
            };
            let name = format!("{folder}/files/{file}-{}", file_name(&filename));
            // Pictures, sound and documents hardly shrink; trying would only keep a core busy.
            zip.write_entry_whole(compressed(name, Compression::Stored), &bytes)
                .await?;
        }
        let docs: Vec<(Uuid, String)> =
            sqlx::query_as("SELECT id, title FROM docs WHERE channel_id = $1 ORDER BY id")
                .bind(id)
                .fetch_all(&st.db)
                .await?;
        for (doc, title) in docs {
            let body: Option<String> = sqlx::query_scalar("SELECT body FROM docs WHERE id = $1")
                .bind(doc)
                .fetch_optional(&st.db)
                .await?;
            let base = format!("{folder}/docs/{}", file_name(&title));
            let name = unique(&mut used, &base, ".txt", doc);
            zip.write_entry_whole(entry(name), body.unwrap_or_default().as_bytes())
                .await?;
        }
    }
    zip.close().await?;
    Ok(())
}

/// Names come from users: they must neither leave their folder nor be invalid on Windows.
fn file_name(name: &str) -> String {
    let safe: String = name
        .chars()
        .map(|c| {
            if c.is_control() || "<>:\"/\\|?*".contains(c) {
                '_'
            } else {
                c
            }
        })
        .collect();
    let safe = safe.trim_matches([' ', '.']);
    if safe.is_empty() {
        return "_".to_owned();
    }
    // File systems allow 255 bytes, and an id may be added.
    let (stem, extension) = match safe.rfind('.') {
        Some(at) if safe.len() - at <= 12 => safe.split_at(at),
        _ => (safe, ""),
    };
    let end = stem.floor_char_boundary(150);
    format!("{}{extension}", stem[..end].trim_end())
}

/// Compared without case, as Windows and macOS do.
fn unique(used: &mut HashSet<String>, base: &str, extension: &str, id: Uuid) -> String {
    let mut name = format!("{base}{extension}");
    if !used.insert(name.to_lowercase()) {
        name = format!("{base}-{id}{extension}");
        used.insert(name.to_lowercase());
    }
    name
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_stay_in_their_folder() {
        assert_eq!(file_name("../../etc/passwd"), "_.._etc_passwd");
        assert_eq!(file_name(".."), "_");
        assert_eq!(file_name("보고서 1.pdf"), "보고서 1.pdf");
        let long = file_name(&format!("{}.pdf", "가".repeat(200)));
        assert_eq!(long, format!("{}.pdf", "가".repeat(50)));
        let (mut used, id) = (HashSet::new(), Uuid::nil());
        assert_eq!(unique(&mut used, "a", ".txt", id), "a.txt");
        assert_eq!(unique(&mut used, "A", ".txt", id), format!("A-{id}.txt"));
    }
}
