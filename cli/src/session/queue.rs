//! The session's queue: messages sent while the agent works, held by Piton instead of pi, so each can be shown, edited,
//! removed, or switched until it's handed over (`docs/design.md`, "The queue").
//!
//! The pi package's `queue` extension takes every queued message before pi queues it and sends it here; at each of pi's
//! boundaries (a turn ended, the run would stop, the run settled) it asks for the one message to hand pi, and pi
//! delivers that message at the same boundary. So a message is in exactly one place: here until it's handed over, pi's
//! after. Steers waiting at a boundary go together, merged into one message; follow-ups go one at a time. One message
//! per hand-off means pi's own queue modes never apply and nothing handed over stays in pi's queue.
//!
//! Each message's lifecycle is one state ([`Held`]): waiting, kept after an abort, open in the prompt box, or handed to
//! pi until pi delivers it. Every change goes through [`MessageQueue`]'s operations, which return typed errors
//! ([`QueueError`]) for a message that's gone or in the wrong state.

use serde::Serialize;
use serde_json::{Value, json};

use super::view::ImageId;

/// How a message is delivered: a steer at the next turn boundary, a follow-up when the run would stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Lane {
    Steer,
    FollowUp,
}

impl Lane {
    /// pi's `deliverAs` (and `streamingBehavior`) for it.
    pub fn pi_name(self) -> &'static str {
        match self {
            Lane::Steer => "steer",
            Lane::FollowUp => "followUp",
        }
    }

    fn other(self) -> Lane {
        match self {
            Lane::Steer => Lane::FollowUp,
            Lane::FollowUp => Lane::Steer,
        }
    }
}

/// The daemon's id for a queued message, stable while it's queued.
pub type MessageId = u64;

/// One image of a queued message: pi's data, kept until it's handed over, and its id for `session.image`.
#[derive(Debug, Clone, PartialEq)]
pub struct QueuedImage {
    pub id: ImageId,
    pub mime_type: String,
    /// pi's base64 data.
    pub data: String,
}

impl QueuedImage {
    /// pi's image block.
    pub fn for_pi(&self) -> Value {
        json!({"type": "image", "data": self.data, "mimeType": self.mime_type})
    }
}

/// A prompt box's content: what one had before a queued message was loaded into it, put back when the edit ends.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct BoxContent {
    pub text: String,
    /// pi's image blocks (`{type, data, mimeType}`).
    pub images: Vec<Value>,
}

/// Where a queued message is in its lifecycle. It changes only through [`Held::after`].
#[derive(Debug, Clone, PartialEq)]
pub enum Held {
    /// Waiting for its boundary.
    Waiting,
    /// Kept after an abort: nothing sends it until the user does.
    Paused,
    /// Loaded into the session's prompt box: never handed over while it's there. `previous` is what the box had;
    /// `paused` whether it was kept after an abort (a cancelled edit leaves it so).
    Editing { previous: BoxContent, paused: bool },
    /// Given to pi at a boundary, until pi's next user message (the one it delivered).
    Handed,
}

/// What happens to one queued message.
#[derive(Debug, Clone, PartialEq)]
enum HeldEvent {
    /// Opened in the prompt box, which had `previous`.
    Edit { previous: BoxContent },
    /// The edit ends: cancelled, or sent as edited.
    EndEdit,
    /// The run was aborted: what waits is kept.
    Abort,
    /// Handed to pi at a boundary.
    HandOver,
    /// The user sends it now, while the agent works: it waits for the next boundary again.
    SendNow,
    /// The user sent something: what an abort kept goes at its boundary again.
    Resume,
}

/// Why a message's state doesn't take an event.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Refusal {
    BeingEdited,
    Sending,
    NotEditing,
    /// A paused message isn't handed over at a boundary.
    Paused,
}

impl Refusal {
    /// The error a client gets. (`Paused` comes only from a hand-off, which skips what can't go; a client never sees it.)
    fn for_message(self, message: MessageId) -> QueueError {
        match self {
            Refusal::BeingEdited => QueueError::BeingEdited { message },
            Refusal::Sending => QueueError::Sending { message },
            Refusal::NotEditing | Refusal::Paused => QueueError::NotEditing,
        }
    }
}

/// A message's next state, and, when an edit ended, what the prompt box had before it.
#[derive(Debug, Clone, PartialEq)]
struct Transition {
    next: Held,
    released: Option<BoxContent>,
}

