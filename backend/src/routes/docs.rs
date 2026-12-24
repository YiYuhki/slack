//! Documents attached to a channel. Several people can edit one at a time: each save says what
//! it started from, and changes made elsewhere meanwhile are merged line by line.
use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use uuid::Uuid;

use super::{channel_access, heavy, require_admin, require_member, required};
use crate::{
    auth::{throttle, AuthUser},
    clock::Moment,
    error::{bad, AppError, AppResult},
    AppState,
};

const MAX_CHARS: usize = 100_000;
/// Keeps merging fast; its cost grows with lines times differences.
const MAX_LINES: usize = 3_000;
const KEPT_REVISIONS: i64 = 50;

#[derive(Serialize, sqlx::FromRow)]
pub struct Doc {
    id: Uuid,
    channel_id: Uuid,
    title: String,
    body: String,
    created_by: Uuid,
    updated_by: Uuid,
    updated_at: Moment,
}

async fn load(st: &AppState, id: Uuid) -> AppResult<Doc> {
    Ok(sqlx::query_as("SELECT * FROM docs WHERE id = $1")
        .bind(id)
        .fetch_one(&st.db)
        .await?)
}

async fn announce(st: &AppState, doc: Uuid, channel: Uuid, by: Uuid) -> AppResult<()> {
    let event = json!({
        "type": "doc_changed", "doc_id": doc, "channel_id": channel, "user_id": by,
    });
    st.emit_channel(channel, event).await
}

