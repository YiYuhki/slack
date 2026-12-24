//! Voice, video and screen sharing. Media flows through LiveKit; this only hands out access
//! tokens and tracks who is in which call.
use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::{json, Value};
use uuid::Uuid;

use super::{messages::limit_writes, require_member};
use crate::{
    auth::AuthUser,
    clock::Moment,
    error::{AppError, AppResult},
    push, AppState,
};

async fn changed(st: &AppState, channel: Uuid, started_by: Option<Uuid>) -> AppResult<()> {
    let users: Vec<Uuid> =
        sqlx::query_scalar("SELECT user_id FROM call_participants WHERE channel_id = $1")
            .bind(channel)
            .fetch_all(&st.db)
            .await?;
    let event = json!({
        "type": "call_changed", "channel_id": channel, "user_ids": users, "started_by": started_by,
    });
    st.emit_channel(channel, event).await
}

pub async fn join(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<Json<Value>> {
    limit_writes(&st, user).await?;
    let lk = st.cfg.livekit.as_ref().ok_or(AppError::NotFound)?;
    let access = require_member(&st.db, channel, user).await?;
    let (name, others): (String, i64) = sqlx::query_as(
        "SELECT display_name, (SELECT count(*) FROM call_participants WHERE channel_id = $2)
         FROM users WHERE id = $1",
    )
    .bind(user)
    .bind(channel)
    .fetch_one(&st.db)
    .await?;
    let now = Moment::now().unix();
    // Short-lived: it is only needed to connect, not to stay connected.
    let claims = json!({
        "iss": lk.key,
        "sub": user,
        "name": name,
        "nbf": now - 10,
        "exp": now + 300,
        "video": { "room": channel, "roomJoin": true, "canPublish": true, "canSubscribe": true },
    });
    let key = EncodingKey::from_secret(lk.secret.as_bytes());
    let token =
        encode(&Header::default(), &claims, &key).map_err(|e| AppError::Internal(e.into()))?;
    touch(&st, channel, user).await?;
    changed(&st, channel, (others == 0).then_some(user)).await?;
    if others == 0 && access.kind == "dm" {
        let mut callees = st.channel_audience(channel).await?;
        callees.retain(|u| *u != user);
        let note = push::Note {
            workspace_id: access.workspace_id,
            channel_id: Some(channel),
            title: name,
            body: "통화를 시작했습니다".into(),
        };
        push::notify(&st, callees, note);
    }
    Ok(Json(json!({ "url": lk.url, "token": token })))
}

/// Returns whether they were not listed before.
async fn touch(st: &AppState, channel: Uuid, user: Uuid) -> AppResult<bool> {
    Ok(sqlx::query_scalar(
        "INSERT INTO call_participants (channel_id, user_id) VALUES ($1, $2)
         ON CONFLICT (channel_id, user_id) DO UPDATE SET seen_at = now()
         RETURNING xmax = 0",
    )
    .bind(channel)
    .bind(user)
    .fetch_one(&st.db)
    .await?)
}

/// Clients repeat this while connected; it also restores an entry that expired.
pub async fn keep_alive(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<StatusCode> {
    require_member(&st.db, channel, user).await?;
    if touch(&st, channel, user).await? {
        changed(&st, channel, None).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

pub async fn leave(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(channel): Path<Uuid>,
) -> AppResult<StatusCode> {
    let left = sqlx::query("DELETE FROM call_participants WHERE channel_id = $1 AND user_id = $2")
        .bind(channel)
        .bind(user)
        .execute(&st.db)
        .await?
        .rows_affected();
    if left > 0 {
        changed(&st, channel, None).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// Disconnects someone who may no longer be in these channels. Their app would hang up by
/// itself, but the media server must not rely on that.
pub fn kick(st: &AppState, user: Uuid, channels: Vec<Uuid>) {
    if st.cfg.livekit.is_none() || channels.is_empty() {
        return;
    }
    let st = st.clone();
    tokio::spawn(async move {
        if let Err(e) = try_kick(&st, user, channels).await {
            tracing::warn!("removing from calls: {e:?}");
        }
    });
}

async fn try_kick(st: &AppState, user: Uuid, channels: Vec<Uuid>) -> AppResult<()> {
    let left: Vec<Uuid> = sqlx::query_scalar(
        "DELETE FROM call_participants WHERE user_id = $1 AND channel_id = ANY($2)
         RETURNING channel_id",
    )
    .bind(user)
    .bind(&channels)
    .fetch_all(&st.db)
    .await?;
    for channel in left {
        changed(st, channel, None).await?;
    }
    let active = room_service(st, "ListRooms", json!({ "names": channels }), None).await?;
    for room in active["rooms"].as_array().into_iter().flatten() {
        let name = room["name"].as_str().unwrap_or_default();
        let body = json!({ "room": name, "identity": user });
        // Fails when they are not in it, which is fine.
        if let Err(e) = room_service(st, "RemoveParticipant", body, Some(name)).await {
            tracing::debug!("not removed from {name}: {e:?}");
        }
    }
    Ok(())
}

async fn room_service(
    st: &AppState,
    method: &str,
    body: Value,
    room: Option<&str>,
) -> AppResult<Value> {
    let lk = st.cfg.livekit.as_ref().ok_or(AppError::NotFound)?;
    let now = Moment::now().unix();
    let grant = match room {
        Some(room) => json!({ "roomAdmin": true, "room": room }),
        None => json!({ "roomList": true }),
    };
    let claims = json!({ "iss": lk.key, "nbf": now - 10, "exp": now + 60, "video": grant });
    let key = EncodingKey::from_secret(lk.secret.as_bytes());
    let token =
        encode(&Header::default(), &claims, &key).map_err(|e| AppError::Internal(e.into()))?;
    let host = lk.api_url.trim_end_matches('/');
    let host = match host.strip_prefix("ws") {
        Some(rest) => format!("http{rest}"),
        None => host.to_owned(),
    };
    let url = format!("{host}/twirp/livekit.RoomService/{method}");
    let send = async {
        let req = st.cfg.http.post(url).bearer_auth(token).json(&body);
        req.send().await?.error_for_status()?.json().await
    };
    send.await
        .map_err(|e: reqwest::Error| AppError::Internal(e.into()))
}

/// Puts out people in calls of channels they are not in, forever. Whoever is removed still holds
/// a token that is valid for some minutes and could return with it.
pub async fn guard(st: AppState) {
    if st.cfg.livekit.is_none() {
        return;
    }
    let mut tick = tokio::time::interval(std::time::Duration::from_secs(20));
    loop {
        tick.tick().await;
        if let Err(e) = put_out_strangers(&st).await {
            tracing::warn!("checking calls: {e:?}");
        }
    }
}

async fn put_out_strangers(st: &AppState) -> AppResult<()> {
    let active = room_service(st, "ListRooms", json!({ "names": [] }), None).await?;
    for room in active["rooms"].as_array().into_iter().flatten() {
        let name = room["name"].as_str().unwrap_or_default();
        // The media server may have rooms of other applications.
        let Ok(channel) = name.parse::<Uuid>() else {
            continue;
        };
        let known: bool =
            sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM channels WHERE id = $1)")
                .bind(channel)
                .fetch_one(&st.db)
                .await?;
        if !known {
            continue;
        }
        // A room that closes meanwhile must not keep the others from being checked.
        if let Err(e) = check_room(st, channel, name).await {
            tracing::warn!("checking call {name}: {e:?}");
        }
    }
    Ok(())
}

async fn check_room(st: &AppState, channel: Uuid, name: &str) -> AppResult<()> {
    // Asked first: whoever joins the channel meanwhile is then in the later answer.
    let inside = room_service(st, "ListParticipants", json!({ "room": name }), Some(name)).await?;
    let members = st.channel_audience(channel).await?;
    for person in inside["participants"].as_array().into_iter().flatten() {
        let id = person["identity"].as_str().and_then(|i| i.parse().ok());
        if id.is_some_and(|id| !members.contains(&id)) {
            let body = json!({ "room": name, "identity": id });
            // Fails when they have just left.
            if let Err(e) = room_service(st, "RemoveParticipant", body, Some(name)).await {
                tracing::warn!("not removed from {name}: {e:?}");
            }
        }
    }
    Ok(())
}

/// Drops people whose app vanished without leaving.
pub async fn expire(st: &AppState) -> AppResult<()> {
    let mut gone: Vec<Uuid> = sqlx::query_scalar(
        "DELETE FROM call_participants WHERE seen_at < now() - interval '45 seconds'
         RETURNING channel_id",
    )
    .fetch_all(&st.db)
    .await?;
    gone.sort();
    gone.dedup();
    for channel in gone {
        changed(st, channel, None).await?;
    }
    Ok(())
}