impl Held {
    /// The state after `event`, or why this state doesn't take it.
    fn after(&self, event: HeldEvent) -> Result<Transition, Refusal> {
        let next = |next| Ok(Transition { next, released: None });
        match (self, event) {
            (Held::Waiting, HeldEvent::Edit { previous }) => next(Held::Editing {
                previous,
                paused: false,
            }),
            (Held::Paused, HeldEvent::Edit { previous }) => next(Held::Editing { previous, paused: true }),
            (Held::Editing { previous, paused }, HeldEvent::EndEdit) => Ok(Transition {
                next: match paused {
                    true => Held::Paused,
                    false => Held::Waiting,
                },
                released: Some(previous.clone()),
            }),
            (Held::Waiting, HeldEvent::Abort) => next(Held::Paused),
            // Open in the box during an abort: kept, paused, once the edit ends.
            (Held::Editing { previous, .. }, HeldEvent::Abort) => next(Held::Editing {
                previous: previous.clone(),
                paused: true,
            }),
            (Held::Paused | Held::Handed, HeldEvent::Abort) => next(self.clone()),
            (Held::Paused, HeldEvent::Resume) => next(Held::Waiting),
            (Held::Editing { previous, .. }, HeldEvent::Resume) => next(Held::Editing {
                previous: previous.clone(),
                paused: false,
            }),
            (Held::Waiting | Held::Handed, HeldEvent::Resume) => next(self.clone()),
            (Held::Waiting, HeldEvent::HandOver) => next(Held::Handed),
            (Held::Waiting | Held::Paused, HeldEvent::SendNow) => next(Held::Waiting),
            (Held::Waiting | Held::Paused, HeldEvent::EndEdit) => Err(Refusal::NotEditing),
            // Kept after an abort: only the user sends it.
            (Held::Paused, HeldEvent::HandOver) => Err(Refusal::Paused),
            (Held::Editing { .. }, HeldEvent::Edit { .. } | HeldEvent::HandOver | HeldEvent::SendNow) => {
                Err(Refusal::BeingEdited)
            }
            (Held::Handed, HeldEvent::Edit { .. } | HeldEvent::HandOver | HeldEvent::SendNow | HeldEvent::EndEdit) => {
                Err(Refusal::Sending)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct QueuedMessage {
    pub id: MessageId,
    pub lane: Lane,
    pub text: String,
    pub images: Vec<QueuedImage>,
    pub held: Held,
}

impl QueuedMessage {
    fn content(&self) -> BoxContent {
        BoxContent {
            text: self.text.clone(),
            images: self.images.iter().map(QueuedImage::for_pi).collect(),
        }
    }
}

/// Why a queue operation didn't happen.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, thiserror::Error)]
#[serde(tag = "code", rename_all = "snake_case")]
pub enum QueueError {
    /// The message isn't queued: the agent already took it, or it was removed.
    #[error("that message was already sent or removed")]
    AlreadySent { message: MessageId },
    /// The agent is taking the message at this boundary.
    #[error("the agent is taking that message now")]
    Sending { message: MessageId },
    /// The message is open in the prompt box: send or cancel that edit first.
    #[error("that message is being edited")]
    BeingEdited { message: MessageId },
    /// Another message is open in the prompt box: a session edits one at a time.
    #[error("another queued message is being edited")]
    OtherEditing { editing: MessageId },
    /// No message is open in the prompt box.
    #[error("no queued message is being edited")]
    NotEditing,
    /// Send Now while the agent works: the message goes at its boundary anyway.
    #[error("the agent is working: the message goes when its turn comes")]
    AgentWorking { message: MessageId },
}

/// One of pi's boundaries, as the extension reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Boundary {
    /// A turn ended: steers go.
    TurnEnd,
    /// The run would stop: steers, else one follow-up, continue it.
    AgentEnd,
    /// The run settled: the next message starts a run.
    Settled,
}

/// How the turn or run before a boundary ended, as the extension reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Ended {
    /// A reply that ended normally (with or without tool calls).
    Normally,
    /// The user or an extension aborted it.
    Aborted,
    /// A provider error (a context overflow among them): pi may retry or compact.
    Error,
    /// The reply was cut off at its token limit.
    Length,
}

/// The one message handed to pi at a boundary: steers merged, or one follow-up.
#[derive(Debug, Clone, PartialEq)]
pub struct Handover {
    pub lane: Lane,
    pub content: BoxContent,
}

/// What a sent prompt box does: an edit's message is saved in its place; a new one goes to pi.
#[derive(Debug, Clone, PartialEq)]
pub enum Sent {
    /// The prompt box held a queued message: it's saved as edited, in its place and lane, and the box gets back what it
    /// had (`previous`). While the agent is idle, the caller hands over what's next (`next` at `Settled`).
    Edited { previous: BoxContent },
    /// No message was being edited: the caller sends the box as a new message.
    New,
}

/// The session's queue.
#[derive(Debug, Default)]
pub struct MessageQueue {
    /// In the order they were queued; each lane keeps its own order.
    messages: Vec<QueuedMessage>,
    next_id: MessageId,
}

impl MessageQueue {
    /// A message pi would have queued: `images` are its images, each with the id the view serves it under. A new message
    /// is a send: it resumes what an abort kept.
    pub fn add(&mut self, lane: Lane, text: String, images: Vec<QueuedImage>) -> MessageId {
        self.resume();
        self.next_id += 1;
        let id = self.next_id;
        self.messages.push(QueuedMessage {
            id,
            lane,
            text,
            images,
            held: Held::Waiting,
        });
        id
    }

    pub fn messages(&self) -> &[QueuedMessage] {
        &self.messages
    }

    pub fn image(&self, id: ImageId) -> Option<&QueuedImage> {
        self.messages.iter().flat_map(|m| &m.images).find(|i| i.id == id)
    }

    fn position(&self, id: MessageId) -> Result<usize, QueueError> {
        self.messages
            .iter()
            .position(|m| m.id == id)
            .ok_or(QueueError::AlreadySent { message: id })
    }

    /// Where the message is, when the user may change it: queued, not with pi, not open in the box.
    fn changeable(&self, id: MessageId) -> Result<usize, QueueError> {
        let at = self.position(id)?;
        match self.messages[at].held {
            Held::Waiting | Held::Paused => Ok(at),
            Held::Editing { .. } => Err(QueueError::BeingEdited { message: id }),
            Held::Handed => Err(QueueError::Sending { message: id }),
        }
    }

    /// Applies `event` to the message at `at`: its next state, and what the box had when an edit ended.
    fn apply(&mut self, at: usize, event: HeldEvent) -> Result<Option<BoxContent>, QueueError> {
        let message = &mut self.messages[at];
        let Transition { next, released } = message.held.after(event).map_err(|r| r.for_message(message.id))?;
        message.held = next;
        Ok(released)
    }

    /// A user's send releases what an abort kept: the waiting messages go at their boundaries again.
    pub fn resume(&mut self) {
        for at in 0..self.messages.len() {
            let _ = self.apply(at, HeldEvent::Resume);
        }
    }

    pub fn remove(&mut self, id: MessageId) -> Result<(), QueueError> {
        let at = self.changeable(id)?;
        self.messages.remove(at);
        Ok(())
    }

    /// Moves a message to the other lane, at that lane's end.
    pub fn switch(&mut self, id: MessageId) -> Result<Lane, QueueError> {
        let at = self.changeable(id)?;
        let mut message = self.messages.remove(at);
        message.lane = message.lane.other();
        let lane = message.lane;
        self.messages.push(message);
        Ok(lane)
    }

    /// Opens a message in the prompt box, which had `previous`: held there until the edit ends. Returns its content.
    pub fn edit(&mut self, id: MessageId, previous: BoxContent) -> Result<BoxContent, QueueError> {
        if let Some(editing) = self.editing().filter(|&editing| editing != id) {
            return Err(QueueError::OtherEditing { editing });
        }
        let at = self.position(id)?;
        self.apply(at, HeldEvent::Edit { previous })?;
        Ok(self.messages[at].content())
    }

    /// The message open in the prompt box, when one is.
    pub fn editing(&self) -> Option<MessageId> {
        self.messages
            .iter()
            .find(|m| matches!(m.held, Held::Editing { .. }))
            .map(|m| m.id)
    }

    /// Cancels the edit: the message stays as it was, in its place, and the box gets back what it had. While the agent is
    /// idle, the caller hands over what's next (`next` at `Settled`): the message goes when it would have.
    pub fn cancel_edit(&mut self) -> Result<BoxContent, QueueError> {
        let id = self.editing().ok_or(QueueError::NotEditing)?;
        let at = self.position(id)?;
        Ok(self.apply(at, HeldEvent::EndEdit)?.unwrap_or_default())
    }

    /// The prompt box was sent with `content`. When it held a queued message, that message is saved as edited, in its
    /// place and lane (`switch` changes the lane); edited to nothing, it's removed. Saving isn't a send: what an abort
    /// kept stays kept. Otherwise it's a new message, which resumes what an abort kept. `image_id` numbers images new
    /// in the edit.
    pub fn send(&mut self, content: BoxContent, image_id: impl FnMut() -> ImageId) -> Sent {
        let Some(at) = self.editing().and_then(|id| self.position(id).ok()) else {
            self.resume();
            return Sent::New;
        };
        let previous = match self.apply(at, HeldEvent::EndEdit) {
            Ok(previous) => previous.unwrap_or_default(),
            Err(_) => {
                self.resume();
                return Sent::New;
            }
        };
        if content.text.trim().is_empty() && content.images.is_empty() {
            self.messages.remove(at);
            return Sent::Edited { previous };
        }
        let message = &mut self.messages[at];
        // Its images as sent: the ones it kept keep their ids; new ones get theirs now.
        message.images = images_of(&content.images, &message.images, image_id);
        message.text = content.text;
        Sent::Edited { previous }
    }

    /// The user sends a queued message now; like any send, it resumes what an abort kept.
    /// Only while the agent is idle: it leaves the queue, and the caller starts a run with it. While the agent works it
    /// couldn't go any sooner than its boundary, so it's refused.
    pub fn send_now(&mut self, id: MessageId, working: bool) -> Result<Handover, QueueError> {
        let at = self.position(id)?;
        if working {
            return Err(QueueError::AgentWorking { message: id });
        }
        self.apply(at, HeldEvent::SendNow)?;
        self.resume();
        let message = self.messages.remove(at);
        Ok(Handover {
            lane: message.lane,
            content: message.content(),
        })
    }

    /// pi reached `boundary` after a turn or run that `ended` so: the one message to hand it, if any.
    ///
    /// Steers waiting at a boundary go together, merged (texts joined by a blank line, images in order); a steer whose
    /// text starts with `/` (a skill or prompt template, which pi expands only at a message's start) goes alone, and the
    /// steers after it wait for the next boundary. When the run would stop, the steers, else the first follow-up. After
    /// an error pi may retry or a cut-off reply, nothing until the run settles: pi's own recovery comes first. After an
    /// abort, nothing: the waiting messages are kept, paused, until the user sends them.
    pub fn next(&mut self, boundary: Boundary, ended: Ended) -> Option<Handover> {
        if boundary == Boundary::Settled {
            // A hand-off pi never delivered (an abort right after it): it's pi's now, and it runs with pi's next run.
            self.messages.retain(|m| m.held != Held::Handed);
        }
        match (ended, boundary) {
            (Ended::Aborted, _) => {
                for at in 0..self.messages.len() {
                    let _ = self.apply(at, HeldEvent::Abort);
                }
                return None;
            }
            (Ended::Error | Ended::Length, Boundary::TurnEnd | Boundary::AgentEnd) => return None,
            (Ended::Normally, _) | (Ended::Error | Ended::Length, Boundary::Settled) => {}
        }
        if self.messages.iter().any(|m| m.held == Held::Handed) {
            // pi hasn't delivered the last one yet.
            return None;
        }
        if let Some(handover) = self.take_steers() {
            return Some(handover);
        }
        if self.editing_in(Lane::Steer) {
            // Steers go before follow-ups: a steer being edited holds them too.
            return None;
        }
        match boundary {
            Boundary::TurnEnd => None,
            Boundary::AgentEnd | Boundary::Settled => self.take_follow_up(),
        }
    }

    /// Whether a message of `lane` is open in the prompt box: it and what's after it in its lane are held.
    fn editing_in(&self, lane: Lane) -> bool {
        self.messages
            .iter()
            .any(|m| m.lane == lane && matches!(m.held, Held::Editing { .. }))
    }

    /// The waiting steers before the first one open in the prompt box, merged.
    fn take_steers(&mut self) -> Option<Handover> {
        let mut taken: Vec<usize> = Vec::new();
        for (at, message) in self.messages.iter().enumerate() {
            if message.lane != Lane::Steer {
                continue;
            }
            match message.held {
                Held::Waiting => {}
                // Nothing overtakes the one being edited.
                Held::Editing { .. } => break,
                Held::Paused | Held::Handed => continue,
            }
            let command = message.text.starts_with('/');
            if command && !taken.is_empty() {
                break;
            }
            taken.push(at);
            if command {
                break;
            }
        }
        if taken.is_empty() {
            return None;
        }
        let mut texts = Vec::new();
        let mut images = Vec::new();
        for &at in &taken {
            self.apply(at, HeldEvent::HandOver).ok()?;
            let message = &self.messages[at];
            if !message.text.is_empty() {
                texts.push(message.text.clone());
            }
            images.extend(message.images.iter().map(QueuedImage::for_pi));
        }
        Some(Handover {
            lane: Lane::Steer,
            content: BoxContent {
                text: texts.join("\n\n"),
                images,
            },
        })
    }

    /// The first waiting follow-up, unless one before it is open in the prompt box.
    fn take_follow_up(&mut self) -> Option<Handover> {
        let at = self
            .messages
            .iter()
            .position(|m| m.lane == Lane::FollowUp && matches!(m.held, Held::Waiting | Held::Editing { .. }))?;
        if self.messages[at].held != Held::Waiting {
            return None;
        }
        self.apply(at, HeldEvent::HandOver).ok()?;
        Some(Handover {
            lane: Lane::FollowUp,
            content: self.messages[at].content(),
        })
    }

    /// pi started a user message with `text`: when it's the hand-off, that's delivered and leaves the queue. Returns how
    /// it was queued. The hand-off's text is the message's, or its start when pi appended image hints after a blank line;
    /// a `/` command's is expanded, so any message matches it. A prompt that starts its own run (sent while idle) isn't
    /// the hand-off and leaves it waiting.
    pub fn delivered(&mut self, text: &str) -> Option<Lane> {
        let handed: Vec<&QueuedMessage> = self.messages.iter().filter(|m| m.held == Held::Handed).collect();
        let first = handed.first()?;
        let merged = handed
            .iter()
            .map(|m| m.text.as_str())
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join("\n\n");
        let matches = text == merged
            || text
                .strip_prefix(merged.as_str())
                .is_some_and(|rest| rest.starts_with("\n\n"))
            || merged.starts_with('/');
        if !matches {
            return None;
        }
        let lane = first.lane;
        self.messages.retain(|m| m.held != Held::Handed);
        Some(lane)
    }

    /// An attached client's `clear_queue` (pi.nvim's): every message Piton holds leaves the queue, by lane, as pi's
    /// response lists them. One with pi or open in the prompt box stays.
    pub fn clear(&mut self) -> Value {
        let mut steering = Vec::new();
        let mut follow_up = Vec::new();
        self.messages.retain(|m| match m.held {
            Held::Waiting | Held::Paused => {
                match m.lane {
                    Lane::Steer => steering.push(m.text.clone()),
                    Lane::FollowUp => follow_up.push(m.text.clone()),
                }
                false
            }
            Held::Editing { .. } | Held::Handed => true,
        });
        json!({"steering": steering, "followUp": follow_up})
    }

    /// The queue as the view state shows it.
    /// `working`: the agent is working, so no message can be sent now.
    pub fn state(&self, working: bool) -> QueueState {
        QueueState {
            messages: self
                .messages
                .iter()
                .map(|m| QueueEntry {
                    id: m.id,
                    lane: m.lane,
                    text: m.text.clone(),
                    images: m
                        .images
                        .iter()
                        .map(|i| QueueImage {
                            image: i.id,
                            mime_type: i.mime_type.clone(),
                        })
                        .collect(),
                    state: match m.held {
                        Held::Waiting => EntryState::Waiting,
                        Held::Paused => EntryState::Paused,
                        Held::Editing { .. } => EntryState::Editing,
                        Held::Handed => EntryState::Sending,
                    },
                    sendable: !working && m.held.after(HeldEvent::SendNow).is_ok(),
                })
                .collect(),
        }
    }

    /// The queue as pi's `queue_update` lists it, for attached clients (pi.nvim): the messages Piton still holds.
    pub fn pi_record(&self) -> Value {
        let texts = |lane: Lane| -> Vec<&str> {
            self.messages
                .iter()
                .filter(|m| m.lane == lane && m.held != Held::Handed)
                .map(|m| m.text.as_str())
                .collect()
        };
        json!({"type": "queue_update", "steering": texts(Lane::Steer), "followUp": texts(Lane::FollowUp)})
    }
}

/// An edit's images as `QueuedImage`s: one the message already had (the same data) keeps its id; a new one gets one from
/// `image_id`.
fn images_of(blocks: &[Value], kept: &[QueuedImage], mut image_id: impl FnMut() -> ImageId) -> Vec<QueuedImage> {
    blocks
        .iter()
        .filter_map(|block| {
            let data = block.get("data")?.as_str()?;
            let mime_type = block.get("mimeType")?.as_str()?;
            let id = match kept.iter().find(|i| i.data == data) {
                Some(kept) => kept.id,
                None => image_id(),
            };
            Some(QueuedImage {
                id,
                mime_type: mime_type.to_string(),
                data: data.to_string(),
            })
        })
        .collect()
}

/// The queue in the view state.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct QueueState {
    pub messages: Vec<QueueEntry>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct QueueEntry {
    pub id: MessageId,
    pub lane: Lane,
    pub text: String,
    pub images: Vec<QueueImage>,
    pub state: EntryState,
    /// Whether Send Now applies: the agent is idle and the message is waiting or kept after an abort.
    pub sendable: bool,
}

/// An image reference, as items carry them: fetched with `session.image`.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct QueueImage {
    pub image: ImageId,
    pub mime_type: String,
}

/// Where a queued message is, for the apps.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum EntryState {
    /// Waiting for its boundary: editable.
    Waiting,
    /// Kept after an abort until the user sends it: editable.
    Paused,
    /// Open in the prompt box.
    Editing,
    /// Given to the agent: it's being delivered.
    Sending,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn queue(messages: &[(Lane, &str)]) -> MessageQueue {
        let mut q = MessageQueue::default();
        for (lane, text) in messages {
            q.add(*lane, text.to_string(), Vec::new());
        }
        q
    }

