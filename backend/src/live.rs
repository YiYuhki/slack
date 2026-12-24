//! Realtime delivery. Events go through PostgreSQL (a row plus NOTIFY), so any number of
//! backend instances can run side by side and each delivers to its own sockets.
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

use axum::{
    extract::{
        ws::{Message, Utf8Bytes, WebSocket, WebSocketUpgrade},
        State,
    },
    response::Response,
};
use futures_util::{stream::SplitSink, SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use sqlx::postgres::PgListener;
use tokio::sync::mpsc::{channel, Receiver, Sender};
use uuid::Uuid;

use crate::{
    auth,
    error::{AppError, AppResult},
    AppState,
};

/// A client that falls this many events behind is disconnected; it refetches on reconnect.
const QUEUE: usize = 256;
/// A client that takes nothing for this long is disconnected as well.
const STALLED: Duration = Duration::from_secs(15);
/// Tells a user's sockets to close because their sign-ins were revoked.
const REVOKED: &str = r#"{"type":"session_revoked"}"#;
const PING: &str = r#"{"type":"ping"}"#;

type Conns = HashMap<Uuid, HashMap<u64, Sender<Utf8Bytes>>>;

pub struct Hub {
    instance: Uuid,
    conns: Mutex<Conns>,
    next_id: AtomicU64,
    /// Whose presence changed since it was last announced.
    changed: Mutex<HashSet<Uuid>>,
}

impl Default for Hub {
    fn default() -> Self {
        Self {
            instance: Uuid::new_v4(),
            conns: Mutex::default(),
            next_id: AtomicU64::new(0),
            changed: Mutex::default(),
        }
    }
}

impl Hub {
    fn register(&self, user: Uuid) -> (u64, Receiver<Utf8Bytes>) {
        let (tx, rx) = channel(QUEUE);
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let mut conns = self.conns.lock().unwrap();
        conns.entry(user).or_default().insert(id, tx);
        (id, rx)
    }

    fn unregister(&self, user: Uuid, id: u64) {
        let mut conns = self.conns.lock().unwrap();
        if let Some(mine) = conns.get_mut(&user) {
            mine.remove(&id);
            if mine.is_empty() {
                conns.remove(&user);
            }
        }
    }

    fn is_local(&self, user: Uuid) -> bool {
        self.conns.lock().unwrap().contains_key(&user)
    }

    fn deliver(&self, users: &[Uuid], payload: String) {
        let revoked = payload == REVOKED;
        let text = Utf8Bytes::from(payload);
        let mut conns = self.conns.lock().unwrap();
        for user in users {
            if let Some(mine) = conns.get_mut(user) {
                // Dropping a sender ends that connection's loop, which unregisters it.
                mine.retain(|_, tx| tx.try_send(text.clone()).is_ok() && !revoked);
            }
        }
    }

    fn drop_all(&self) {
        for mine in self.conns.lock().unwrap().values_mut() {
            mine.clear();
        }
    }
}

const PEERS: &str = "SELECT DISTINCT b.user_id FROM workspace_members a
    JOIN workspace_members b USING (workspace_id) WHERE a.user_id = $1";

impl AppState {
    pub async fn publish(&self, users: &[Uuid], event: Value) -> AppResult<()> {
        self.publish_raw(users, event.to_string()).await
    }

    async fn publish_raw(&self, users: &[Uuid], payload: String) -> AppResult<()> {
        if !users.is_empty() {
            sqlx::query(
                "WITH e AS (INSERT INTO live_events (users, payload) VALUES ($1, $2) RETURNING id)
                 SELECT pg_notify('live', id::text) FROM e",
            )
            .bind(users)
            .bind(payload)
            .execute(&self.db)
            .await?;
        }
        Ok(())
    }

    pub async fn revoke_sockets(&self, user: Uuid) -> AppResult<()> {
        self.publish_raw(&[user], REVOKED.into()).await
    }

    /// People who can currently read the channel as members. Someone removed from the
    /// workspace keeps their DM rows, so workspace membership is checked too.
    pub async fn channel_audience(&self, channel: Uuid) -> AppResult<Vec<Uuid>> {
        Ok(sqlx::query_scalar(
            "SELECT cm.user_id FROM channel_members cm
             JOIN channels c ON c.id = cm.channel_id
             JOIN workspace_members wm
               ON wm.workspace_id = c.workspace_id AND wm.user_id = cm.user_id
             WHERE cm.channel_id = $1",
        )
        .bind(channel)
        .fetch_all(&self.db)
        .await?)
    }

    pub async fn emit_channel(&self, channel: Uuid, event: Value) -> AppResult<()> {
        self.publish(&self.channel_audience(channel).await?, event)
            .await
    }

    pub async fn emit_workspace(&self, workspace: Uuid, event: Value) -> AppResult<()> {
        let users: Vec<Uuid> =
            sqlx::query_scalar("SELECT user_id FROM workspace_members WHERE workspace_id = $1")
                .bind(workspace)
                .fetch_all(&self.db)
                .await?;
        self.publish(&users, event).await
    }

    /// Notifies everyone who shares a workspace with `user`.
    pub async fn emit_peers(&self, user: Uuid, event: Value) -> AppResult<()> {
        let users: Vec<Uuid> = sqlx::query_scalar(PEERS)
            .bind(user)
            .fetch_all(&self.db)
            .await?;
        self.publish(&users, event).await
    }

    /// Registers this instance; call before serving and then periodically.
    pub async fn heartbeat(&self) -> AppResult<()> {
        let new: bool = sqlx::query_scalar(
            "INSERT INTO live_instances (id) VALUES ($1)
             ON CONFLICT (id) DO UPDATE SET seen_at = now() RETURNING xmax = 0",
        )
        .bind(self.hub.instance)
        .fetch_one(&self.db)
        .await?;
        if new {
            // Not only at the start: when others gave this instance up, its people were dropped
            // from the list of who is online, and reconnecting puts them back.
            self.hub.drop_all();
        }
        sqlx::query("DELETE FROM live_instances WHERE seen_at < now() - interval '1 minute'")
            .execute(&self.db)
            .await?;
        Ok(())
    }

    pub async fn sign_off(&self) {
        let _ = sqlx::query("DELETE FROM live_instances WHERE id = $1")
            .bind(self.hub.instance)
            .execute(&self.db)
            .await;
    }

    async fn is_online(&self, user: Uuid) -> AppResult<bool> {
        Ok(
            sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM live_users WHERE user_id = $1)")
                .bind(user)
                .fetch_one(&self.db)
                .await?,
        )
    }

    /// Records the user's local connection state and notes a change of overall presence.
    async fn sync_presence(&self, user: Uuid) -> AppResult<()> {
        let before = self.is_online(user).await?;
        loop {
            let local = self.hub.is_local(user);
            let sql = if local {
                "INSERT INTO live_users (user_id, instance_id) VALUES ($1, $2)
                 ON CONFLICT DO NOTHING"
            } else {
                "DELETE FROM live_users WHERE user_id = $1 AND instance_id = $2"
            };
            sqlx::query(sql)
                .bind(user)
                .bind(self.hub.instance)
                .execute(&self.db)
                .await?;
            // Someone who reconnects at once may have been recorded before this took them out.
            if self.hub.is_local(user) == local {
                break;
            }
        }
        let online = self.is_online(user).await?;
        if online != before {
            self.hub.changed.lock().unwrap().insert(user);
        }
        Ok(())
    }
}

