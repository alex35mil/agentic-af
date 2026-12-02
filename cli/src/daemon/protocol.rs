//! Messages between the daemon and its local clients (`piton attach`, the CLI) over the Unix socket.
//!
//! Every connection starts with one [`Hello`] line. After an `rpc` hello the client sends raw pi RPC lines and the
//! daemon sends tagged frames: `r<pi record>` or `c<AttachControl>`, one per line, so control messages never mix with
//! pi records on `piton attach`'s stdout. After a `control` hello the client sends one [`ControlRequest`] line and gets
//! one [`ControlResponse`] line.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::session::LiveInfo;

pub const PROTOCOL_VERSION: u32 = 1;

pub const FRAME_RECORD: u8 = b'r';
pub const FRAME_CONTROL: u8 = b'c';

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "protocol", rename_all = "snake_case")]
pub enum Hello {
    /// Raw pi RPC for a running session of the checkout `workspace` is in.
    Rpc {
        version: u32,
        workspace: PathBuf,
        #[serde(default)]
        client: Option<String>,
    },
    /// One control request and its response.
    Control { version: u32 },
    /// The native clients' protocol: requests with ids, replies, and pushed session-list and session-view updates.
    /// See [`ViewRequest`]. `device` decides which of the client file's device sections the connection sees.
    View {
        version: u32,
        #[serde(default)]
        client: Option<String>,
        device: crate::config::Device,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AttachControl {
    /// The connection joined this session.
    Welcome { session: u64 },
    /// The connection couldn't be set up; the daemon closes it.
    Error { message: String },
    /// The checkout has no running session to join (or the one resuming there failed); the daemon closes the connection.
    /// `piton attach` exits 3, like a pi that ended: there's nothing to reconnect to.
    NoSession { message: String },
    /// The connection ends; the daemon closes it.
    End {
        reason: EndReason,
        #[serde(default)]
        stderr: Vec<String>,
    },
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EndReason {
    /// The session's pi ended (terminated or crashed). `piton attach` exits 3.
    PiExited,
    /// The daemon is shutting down. `piton attach` exits 1, so clients reconnect later.
    DaemonShutdown,
    /// The daemon is restarting the session on its file (new credentials). `piton attach` exits 1, so clients reconnect
    /// and join the resumed session.
    Restart,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ControlRequest {
    List,
    /// Creates a session through the creation route (`piton start`), as the apps do, without the roots' limit.
    Create(super::route::CreateRequest),
    /// Saves a new session's prompt as a draft the apps show (`piton start --draft`), without the roots' limit.
    Draft {
        target: super::drafts::TargetRequest,
        text: String,
    },
    Stop {
        /// pi session id, session file, or piton session key.
        session: String,
    },
    WorkerCreate(crate::project::CreateRequest),
    WorkerList {
        /// The source checkout or any of its workers.
        source: PathBuf,
    },
    WorkerDelete {
        path: PathBuf,
        /// Delete despite uncommitted changes or unpushed commits.
        #[serde(default)]
        force: bool,
        /// How the source is fast-forwarded afterwards when the update changes protected files.
        #[serde(default)]
        update: crate::project::update::DeleteUpdate,
    },
    /// A workspace's trust state (`piton trust status`).
    TrustStatus {
        workspace: PathBuf,
    },
    /// Records the user's decision for a workspace's repository, for the grants they were shown (`piton trust
    /// allow|deny`).
    TrustDecide {
        workspace: PathBuf,
        decision: crate::apps::TrustDecisionWire,
        grants: crate::config::Grants,
    },
    /// Forgets the decision (`piton trust reset`): the next launch asks again.
    TrustReset {
        workspace: PathBuf,
    },
    /// The host logging policy in effect (`piton logging status`, the collector).
    Logging,
    /// Switch host logging until the policy expires or the daemon restarts.
    SetLogging {
        policy: crate::logging::Policy,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ControlResponse {
    Sessions {
        sessions: Vec<LiveInfo>,
    },
    /// The created session's list entry.
    Created {
        session: Box<crate::session::SessionEntry>,
    },
    /// The saved draft.
    Drafted {
        draft: crate::session::Draft,
    },
    Stopped {
        forced: bool,
    },
    Worker {
        worker: crate::project::WorkerInfo,
    },
    Workers {
        workers: Vec<WorkerEntry>,
    },
    WorkerDeleted {
        /// Sessions that were running in the worker and got stopped.
        stopped: usize,
        /// Set when the source couldn't be fast-forwarded afterwards.
        warning: Option<String>,
    },
    /// A worker operation was refused for a reason the caller can act on.
    WorkerRefused {
        refusal: crate::project::WorkerRefusal,
    },
    Logging {
        logging: crate::logging::State,
    },
    /// A launch needs the user's trust first.
    TrustNeeded {
        needed: crate::trust::TrustNeeded,
    },
    /// A repository's trust state, and its source checkout.
    Trust {
        source: PathBuf,
        trust: crate::trust::TrustState,
    },
    /// A decision refused because the repository's grants changed since they were shown: ask again with `trust`.
    TrustChanged {
        source: PathBuf,
        trust: crate::trust::TrustState,
    },
    Error {
        message: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkerEntry {
    #[serde(flatten)]
    pub worker: crate::project::WorkerInfo,
    /// Live sessions in the worker.
    pub sessions: Vec<LiveInfo>,
}