    fn listed(q: &MessageQueue) -> Vec<(Lane, String, EntryState)> {
        q.state(false)
            .messages
            .into_iter()
            .map(|m| (m.lane, m.text, m.state))
            .collect()
    }

    fn text(handover: Option<Handover>) -> Option<String> {
        handover.map(|h| h.content.text)
    }

    fn content(text: &str) -> BoxContent {
        BoxContent {
            text: text.into(),
            images: Vec::new(),
        }
    }

    #[test]
    fn steers_go_together_at_a_turn_and_follow_ups_one_at_a_time() {
        let mut q = queue(&[
            (Lane::Steer, "a"),
            (Lane::FollowUp, "f1"),
            (Lane::Steer, "b"),
            (Lane::FollowUp, "f2"),
        ]);
        let steers = q.next(Boundary::TurnEnd, Ended::Normally).unwrap();
        assert_eq!((steers.lane, steers.content.text.as_str()), (Lane::Steer, "a\n\nb"));
        assert_eq!(
            q.next(Boundary::TurnEnd, Ended::Normally),
            None,
            "one hand-off at a time"
        );
        assert_eq!(
            q.delivered("unrelated"),
            None,
            "another user message isn't the hand-off"
        );
        assert_eq!(q.delivered("a\n\nb"), Some(Lane::Steer));
        assert_eq!(
            q.next(Boundary::TurnEnd, Ended::Normally),
            None,
            "follow-ups wait for the run's end"
        );
        let first = q.next(Boundary::AgentEnd, Ended::Normally).unwrap();
        assert_eq!((first.lane, first.content.text.as_str()), (Lane::FollowUp, "f1"));
        assert_eq!(
            q.delivered("f1\n\n[image resized]"),
            Some(Lane::FollowUp),
            "pi's image hints follow a blank line"
        );
        assert_eq!(text(q.next(Boundary::Settled, Ended::Normally)).as_deref(), Some("f2"));
        q.delivered("f2");
        assert!(q.messages().is_empty());
        assert_eq!(q.delivered("f2"), None, "nothing handed");
    }