/// Without their contents.
pub async fn list(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<Json<Vec<Doc>>> {
    channel_access(&st.db, channel, user).await?;
    let rows = sqlx::query_as(
        "SELECT id, channel_id, title, '' AS body, created_by, updated_by, updated_at
         FROM docs WHERE channel_id = $1 ORDER BY updated_at DESC LIMIT 500",
    )
    .bind(channel)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

#[derive(Deserialize)]
pub struct Title {
    title: String,
}

pub async fn create(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
    Json(req): Json<Title>,
) -> AppResult<Json<Doc>> {
    require_member(&st.db, channel, user).await?;
    throttle(&st, &format!("doc:{user}"), 60, 60).await?;
    let title = required(&req.title, 200, "제목")?;
    let doc: Doc = sqlx::query_as(
        "INSERT INTO docs (channel_id, title, created_by, updated_by)
         SELECT $1, $2, $3, $3 WHERE (SELECT count(*) FROM docs WHERE channel_id = $1) < 500
         RETURNING *",
    )
    .bind(channel)
    .bind(title)
    .bind(user)
    .fetch_optional(&st.db)
    .await?
    .ok_or_else(|| bad("한 채널에는 문서를 500개까지 만들 수 있습니다"))?;
    announce(&st, doc.id, channel, user).await?;
    Ok(Json(doc))
}

pub async fn get(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Doc>> {
    let doc = load(&st, id).await?;
    channel_access(&st.db, doc.channel_id, user).await?;
    Ok(Json(doc))
}

#[derive(Deserialize)]
pub struct Save {
    /// Null leaves the title alone.
    title: Option<String>,
    /// The text the changes were made to.
    base: String,
    body: String,
}

/// Returns the document as stored, which includes what others changed meanwhile. Fails with a
/// conflict when they changed the same lines.
pub async fn save(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
    Json(req): Json<Save>,
) -> AppResult<Json<Doc>> {
    let channel = load(&st, id).await?.channel_id;
    require_member(&st.db, channel, user).await?;
    throttle(&st, &format!("doc-save:{user}"), 120, 1).await?;
    let title = req.title.map(|t| required(&t, 200, "제목")).transpose()?;
    for text in [&req.base, &req.body] {
        check_size(text)?;
    }
    // Merging takes a while, and others who save the same document wait for it.
    let _turn = heavy().await;
    let mut tx = st.db.begin().await?;
    let old: Doc = sqlx::query_as("SELECT * FROM docs WHERE id = $1 FOR UPDATE")
        .bind(id)
        .fetch_one(&mut *tx)
        .await?;
    let body = if old.body == req.base {
        req.body
    } else {
        let theirs = old.body.clone();
        tokio::task::spawn_blocking(move || merge(&req.base, &theirs, &req.body))
            .await
            .map_err(|e| AppError::Internal(e.into()))?
            .ok_or_else(|| AppError::Conflict("다른 사람이 같은 부분을 먼저 고쳤습니다".into()))?
    };
    check_size(&body)?;
    let title = title.unwrap_or_else(|| old.title.clone());
    if body == old.body && title == old.title {
        return Ok(Json(old));
    }
    let doc: Doc = sqlx::query_as(
        "UPDATE docs SET title = $2, body = $3, updated_by = $4, updated_at = now()
         WHERE id = $1 RETURNING *",
    )
    .bind(id)
    .bind(title)
    .bind(&body)
    .bind(user)
    .fetch_one(&mut *tx)
    .await?;
    if body != old.body {
        // Saves are automatic and frequent: one sitting makes one revision.
        let same_sitting = sqlx::query(
            "UPDATE doc_revisions SET body = $3, updated_at = now()
             WHERE id = (SELECT id FROM doc_revisions WHERE doc_id = $1
                         ORDER BY created_at DESC LIMIT 1)
               AND user_id = $2 AND created_at > now() - interval '10 minutes'",
        )
        .bind(id)
        .bind(user)
        .bind(&body)
        .execute(&mut *tx)
        .await?;
        if same_sitting.rows_affected() == 0 {
            sqlx::query("INSERT INTO doc_revisions (doc_id, user_id, body) VALUES ($1, $2, $3)")
                .bind(id)
                .bind(user)
                .bind(&body)
                .execute(&mut *tx)
                .await?;
            sqlx::query(
                "DELETE FROM doc_revisions WHERE id IN (SELECT id FROM doc_revisions
                 WHERE doc_id = $1 ORDER BY created_at DESC OFFSET $2)",
            )
            .bind(id)
            .bind(KEPT_REVISIONS)
            .execute(&mut *tx)
            .await?;
        }
    }
    tx.commit().await?;
    announce(&st, id, channel, user).await?;
    Ok(Json(doc))
}

fn check_size(text: &str) -> AppResult<()> {
    if text.chars().count() > MAX_CHARS || text.lines().count() > MAX_LINES {
        return Err(bad("문서는 10만 자, 3,000줄까지 쓸 수 있습니다"));
    }
    Ok(())
}

fn merge(base: &str, theirs: &str, mine: &str) -> Option<String> {
    // The last line must end like the others, or adding one after it would count as changing it.
    let line_ended = |s: &str| format!("{s}\n");
    let merged = diffy::merge(&line_ended(base), &line_ended(theirs), &line_ended(mine)).ok()?;
    Some(merged.strip_suffix('\n').unwrap_or(&merged).to_owned())
}

/// Whoever created it, and administrators.
pub async fn delete(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<StatusCode> {
    let doc = load(&st, id).await?;
    let access = require_member(&st.db, doc.channel_id, user).await?;
    if doc.created_by != user {
        require_admin(&st.db, access.workspace_id, user).await?;
    }
    sqlx::query("DELETE FROM docs WHERE id = $1")
        .bind(id)
        .execute(&st.db)
        .await?;
    announce(&st, id, doc.channel_id, user).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Revision {
    id: Uuid,
    user_id: Uuid,
    /// How the text begins.
    preview: String,
    updated_at: Moment,
}

/// Newest first; the first one is the current text.
pub async fn revisions(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(id): Path<Uuid>,
) -> AppResult<Json<Vec<Revision>>> {
    let doc = load(&st, id).await?;
    channel_access(&st.db, doc.channel_id, user).await?;
    let rows = sqlx::query_as(
        "SELECT id, user_id, left(body, 200) AS preview, updated_at FROM doc_revisions
         WHERE doc_id = $1 ORDER BY created_at DESC",
    )
    .bind(id)
    .fetch_all(&st.db)
    .await?;
    Ok(Json(rows))
}

pub async fn revision(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path((id, revision)): Path<(Uuid, Uuid)>,
) -> AppResult<Json<Value>> {
    let doc = load(&st, id).await?;
    channel_access(&st.db, doc.channel_id, user).await?;
    let body: String =
        sqlx::query_scalar("SELECT body FROM doc_revisions WHERE id = $1 AND doc_id = $2")
            .bind(revision)
            .bind(id)
            .fetch_one(&st.db)
            .await?;
    Ok(Json(json!({ "body": body })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merges_separate_changes() {
        let merged = merge("a\nb\nc\nd", "A\nb\nc\nd", "a\nb\nc\nd\ne");
        assert_eq!(merged.as_deref(), Some("A\nb\nc\nd\ne"));
        assert_eq!(merge("a", "b", "c"), None);
        assert_eq!(merge("", "x", "x").as_deref(), Some("x"));
    }

    #[test]
    fn merging_the_largest_documents_is_quick() {
        let doc = |f: fn(usize) -> usize| {
            let lines: Vec<String> = (0..MAX_LINES).map(|i| f(i).to_string()).collect();
            lines.join("\n")
        };
        let start = std::time::Instant::now();
        merge(&doc(|i| i), &doc(|i| i * 7 % 2999), &doc(|i| i * 11 % 2999));
        assert!(start.elapsed().as_secs() < 5, "{:?}", start.elapsed());
    }
}
