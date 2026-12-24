//! Reads what a refused request still has to say. Closing the connection in the middle of an
//! upload makes the proxy in front answer 502, and the app never learns that, for example, it
//! has been signed out. A connection closed right after an answer is as bad: the proxy may just be
//! sending somebody else's request on it.
use std::{
    pin::Pin,
    task::{Context, Poll},
    time::Duration,
};

use axum::{
    body::{Body, BodyDataStream, Bytes, HttpBody},
    extract::Request,
    middleware::Next,
    response::Response,
};
use futures_util::{Stream, StreamExt};
use tokio::{sync::oneshot, time::timeout};

/// More than nginx lets through (`client_max_body_size`), so that it always gets to the end.
const MOST: usize = 28 * 1024 * 1024;
const PATIENCE: Duration = Duration::from_secs(30);

/// Hands the rest of the body back when a handler drops it.
struct Leftover {
    rest: Option<BodyDataStream>,
    back: Option<oneshot::Sender<BodyDataStream>>,
}

impl Stream for Leftover {
    type Item = Result<Bytes, axum::Error>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let Some(rest) = &mut self.rest else {
            return Poll::Ready(None);
        };
        let next = rest.poll_next_unpin(cx);
        if matches!(next, Poll::Ready(None | Some(Err(_)))) {
            self.rest = None;
        }
        next
    }
}

impl Drop for Leftover {
    fn drop(&mut self) {
        if let (Some(rest), Some(back)) = (self.rest.take(), self.back.take()) {
            let _ = back.send(rest);
        }
    }
}

pub async fn read_to_end(req: Request, next: Next) -> Response {
    // Whoever asks first is not sending yet.
    if req.body().is_end_stream() || req.headers().contains_key("expect") {
        return next.run(req).await;
    }
    let (back, mut leftover) = oneshot::channel();
    let req = req.map(|body| {
        Body::from_stream(Leftover {
            rest: Some(body.into_data_stream()),
            back: Some(back),
        })
    });
    let res = next.run(req).await;
    if let Ok(mut rest) = leftover.try_recv() {
        let read = async {
            let mut size = 0;
            while let Some(Ok(chunk)) = rest.next().await {
                size += chunk.len();
                if size > MOST {
                    break;
                }
            }
        };
        let _ = timeout(PATIENCE, read).await;
    }
    res
}