    #[test]
    fn a_command_steer_goes_alone() {
        let mut q = queue(&[(Lane::Steer, "a"), (Lane::Steer, "/skill:x go"), (Lane::Steer, "b")]);
        for expected in ["a", "/skill:x go", "b"] {
            assert_eq!(
                text(q.next(Boundary::TurnEnd, Ended::Normally)).as_deref(),
                Some(expected)
            );
            // pi expands a command: whatever it delivers is the hand-off.
            let delivered = match expected.starts_with('/') {
                true => "the skill's text",
                false => expected,
            };
            assert_eq!(q.delivered(delivered), Some(Lane::Steer));
        }
    }

    #[test]
    fn images_merge_in_order() {
        let mut q = MessageQueue::default();
        let image = |id| QueuedImage {
            id,
            mime_type: "image/png".into(),
            data: format!("d{id}"),
        };
        q.add(Lane::Steer, "a".into(), vec![image(1)]);
        q.add(Lane::Steer, String::new(), vec![image(2)]);
        let handed = q.next(Boundary::TurnEnd, Ended::Normally).unwrap();
        assert_eq!(handed.content.text, "a", "an image-only steer adds no text");
        let data: Vec<&str> = handed
            .content
            .images
            .iter()
            .map(|i| i["data"].as_str().unwrap())
            .collect();
        assert_eq!(data, ["d1", "d2"]);
        assert_eq!(q.image(2).unwrap().data, "d2", "served until delivered");
    }