/// Tells people who came and went, forever. Changes are collected for a moment: when everybody
/// reconnects at once, one event each for everyone would be millions.
pub async fn announce_presence(st: AppState) {
    let mut tick = tokio::time::interval(Duration::from_millis(500));
    loop {
        tick.tick().await;
        let changed: Vec<Uuid> = st.hub.changed.lock().unwrap().drain().collect();
        if changed.is_empty() {
            continue;
        }
        if let Err(e) = presence_events(&st, &changed).await {
            tracing::warn!("presence: {e}");
            st.hub.changed.lock().unwrap().extend(changed);
        }
    }
}

async fn presence_events(st: &AppState, users: &[Uuid]) -> AppResult<()> {
    let by_workspace: Vec<(Uuid, Vec<Uuid>, Vec<Uuid>)> = sqlx::query_as(
        "SELECT workspace_id,
                coalesce(array_agg(user_id) FILTER (WHERE online), '{}'),
                coalesce(array_agg(user_id) FILTER (WHERE NOT online), '{}')
         FROM (SELECT workspace_id, user_id, user_id IN (SELECT user_id FROM live_users) AS online
               FROM workspace_members WHERE user_id = ANY($1)) changed
         GROUP BY workspace_id",
    )
    .bind(users)
    .fetch_all(&st.db)
    .await?;
    for (ws, online, offline) in by_workspace {
        let event = json!({ "type": "presence", "online": online, "offline": offline });
        st.emit_workspace(ws, event).await?;
    }
    Ok(())
}

