//! The session task's queue handlers: it takes each message pi would have queued (the queue extension's `add`), hands
//! pi one message at each boundary (`next`), applies clients' changes to queued messages, and keeps attached clients'
//! view of the queue (pi's `queue_update` records) the daemon's. The queue itself is `session/queue.rs`.

use super::*;
use crate::{
    agent::queue::{Handover as WireHandover, QueueOp, QueueResponse},
    session::queue::{Boundary, BoxContent, Ended, Handover, QueueError, QueuedImage, SendNow, Sent},
};

impl SessionTask {
    /// The queue extension's request.
    pub(super) fn queue_request(&mut self, op: QueueOp) -> QueueResponse {
        match op {
            QueueOp::Add { lane, text, images } => {
                let images = self.queued_images(&images);
                self.view.queue_mut().add(lane, text, images);
                self.queue_changed();
                QueueResponse::Added
            }
            QueueOp::Next { boundary, ended } => {
                let handover = self.view.queue_mut().next(boundary, ended);
                self.queue_changed();
                QueueResponse::Next {
                    handover: handover.map(|h| WireHandover {
                        deliver_as: h.lane.pi_name(),
                        text: h.content.text,
                        images: h.content.images,
                    }),
                }
            }
        }
    }

    /// A client's change to a queued message.
    pub(super) fn queue_change(&mut self, command: QueueCommand) -> Result<QueueOutcome, QueueError> {
        let working = self.replay.working();
        let outcome = match command {
            QueueCommand::Remove(id) => self.view.queue_mut().remove(id).map(|()| QueueOutcome::Done),
            QueueCommand::Switch(id) => self.view.queue_mut().switch(id).map(|_| QueueOutcome::Done),
            QueueCommand::Edit { message, previous } => {
                self.view.queue_mut().edit(message, previous).map(QueueOutcome::Content)
            }
            QueueCommand::CancelEdit => {
                let previous = self.view.queue_mut().cancel_edit();
                if previous.is_ok() {
                    self.hand_over_if_idle(working);
                }
                previous.map(QueueOutcome::Content)
            }
            QueueCommand::SendNow(id) => match self.view.queue_mut().send_now(id, working)? {
                SendNow::Next => Ok(QueueOutcome::Done),
                SendNow::Start(handover) => {
                    self.start_with(handover);
                    Ok(QueueOutcome::Done)
                }
            },
        };
        self.queue_changed();
        outcome
    }

    /// The prompt box is sent while it holds a queued message: that message is saved as edited, in its place and lane,
    /// and the reply carries what the box had, for the daemon to put back (`restore`). `None` when no message is open in
    /// the box: the caller sends a new message (which resumed what an abort kept).
    pub(super) fn send_edited(&mut self, text: &str, images: &[Value]) -> Option<Value> {
        let content = BoxContent {
            text: text.to_string(),
            images: images.to_vec(),
        };
        let previous = match self.view.send_queued(content) {
            Sent::New => {
                self.queue_changed();
                return None;
            }
            Sent::Edited { previous } => previous,
        };
        self.hand_over_if_idle(self.replay.working());
        self.queue_changed();
        Some(json!({"disposition": "edited", "restore": {"text": previous.text, "images": previous.images}}))
    }

    /// An edit ended: while the agent works, the message goes at its next boundary. While it's idle, no boundary is
    /// coming, so what's next goes now, as it would have when the run ended (unless an abort kept it).
    fn hand_over_if_idle(&mut self, working: bool) {
        if working {
            return;
        }
        if let Some(handover) = self.view.queue_mut().next(Boundary::Settled, Ended::Normally) {
            self.start_with(handover);
        }
    }

    /// A message the user sends while the agent is idle starts a run: pi's prompt, as `session.send` writes it.
    fn start_with(&mut self, handover: Handover) {
        self.next_internal += 1;
        let id = format!("piton:q:{}", self.next_internal);
        let mut rpc = json!({
            "type": "prompt",
            "id": id,
            "message": handover.content.text,
            "streamingBehavior": handover.lane.pi_name(),
        });
        if !handover.content.images.is_empty() {
            rpc["images"] = Value::Array(handover.content.images);
        }
        self.send_to_pi(&rpc);
    }

    /// pi's image blocks, each numbered as the view serves it.
    fn queued_images(&mut self, blocks: &[Value]) -> Vec<QueuedImage> {
        blocks
            .iter()
            .filter_map(|block| {
                let data = block.get("data")?.as_str()?.to_string();
                let mime_type = block.get("mimeType")?.as_str()?.to_string();
                Some(QueuedImage {
                    id: self.view.next_image_id(),
                    mime_type,
                    data,
                })
            })
            .collect()
    }

    /// The queue changed: the view state shows it, and attached clients (pi.nvim) get it as pi's `queue_update`.
    pub(super) fn queue_changed(&mut self) {
        let record = self.view.queue_mut().pi_record();
        if self.queue_sent.as_ref() != Some(&record) {
            self.queue_sent = Some(record.clone());
            self.emit_record(record);
        }
        self.publish_view_state();
    }

    /// An attached client's `clear_queue` (pi.nvim's Esc): the daemon holds the queue, so it answers with what it held.
    pub(super) fn clear_queue(&mut self, client: ClientId, command: &Map<String, Value>) {
        let data = self.view.queue_mut().clear();
        self.queue_changed();
        let mut response = json!({"type": "response", "command": "clear_queue", "success": true, "data": data});
        if let Some(id) = command.get("id") {
            response["id"] = id.clone();
        }
        if let Some(tx) = self.clients.get(&client) {
            let _ = tx.send(Frame::Record(response.to_string().into()));
        }
    }
}