    #[test]
    fn recovery_comes_before_the_queue() {
        let mut q = queue(&[(Lane::Steer, "s"), (Lane::FollowUp, "f")]);
        for ended in [Ended::Error, Ended::Length] {
            assert_eq!(q.next(Boundary::TurnEnd, ended), None);
            assert_eq!(q.next(Boundary::AgentEnd, ended), None);
        }
        assert_eq!(text(q.next(Boundary::Settled, Ended::Error)).as_deref(), Some("s"));
    }

    #[test]
    fn an_abort_keeps_everything_until_the_user_sends_it() {
        let mut q = queue(&[(Lane::Steer, "s"), (Lane::FollowUp, "f")]);
        assert_eq!(q.next(Boundary::TurnEnd, Ended::Aborted), None);
        assert_eq!(
            q.next(Boundary::Settled, Ended::Normally),
            None,
            "nothing goes by itself"
        );
        assert_eq!(
            listed(&q),
            [
                (Lane::Steer, "s".into(), EntryState::Paused),
                (Lane::FollowUp, "f".into(), EntryState::Paused)
            ]
        );
        // The user sends a paused one while idle: out of the queue, to start a run; the rest wait for their boundaries
        // again.
        let f = q.messages()[1].id;
        assert!(q.state(false).messages.iter().all(|m| m.sendable));
        assert_eq!(q.send_now(f, false).unwrap().content.text, "f");
        assert_eq!(q.remove(f), Err(QueueError::AlreadySent { message: f }));
        assert_eq!(listed(&q), [(Lane::Steer, "s".into(), EntryState::Waiting)]);
    }

