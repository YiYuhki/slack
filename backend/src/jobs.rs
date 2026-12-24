//! Background work. Rows are claimed with SKIP LOCKED, so every instance can run this.
use std::time::Duration;

use serde_json::json;
use uuid::Uuid;

use crate::{
    error::AppResult,
    push,
    routes::{calls, files, later::Reminder, messages},
    AppState,
};

pub async fn run(st: AppState) {
    let mut tick = tokio::time::interval(Duration::from_secs(2));
    let mut n = 0u32;
    loop {
        tick.tick().await;
        if let Err(e) = once(&st, n).await {
            tracing::error!("background job: {e}");
        }
        n = n.wrapping_add(1);
    }
}

/// Deletes workspaces that nobody is in any more, bit by bit so as not to hold others up.
pub async fn clean_up(st: AppState) {
    let mut tick = tokio::time::interval(Duration::from_secs(10));
    loop {
        tick.tick().await;
        while match delete_abandoned(&st).await {
            Ok(more) => more,
            Err(e) => {
                tracing::error!("deleting a workspace: {e}");
                false
            }
        } {}
    }
}

async fn delete_abandoned(st: &AppState) -> AppResult<bool> {
    let mut tx = st.db.begin().await?;
    let ws: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM workspaces w
         WHERE NOT EXISTS (SELECT 1 FROM workspace_members WHERE workspace_id = w.id)
         LIMIT 1 FOR UPDATE SKIP LOCKED",
    )
    .fetch_optional(&mut *tx)
    .await?;
    let Some(ws) = ws else {
        return Ok(false);
    };
    let mut files: Vec<Uuid> = vec![];
    let messages: Vec<Uuid> = sqlx::query_scalar(
        "SELECT m.id FROM channels c CROSS JOIN LATERAL
             (SELECT id FROM messages WHERE channel_id = c.id LIMIT 1000) m
         WHERE c.workspace_id = $1 LIMIT 1000",
    )
    .bind(ws)
    .fetch_all(&mut *tx)
    .await?;
    if messages.is_empty() {
        files = sqlx::query_scalar(
            "DELETE FROM files WHERE id IN
                 (SELECT file_id FROM custom_emoji WHERE workspace_id = $1) RETURNING id",
        )
        .bind(ws)
        .fetch_all(&mut *tx)
        .await?;
        sqlx::query("DELETE FROM workspaces WHERE id = $1")
            .bind(ws)
            .execute(&mut *tx)
            .await?;
    } else {
        // Replies go along with the first message of their thread.
        files.extend(
            sqlx::query_scalar::<_, Uuid>(
                "DELETE FROM files WHERE message_id = ANY($1) OR message_id IN
                     (SELECT id FROM messages WHERE parent_id = ANY($1)) RETURNING id",
            )
            .bind(&messages)
            .fetch_all(&mut *tx)
            .await?,
        );
        sqlx::query("DELETE FROM messages WHERE id = ANY($1)")
            .bind(&messages)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    for file in files {
        files::remove_from_disk(st, file).await;
    }
    Ok(true)
}

async fn once(st: &AppState, n: u32) -> AppResult<()> {
    // First: whatever goes wrong below, the other instances must not take this one for dead.
    if n.is_multiple_of(7) {
        st.heartbeat().await?;
        calls::expire(st).await?;
    }
    while send_scheduled(st).await? {}
    while deliver_reminder(st).await? {}
    if n.is_multiple_of(10) {
        for sql in [
            "DELETE FROM live_events WHERE created_at < now() - interval '1 minute'",
            "DELETE FROM throttle WHERE at < now() - interval '1 hour'",
            "DELETE FROM auth_codes WHERE expires_at < now()",
            "DELETE FROM google_flows WHERE created_at < now() - interval '10 minutes'",
            "DELETE FROM revoked_tokens WHERE expires_at < now()",
            "DELETE FROM export_tickets WHERE created_at < now() - interval '5 minutes'",
            "DELETE FROM ai_usage WHERE day < current_date - 1",
        ] {
            sqlx::query(sql).execute(&st.db).await?;
        }
        files::remove_unused(st).await?;
    }
    Ok(())
}

async fn send_scheduled(st: &AppState) -> AppResult<bool> {
    let mut tx = st.db.begin().await?;
    let due: Option<(Uuid, Uuid, Uuid, Option<Uuid>, String)> = sqlx::query_as(
        "SELECT id, user_id, channel_id, parent_id, body FROM scheduled_messages
         WHERE send_at <= now() ORDER BY send_at LIMIT 1 FOR UPDATE SKIP LOCKED",
    )
    .fetch_optional(&mut *tx)
    .await?;
    let Some((id, user, channel, parent, body)) = due else {
        return Ok(false);
    };
    let new = messages::New {
        parent_id: parent,
        ..messages::New::text(channel, user, body.clone())
    };
    // For example the author has left the channel since. Telling them beats retrying forever.
    if let Err(e) = messages::create(st, new).await {
        tracing::warn!("scheduled message {id} not sent: {e}");
        let ws: Uuid = sqlx::query_scalar("SELECT workspace_id FROM channels WHERE id = $1")
            .bind(channel)
            .fetch_one(&mut *tx)
            .await?;
        let names = messages::mentioned_names(st, ws, std::iter::once(body.as_str())).await?;
        let text = messages::brief(&body, &names);
        sqlx::query(
            "INSERT INTO reminders (user_id, workspace_id, body, remind_at)
             VALUES ($1, $2, $3, now())",
        )
        .bind(user)
        .bind(ws)
        .bind(format!("예약한 메시지를 보내지 못했습니다: {text}"))
        .execute(&mut *tx)
        .await?;
    }
    sqlx::query("DELETE FROM scheduled_messages WHERE id = $1")
        .bind(id)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    st.publish(&[user], json!({ "type": "scheduled_changed" }))
        .await?;
    Ok(true)
}

async fn deliver_reminder(st: &AppState) -> AppResult<bool> {
    let due: Option<(Uuid, Uuid)> = sqlx::query_as(
        "UPDATE reminders SET delivered = true WHERE id = (
             SELECT id FROM reminders WHERE NOT delivered AND remind_at <= now()
             ORDER BY remind_at LIMIT 1 FOR UPDATE SKIP LOCKED)
         RETURNING id, user_id",
    )
    .fetch_optional(&st.db)
    .await?;
    let Some((id, user)) = due else {
        return Ok(false);
    };
    let r = Reminder::load(st, id).await?;
    let note = push::Note {
        workspace_id: r.workspace_id,
        channel_id: r.channel_id,
        title: "리마인더".into(),
        body: r.body.clone(),
    };
    st.publish(&[user], json!({ "type": "reminder", "reminder": r }))
        .await?;
    push::notify(st, vec![user], note);
    Ok(true)
}
