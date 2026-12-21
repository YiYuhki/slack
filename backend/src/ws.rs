//! Realtime delivery. The hub is in-process, so run a single backend instance
//! (or put LISTEN/NOTIFY behind `Hub::send`) if you need to scale out.
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};

use axum::{
    extract::{
        ws::{Message, Utf8Bytes, WebSocket, WebSocketUpgrade},
        State,
    },
    response::Response,
};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::mpsc::{channel, Receiver, Sender};
use uuid::Uuid;

use crate::{auth, error::AppResult, AppState};

/// A client that falls this many events behind is disconnected; it refetches on reconnect.
const QUEUE: usize = 256;

type Conns = HashMap<Uuid, HashMap<u64, Sender<Utf8Bytes>>>;

#[derive(Default)]
pub struct Hub {
    conns: Mutex<Conns>,
    next_id: AtomicU64,
}

impl Hub {
    fn register(&self, user: Uuid) -> (u64, bool, Receiver<Utf8Bytes>) {
        let (tx, rx) = channel(QUEUE);
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let mut conns = self.conns.lock().unwrap();
        let mine = conns.entry(user).or_default();
        mine.insert(id, tx);
        (id, mine.len() == 1, rx)
    }

    /// Returns true when this was the user's last connection.
    fn unregister(&self, user: Uuid, id: u64) -> bool {
        let mut conns = self.conns.lock().unwrap();
        let Some(mine) = conns.get_mut(&user) else {
            return true;
        };
        mine.remove(&id);
        let last = mine.is_empty();
        if last {
            conns.remove(&user);
        }
        last
    }

    pub fn is_online(&self, user: Uuid) -> bool {
        self.conns.lock().unwrap().contains_key(&user)
    }

    pub fn send(&self, users: &[Uuid], event: &Value) {
        let text = Utf8Bytes::from(event.to_string());
        let mut conns = self.conns.lock().unwrap();
        for user in users {
            if let Some(mine) = conns.get_mut(user) {
                // Dropping the sender ends that connection's loop, which unregisters it.
                mine.retain(|_, tx| tx.try_send(text.clone()).is_ok());
            }
        }
    }
}

impl AppState {
    pub async fn emit_channel(&self, channel: Uuid, event: Value) -> AppResult<()> {
        let users: Vec<Uuid> =
            sqlx::query_scalar("SELECT user_id FROM channel_members WHERE channel_id = $1")
                .bind(channel)
                .fetch_all(&self.db)
                .await?;
        self.hub.send(&users, &event);
        Ok(())
    }

    pub async fn emit_workspace(&self, workspace: Uuid, event: Value) -> AppResult<()> {
        let users: Vec<Uuid> =
            sqlx::query_scalar("SELECT user_id FROM workspace_members WHERE workspace_id = $1")
                .bind(workspace)
                .fetch_all(&self.db)
                .await?;
        self.hub.send(&users, &event);
        Ok(())
    }

    /// Notifies everyone who shares a workspace with `user`.
    pub async fn emit_peers(&self, user: Uuid, event: Value) -> AppResult<()> {
        let users: Vec<Uuid> = sqlx::query_scalar(
            "SELECT DISTINCT b.user_id FROM workspace_members a
             JOIN workspace_members b USING (workspace_id) WHERE a.user_id = $1",
        )
        .bind(user)
        .fetch_all(&self.db)
        .await?;
        self.hub.send(&users, &event);
        Ok(())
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
async fn authenticate(state: &AppState, socket: &mut WebSocket) -> Option<Uuid> {
    let first = tokio::time::timeout(Duration::from_secs(10), socket.recv()).await;
    let Ok(Some(Ok(Message::Text(text)))) = first else {
        return None;
    };
    match serde_json::from_str(&text) {
        Ok(ClientEvent::Auth { token }) => auth::verify_token(&token, &state.jwt_secret).ok(),
        _ => None,
    }
}

async fn run(state: AppState, mut socket: WebSocket) {
    let Some(user) = authenticate(&state, &mut socket).await else {
        return;
    };
    let (id, first, mut rx) = state.hub.register(user);
    if first {
        presence(&state, user, true).await;
    }

    let (mut sink, mut stream) = socket.split();
    let mut ping = tokio::time::interval(Duration::from_secs(25));
    let mut idle = 0;
    let ready = Message::Text(json!({ "type": "ready" }).to_string().into());
    let mut alive = sink.send(ready).await.is_ok();
    while alive {
        tokio::select! {
            out = rx.recv() => alive = match out {
                Some(text) => sink.send(Message::Text(text)).await.is_ok(),
                None => false,
            },
            _ = ping.tick() => {
                idle += 1;
                alive = idle <= 3 && sink.send(Message::Ping(Default::default())).await.is_ok();
            }
            incoming = stream.next() => match incoming {
                Some(Ok(Message::Text(text))) => {
                    idle = 0;
                    if let Ok(ClientEvent::Typing { channel_id, parent_id }) = serde_json::from_str(&text) {
                        typing(&state, user, channel_id, parent_id).await;
                    }
                }
                Some(Ok(Message::Close(_))) | Some(Err(_)) | None => alive = false,
                Some(Ok(_)) => idle = 0,
            }
        }
    }
    if state.hub.unregister(user, id) {
        presence(&state, user, false).await;
    }
}

async fn presence(state: &AppState, user: Uuid, online: bool) {
    let event = json!({ "type": "presence", "user_id": user, "online": online });
    if let Err(e) = state.emit_peers(user, event).await {
        tracing::warn!("presence: {e}");
    }
}

async fn typing(state: &AppState, user: Uuid, channel: Uuid, parent: Option<Uuid>) {
    let members: Result<Vec<Uuid>, _> =
        sqlx::query_scalar("SELECT user_id FROM channel_members WHERE channel_id = $1")
            .bind(channel)
            .fetch_all(&state.db)
            .await;
    let Ok(mut members) = members else { return };
    if members.contains(&user) {
        members.retain(|m| *m != user);
        state.hub.send(
            &members,
            &json!({ "type": "typing", "channel_id": channel, "parent_id": parent, "user_id": user }),
        );
    }
}