    #[test]
    fn a_new_message_resumes_what_an_abort_kept() {
        let mut q = queue(&[(Lane::FollowUp, "f"), (Lane::FollowUp, "g")]);
        q.next(Boundary::Settled, Ended::Aborted);
        // Queued after the abort (the user sent while a new run works).
        q.add(Lane::FollowUp, "later".into(), Vec::new());
        assert!(listed(&q).iter().all(|(_, _, state)| *state == EntryState::Waiting));
        assert_eq!(text(q.next(Boundary::AgentEnd, Ended::Normally)).as_deref(), Some("f"));
        // A prompt sent while idle (not queued): its send resumes them too.
        let mut q = queue(&[(Lane::Steer, "s")]);
        q.next(Boundary::Settled, Ended::Aborted);
        assert_eq!(q.send(content("new"), || 1), Sent::New);
        assert_eq!(listed(&q)[0].2, EntryState::Waiting);
    }

    #[test]
    fn a_hand_off_pi_never_delivered_is_pis_after_the_run() {
        let mut q = queue(&[(Lane::Steer, "s")]);
        q.next(Boundary::TurnEnd, Ended::Normally);
        let s = q.messages()[0].id;
        assert_eq!(q.remove(s), Err(QueueError::Sending { message: s }));
        q.next(Boundary::Settled, Ended::Aborted);
        assert!(q.messages().is_empty());
    }

