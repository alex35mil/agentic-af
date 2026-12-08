//! The queue extension's requests (`queue`): pi's process hands the daemon each message pi would have queued, and asks,
//! at each of pi's boundaries, for the one message to hand pi. The session owns the queue (`session/queue.rs`); this
//! file is the channel's side of it. Neither asks the user.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::oneshot;

use crate::{
    daemon::Daemon,
    session::{
        SessionCmd, SessionKey,
        queue::{Boundary, Ended, Lane},
    },
};

/// What the extension asks.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum QueueOp {
    /// A message pi would have queued in `lane`, with pi's image blocks (`{type, data, mimeType}`).
    Add {
        lane: Lane,
        text: String,
        #[serde(default)]
        images: Vec<Value>,
    },
    /// pi reached `boundary` after a turn or run that `ended` so: the message to hand it, if any.
    Next { boundary: Boundary, ended: Ended },
}

/// What a `queue` request answers.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum QueueResponse {
    /// Queued.
    Added,
    /// The message to hand pi now (`sendUserMessage` with `deliverAs` the lane, images as pi's blocks), or none.
    Next { handover: Option<Handover> },
    /// The session ended.
    Ended,
}

/// The message handed to pi, as the extension sends it.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Handover {
    /// pi's `deliverAs`: `steer` or `followUp`. At `settled` the extension starts a run with it instead.
    pub deliver_as: &'static str,
    pub text: String,
    pub images: Vec<Value>,
}

/// Hands the request to the session and waits for its answer.
pub async fn serve(daemon: &Daemon, session: SessionKey, op: QueueOp) -> QueueResponse {
    let Some(handle) = daemon.session(session) else {
        return QueueResponse::Ended;
    };
    let (reply, answer) = oneshot::channel();
    if handle.tx.send(SessionCmd::Queue { op, reply }).is_err() {
        return QueueResponse::Ended;
    }
    answer.await.unwrap_or(QueueResponse::Ended)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ops_parse() {
        let add: QueueOp = serde_json::from_value(serde_json::json!({
            "kind": "add", "lane": "follow_up", "text": "later",
            "images": [{"type": "image", "data": "AA", "mimeType": "image/png"}]
        }))
        .unwrap();
        assert!(matches!(add, QueueOp::Add { lane: Lane::FollowUp, ref images, .. } if images.len() == 1));
        let next: QueueOp =
            serde_json::from_value(serde_json::json!({"kind": "next", "boundary": "turn_end", "ended": "normally"}))
                .unwrap();
        assert_eq!(
            next,
            QueueOp::Next {
                boundary: Boundary::TurnEnd,
                ended: Ended::Normally
            }
        );
        let stray = serde_json::from_value::<QueueOp>(
            serde_json::json!({"kind": "next", "boundary": "x", "ended": "normally"}),
        );
        assert!(stray.is_err());
    }
}