/// Forwards published events to local sockets, forever.
pub async fn listen(st: AppState, mut listener: PgListener) {
    loop {
        match listener.try_recv().await {
            Ok(Some(n)) => {
                let Ok(id) = n.payload().parse::<i64>() else {
                    continue;
                };
                let row: Result<Option<(Vec<Uuid>, String)>, _> =
                    sqlx::query_as("SELECT users, payload FROM live_events WHERE id = $1")
                        .bind(id)
                        .fetch_optional(&st.db)
                        .await;
                match row {
                    Ok(Some((users, payload))) => st.hub.deliver(&users, payload),
                    Ok(None) => {}
                    Err(e) => {
                        tracing::error!("reading live event: {e}");
                        st.hub.drop_all();
                    }
                }
            }
            // The connection broke and events may be lost: make clients reconnect and refetch.
            Ok(None) => st.hub.drop_all(),
            Err(e) => {
                tracing::error!("live listener: {e}");
                st.hub.drop_all();
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum ClientEvent {
    Auth {
        token: String,
    },
    Typing {
        channel_id: Uuid,
        parent_id: Option<Uuid>,
    },
}

pub async fn handler(State(state): State<AppState>, upgrade: WebSocketUpgrade) -> Response {
    upgrade
        .max_message_size(16 * 1024)
        .on_upgrade(move |socket| run(state, socket))
}

/// The token arrives as the first frame rather than in the URL, which would end up in logs.
async fn authenticate(state: &AppState, socket: &mut WebSocket) -> Option<(Uuid, String)> {
    let first = tokio::time::timeout(Duration::from_secs(10), socket.recv()).await;
    let Ok(Some(Ok(Message::Text(text)))) = first else {
        return None;
    };
    match serde_json::from_str(&text) {
        Ok(ClientEvent::Auth { token }) => {
            let claims = auth::verify_token(state, &token).await.ok()?;
            Some((claims.sub, token))
        }
        _ => None,
    }
}

/// False when the connection is of no more use. Without a limit, a client that stops reading would
/// be kept, and shown as online, for as long as it likes.
async fn send(sink: &mut SplitSink<WebSocket, Message>, message: Message) -> bool {
    matches!(
        tokio::time::timeout(STALLED, sink.send(message)).await,
        Ok(Ok(()))
    )
}

async fn run(state: AppState, mut socket: WebSocket) {
    let Some((user, token)) = authenticate(&state, &mut socket).await else {
        return;
    };
    let (id, mut rx) = state.hub.register(user);
    // Again, in case the session was revoked before the socket could be told so.
    if auth::verify_token(&state, &token).await.is_err() {
        state.hub.unregister(user, id);
        return;
    }
    if let Err(e) = state.sync_presence(user).await {
        tracing::warn!("presence: {e}");
    }

    let (mut sink, mut stream) = socket.split();
    let mut ping = tokio::time::interval(Duration::from_secs(25));
    let (mut idle, mut pings) = (0, 0u32);
    let mut typed: Option<Instant> = None;
    let ready = Message::Text(json!({ "type": "ready" }).to_string().into());
    let mut alive = send(&mut sink, ready).await;
    while alive {
        tokio::select! {
            out = rx.recv() => alive = match out {
                Some(text) => send(&mut sink, Message::Text(text)).await,
                None => false,
            },
            _ = ping.tick() => {
                idle += 1;
                pings += 1;
                // Every five minutes, in case the session expired or was signed out.
                let ended = pings % 12 == 0
                    && matches!(
                        auth::verify_token(&state, &token).await,
                        Err(AppError::Unauthorized(_))
                    );
                // The frame makes the other side answer. The text is for the app, which in a
                // browser cannot see frames: silence tells it that the connection is dead.
                alive = !ended
                    && idle <= 3
                    && send(&mut sink, Message::Ping(Default::default())).await
                    && send(&mut sink, Message::Text(PING.into())).await;
            }
            incoming = stream.next() => match incoming {
                Some(Ok(Message::Text(text))) => {
                    idle = 0;
                    // Apps send this every few seconds; more would only burden everyone else.
                    let soon = typed.is_some_and(|t| t.elapsed() < Duration::from_secs(1));
                    if soon {
                        continue;
                    }
                    if let Ok(ClientEvent::Typing { channel_id, parent_id }) = serde_json::from_str(&text) {
                        typed = Some(Instant::now());
                        typing(&state, user, channel_id, parent_id).await;
                    }
                }
                Some(Ok(Message::Close(_))) | Some(Err(_)) | None => alive = false,
                Some(Ok(_)) => idle = 0,
            }
        }
    }
    state.hub.unregister(user, id);
    if let Err(e) = state.sync_presence(user).await {
        tracing::warn!("presence: {e}");
    }
}

async fn typing(state: &AppState, user: Uuid, channel: Uuid, parent: Option<Uuid>) {
    let Ok(mut members) = state.channel_audience(channel).await else {
        return;
    };
    if members.contains(&user) {
        members.retain(|m| *m != user);
        let event = json!({
            "type": "typing", "channel_id": channel, "parent_id": parent, "user_id": user,
        });
        let _ = state.publish(&members, event).await;
    }
}