    #[test]
    fn send_now_only_while_idle() {
        let mut q = queue(&[(Lane::Steer, "s"), (Lane::FollowUp, "f")]);
        let f = q.messages()[1].id;
        assert!(
            q.state(true).messages.iter().all(|m| !m.sendable),
            "nothing goes sooner while it works"
        );
        assert_eq!(q.send_now(f, true), Err(QueueError::AgentWorking { message: f }));
        assert_eq!(listed(&q).len(), 2, "unchanged");
        // Open in the box, or with pi: not sendable even when idle.
        q.edit(f, content("")).unwrap();
        assert_eq!(
            q.state(false).messages.iter().map(|m| m.sendable).collect::<Vec<_>>(),
            [true, false]
        );
    }

    #[test]
    fn an_edit_holds_its_lane_and_gives_back_the_box() {
        let mut q = queue(&[(Lane::Steer, "one"), (Lane::Steer, "two"), (Lane::Steer, "three")]);
        let [one, two] = [0, 1].map(|i| q.messages()[i].id);
        assert_eq!(q.edit(two, content("typing")).unwrap().text, "two");
        assert_eq!(q.edit(one, content("")), Err(QueueError::OtherEditing { editing: two }));
        assert_eq!(q.remove(two), Err(QueueError::BeingEdited { message: two }));
        // What's before it goes; it and what's after it wait.
        assert_eq!(text(q.next(Boundary::TurnEnd, Ended::Normally)).as_deref(), Some("one"));
        q.delivered("one");
        assert_eq!(
            q.next(Boundary::TurnEnd, Ended::Normally),
            None,
            "three never overtakes two"
        );
        assert_eq!(q.remove(one), Err(QueueError::AlreadySent { message: one }));
        // Saved: in its place and lane, and the box gets back what it had.
        assert_eq!(
            q.send(content("two!"), || 1),
            Sent::Edited {
                previous: content("typing")
            }
        );
        assert_eq!(
            listed(&q),
            [
                (Lane::Steer, "two!".into(), EntryState::Waiting),
                (Lane::Steer, "three".into(), EntryState::Waiting)
            ]
        );
        assert_eq!(q.send(content("new"), || 1), Sent::New, "nothing open: a new message");
        assert_eq!(
            text(q.next(Boundary::TurnEnd, Ended::Normally)).as_deref(),
            Some("two!\n\nthree")
        );
        q.delivered("two!\n\nthree");
        // Edited to nothing: removed.
        let four = q.add(Lane::FollowUp, "four".into(), Vec::new());
        q.edit(four, content("")).unwrap();
        q.send(content("  "), || 1);
        assert!(q.messages().is_empty());
        // Cancelled: unchanged, in place.
        let five = q.add(Lane::FollowUp, "five".into(), Vec::new());
        q.edit(five, content("")).unwrap();
        assert_eq!(q.cancel_edit(), Ok(content("")));
        assert_eq!(q.cancel_edit(), Err(QueueError::NotEditing));
        assert_eq!(listed(&q), [(Lane::FollowUp, "five".into(), EntryState::Waiting)]);
        // Ended while idle: the caller hands over what's next, which is it.
        assert_eq!(
            text(q.next(Boundary::Settled, Ended::Normally)).as_deref(),
            Some("five")
        );
    }

    #[test]
    fn a_steer_being_edited_holds_the_follow_ups_and_a_follow_up_holds_only_its_lane() {
        let mut q = queue(&[(Lane::Steer, "s"), (Lane::FollowUp, "f1"), (Lane::FollowUp, "f2")]);
        let [s, f1, _] = [0, 1, 2].map(|i| q.messages()[i].id);
        q.edit(s, content("")).unwrap();
        assert_eq!(
            q.next(Boundary::AgentEnd, Ended::Normally),
            None,
            "steers go before follow-ups"
        );
        q.cancel_edit().unwrap();
        q.edit(f1, content("")).unwrap();
        assert_eq!(text(q.next(Boundary::TurnEnd, Ended::Normally)).as_deref(), Some("s"));
        q.delivered("s");
        assert_eq!(
            q.next(Boundary::AgentEnd, Ended::Normally),
            None,
            "f2 never overtakes f1"
        );
    }

    #[test]
    fn an_edit_after_an_abort_stays_kept_until_a_send() {
        let mut q = queue(&[(Lane::Steer, "s"), (Lane::Steer, "t")]);
        q.next(Boundary::Settled, Ended::Aborted);
        let s = q.messages()[0].id;
        // Cancelled or saved, an edit isn't a send: kept.
        q.edit(s, content("")).unwrap();
        q.cancel_edit().unwrap();
        assert_eq!(listed(&q)[0].2, EntryState::Paused);
        q.edit(s, content("")).unwrap();
        q.send(content("s!"), || 1);
        assert_eq!(listed(&q)[0], (Lane::Steer, "s!".into(), EntryState::Paused));
        assert_eq!(q.next(Boundary::Settled, Ended::Normally), None);
        // Aborted while it's open: kept once the edit ends.
        let mut q = queue(&[(Lane::FollowUp, "f")]);
        let f = q.messages()[0].id;
        q.edit(f, content("")).unwrap();
        q.next(Boundary::Settled, Ended::Aborted);
        q.cancel_edit().unwrap();
        assert_eq!(listed(&q)[0].2, EntryState::Paused);
    }

    #[test]
    fn an_edit_keeps_its_images_ids() {
        let mut q = MessageQueue::default();
        let image = QueuedImage {
            id: 4,
            mime_type: "image/png".into(),
            data: "old".into(),
        };
        let id = q.add(Lane::Steer, "a".into(), vec![image.clone()]);
        q.edit(id, content("")).unwrap();
        let blocks = vec![
            image.for_pi(),
            json!({"type": "image", "data": "new", "mimeType": "image/png"}),
        ];
        let mut next = 9;
        q.send(
            BoxContent {
                text: "a".into(),
                images: blocks,
            },
            || {
                next += 1;
                next
            },
        );
        let ids: Vec<ImageId> = q.messages()[0].images.iter().map(|i| i.id).collect();
        assert_eq!(ids, [4, 10]);
    }

    #[test]
    fn switching_moves_to_the_other_lanes_end() {
        let mut q = queue(&[(Lane::FollowUp, "f"), (Lane::Steer, "s")]);
        let f = q.messages()[0].id;
        assert_eq!(q.switch(f), Ok(Lane::Steer));
        assert_eq!(
            text(q.next(Boundary::TurnEnd, Ended::Normally)).as_deref(),
            Some("s\n\nf")
        );
    }

    #[test]
    fn attached_clients_see_and_clear_what_piton_holds() {
        let mut q = queue(&[(Lane::Steer, "s"), (Lane::FollowUp, "f"), (Lane::FollowUp, "g")]);
        q.next(Boundary::TurnEnd, Ended::Normally);
        assert_eq!(
            q.pi_record(),
            json!({"type": "queue_update", "steering": [], "followUp": ["f", "g"]})
        );
        assert_eq!(q.clear(), json!({"steering": [], "followUp": ["f", "g"]}));
        assert_eq!(q.messages().len(), 1, "the steer with pi stays");
    }
}
