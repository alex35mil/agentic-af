//! Piton sessions: one task per pi process ([`task`]), the handle the daemon reaches it through, and the models the task
//! drives (questions, commands, the network gate, lifts, the view, the replay state that neither `get_state` nor
//! `get_entries` contains).

pub mod attachments;
mod commands;
mod compaction;
pub mod context;
mod draft;
mod entries;
pub mod file_change;
pub mod file_review;
pub mod groups;
mod lifecycle;
mod lifts;
pub mod limits;
mod live;
mod network;
mod notice;
mod prompts;
mod questions;
pub mod queue;
mod record;
mod replay;
pub mod runs;
pub mod scope;
mod task;
mod tool_call;
mod tool_view;
mod view;

use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    path::PathBuf,
    process::Stdio,
    sync::{Arc, Mutex},
    time::Duration,
};

use nix::{
    sys::signal::{Signal, killpg},
    unistd::Pid,
};
use serde_json::{Map, Value, json};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, Command},
    sync::{Notify, mpsc, oneshot},
    time::{Instant, sleep_until},
};

pub use self::{
    draft::{Draft, DraftKey, DraftTarget, NewCheckout},
    lifecycle::{
        Event, Lifecycle, Next, PendingWorkerStatus, Placement, Run, Step, StepError, TransitionError, WorkerPlacement,
        first as first_step, following as following_step,
    },
    live::{LiveInfo, LiveState, SessionStatus},
    record::{CheckoutOf, ListedCheckout, ListedDraft, Record, SessionEntry, TrackerItem, checkout_of, now_ms},
    task::spawn,
    view::{DEFAULT_WINDOW as DEFAULT_VIEW_WINDOW, ViewId},
};
use self::{
    prompts::PromptQueue,
    questions::{
        Ended, PendingChange, PendingDelete, PendingLift, PendingRename, PendingWrite, Question, Questions, Showing,
        Unanswered,
    },
    replay::Replay,
    view::{CatchUp, Change, StateInput, View},
};
use crate::{
    config::DaemonConfig,
    daemon::{AttachControl, EndReason},
    launch::{self, Env, LaunchError, LaunchMode, SessionArg},
};

pub type ClientId = u64;
pub type SessionKey = u64;

/// A line for one client: a pi record or a control message.
#[derive(Debug, Clone)]
pub enum Frame {
    Record(Arc<str>),
    Control(Arc<AttachControl>),
}

pub type ClientTx = mpsc::UnboundedSender<Frame>;

/// A native client watching the session view: JSON lines (snapshot, changes, replies).
pub type WatchTx = mpsc::UnboundedSender<Arc<str>>;

/// Where a watcher starts from.
#[derive(Debug, Clone, Copy)]
pub enum WatchFrom {
    /// A snapshot of the newest `limit` items.
    Snapshot { limit: usize },
    /// A copy of view `view` up to `seq`: a catch-up, or a snapshot when it can't be caught up (`View::catch_up`).
    Resume { view: ViewId, seq: u64, limit: usize },
}

/// A command from a native client, turned into pi RPC by the session task.
#[derive(Debug, Clone)]
pub enum ViewCommand {
    /// `message` is the client's id for this message; see [`Sent`].
    Send {
        message: String,
        text: String,
        /// pi's `images` for the message (its draft's, read by the caller): `{type: "image", data, mimeType}`.
        images: Vec<Value>,
        mode: SendMode,
    },
    Abort,
    Answer {
        request_id: String,
        answer: Value,
    },
    /// A typed answer to a Piton question (`session.decide`).
    Decide {
        question: String,
        answer: Value,
    },
    /// pi's session name (`session.rename`).
    Rename {
        name: String,
    },
    /// The models pi can switch to (`session.models`): replies with a [`crate::pi::models::ModelList`].
    Models,
    /// The model pi uses from its next turn (`session.set_model`). pi records it in the session's file, never in its
    /// settings.
    SetModel(crate::pi::models::ModelRef),
    /// The thinking level pi uses from its next turn (`session.set_thinking`), clamped to the model's.
    SetThinking(crate::pi::models::ThinkingLevel),
}

/// What a client does with a queued message. The session's prompt box (its draft) is the daemon's: an edit's content
/// goes there, and what it had comes back, through the outcome.
#[derive(Debug, Clone)]
pub enum QueueCommand {
    Remove(queue::MessageId),
    /// Moves it to the other lane.
    Switch(queue::MessageId),
    /// Opens it in the session's prompt box, which had `previous`: [`QueueOutcome::Content`] is what the box shows now.
    Edit {
        message: queue::MessageId,
        previous: queue::BoxContent,
    },
    /// Leaves the edit: the message stays as it was; [`QueueOutcome::Content`] is what the box had.
    CancelEdit,
    /// Sends it now: first at the next boundary while the agent works, a run of its own when idle.
    SendNow(queue::MessageId),
}

/// What a queue command did.
#[derive(Debug, Clone, PartialEq)]
pub enum QueueOutcome {
    Done,
    /// What the prompt box shows now.
    Content(queue::BoxContent),
}

#[derive(Debug, Clone, Copy)]
pub enum SendMode {
    /// A prompt when idle; queued as a follow-up when a run is active.
    Prompt,
    Steer,
    FollowUp,
}

/// A reply to a native client's request.
pub type ViewReply = oneshot::Sender<Result<Value, String>>;

/// A client command that was forwarded to pi and hasn't been answered.
#[derive(Debug, Clone)]
pub struct Outstanding {
    pub original_id: Option<Value>,
    pub command: String,
}

/// The commands piton itself sends to pi.
#[derive(Debug, Clone)]
pub enum Internal {
    /// The session's identity (id, file, name, model): at launch and after the conversation changes.
    State,
    /// The conversation, to (re)build the session view.
    Entries,
    /// The context window's use and the session's totals, for its context panel.
    SessionStats,
}

impl Internal {
    /// pi's name for the command, as in its responses.
    fn kind(&self) -> &'static str {
        match self {
            Internal::State => "get_state",
            Internal::Entries => "get_entries",
            Internal::SessionStats => "get_session_stats",
        }
    }

    fn rpc(&self, id: String) -> Value {
        match self {
            Internal::State | Internal::Entries | Internal::SessionStats => {
                json!({"id": id, "type": self.kind()})
            }
        }
    }
}

pub enum SessionCmd {
    Attach {
        client: ClientId,
        tx: ClientTx,
        done: oneshot::Sender<()>,
    },
    Detach {
        client: ClientId,
        done: oneshot::Sender<Vec<Outstanding>>,
    },
    FromClient {
        client: ClientId,
        command: Map<String, Value>,
    },
    /// A command from piton itself; its response only updates the session's own state.
    Internal(Internal),
    Watch {
        watcher: ClientId,
        tx: WatchTx,
        from: WatchFrom,
        /// The device of the app watching, and its name (the device's own, from the hello): the context panel lists
        /// watchers by them.
        device: crate::config::Device,
        name: Option<String>,
    },
    /// The daemon read the session's context facts that need Git, the workflow's records, or the tracker: the task
    /// keeps them and sends watchers the context when it changed.
    ContextFacts(Box<context::Facts>),
    /// The account's rate limits changed: the task sends watchers the context when it changed.
    ContextLimits(Option<context::LimitsBox>),
    /// `[zones.window]` changed: the context window's use is zoned by these from now on.
    WindowZones(crate::config::Zones),
    /// `[verbs]` changed: the next runs' verbs are picked from these.
    Verbs(runs::Verbs),
    Unwatch {
        watcher: ClientId,
    },
    ConversationHistory {
        before: view::ItemId,
        limit: usize,
        reply: ViewReply,
    },
    ToolOutput {
        call_id: String,
        reply: ViewReply,
    },
    Image {
        image: view::ImageId,
        reply: ViewReply,
    },
    /// A pending dialog that is a file review, and the session's workspace, for its diff (`session.file_review`). The
    /// diff is worked out by the caller, off the session's task.
    FileReview {
        dialog: String,
        reply: oneshot::Sender<Result<(file_review::ReviewTitle, PathBuf), String>>,
    },
    /// An `edit` or `write` call's change, where its earlier version is, and the session's workspace, for its diff
    /// (`session.tool_diff`). The diff is worked out by the caller, off the session's task.
    ToolDiff {
        call_id: String,
        reply: oneshot::Sender<Result<(file_change::FileChange, file_change::Before, PathBuf), String>>,
    },
    View {
        watcher: ClientId,
        command: ViewCommand,
        reply: ViewReply,
    },
    Stop {
        reason: StopReason,
        done: Option<oneshot::Sender<StopOutcome>>,
    },
    /// A change to a protected file the agent asked for (agent.sock): asked of the user in every client, made on
    /// approval.
    Protected(crate::agent::ProtectedAsk),
    /// A worker operation's question (agent.sock): it waits its turn in the session's questions.
    WorkerQuestion {
        asked: crate::agent::workers::Asked,
    },
    /// Someone who asked a question stopped waiting (or got its answer): the session's questions drop or end it.
    Settle,
    /// A bash call the agent asks the daemon to run (agent.sock): with a per-command grant, or after the user approves.
    RunCommand {
        request: crate::agent::RunRequest,
        reply: oneshot::Sender<crate::agent::RunDecision>,
    },
    /// A call the daemon ran in the session's own sandbox failed: ask the user when a block it recorded is liftable.
    RunFailed {
        request: crate::agent::RunRequest,
        /// The last look: the kernel's record had its time.
        last: bool,
        reply: oneshot::Sender<crate::agent::Failed>,
    },
    /// A refusal the kernel recorded for this session's sandbox.
    Refusal(crate::daemon::Refusal),
    /// A connection the gate holds: decided by the session, asking the user when nothing else does.
    NetworkAsk {
        user: crate::launch::sandbox::network::User,
        to: crate::launch::sandbox::Destination,
        reply: oneshot::Sender<crate::launch::sandbox::network::Verdict>,
    },
    /// A connection the gate refused.
    GateRefused(crate::launch::sandbox::network::Refused),
    /// fnox's proxy URL, reported once by the helper that starts pi behind it: the gate forwards through it.
    GateUpstream {
        url: String,
    },
    /// A `[sandbox.network.connections]` entry the user saved from a network question (in any session) in `file`: a
    /// session whose configuration reads `file` lets every sandbox reach it from now on, without a restart.
    NetworkEntrySaved {
        target: crate::config::NetworkTarget,
        file: PathBuf,
    },
    /// Code in pi's process asks to widen its sandbox for one action (agent.sock `lift`).
    Lift {
        request: crate::agent::lift::LiftRequest,
        reply: oneshot::Sender<crate::agent::lift::LiftDecision>,
    },
    /// pi's `lifts` stream.
    Lifts(LiftsEvent),
    /// The queue extension's request (agent.sock `queue`): a message to hold, or the one to hand pi at a boundary.
    Queue {
        op: crate::agent::queue::QueueOp,
        reply: oneshot::Sender<crate::agent::queue::QueueResponse>,
    },
    /// A client's change to a queued message (`queue.*`, and `session.send` while one is being edited).
    QueueChange {
        command: QueueCommand,
        reply: oneshot::Sender<Result<QueueOutcome, queue::QueueError>>,
    },
}

/// What happens on pi's `lifts` stream.
#[derive(Debug)]
pub enum LiftsEvent {
    /// pi opened its stream: grants go to `out`; the session answers with the stream's number. `pi` is the stream's
    /// process, which the session token was accepted from: pi's own pid.
    Opened {
        out: mpsc::UnboundedSender<LiftsOut>,
        id: oneshot::Sender<u64>,
        pi: i32,
    },
    /// pi consumed grant `id`.
    Consumed { id: u64 },
    /// pi couldn't consume grant `id`, or the daemon couldn't issue it.
    Failed { id: u64, message: String },
    /// Stream `stream` closed.
    Closed { stream: u64 },
}

/// What the session sends on pi's `lifts` stream; the socket issues each grant's token for pi's process.
#[derive(Debug)]
pub enum LiftsOut {
    Grant {
        id: u64,
        lift: crate::launch::sandbox::grant::LiveLift,
        /// A process pi started was blocked: its MCP servers restart to inherit the grant.
        for_child: bool,
    },
    Revoke {
        id: u64,
    },
}

#[derive(Debug, Clone, Copy)]
pub enum StopReason {
    /// A client stopped it: `piton stop`, the apps, a worker's deletion.
    Requested,
    DaemonShutdown,
    /// The daemon restarts it on its file (a credential refresh): attached clients reconnect, and prompts sent while
    /// it stops are refused with [`RESTARTING`].
    Restart,
}

/// How a session's pi ended, as the session task tells the daemon.
#[derive(Debug, Clone, Copy)]
pub enum PiEnd {
    /// It was stopped, for this reason (the first stop's).
    Stopped(StopReason),
    /// It exited with no stop asked for: it quit, crashed, or was signalled from outside (macOS ending every process at
    /// a restart or logout).
    Exited,
}

impl PiEnd {
    /// What attached clients are told: a requested stop and an exit both end the session for them.
    pub fn client_reason(self) -> EndReason {
        match self {
            PiEnd::Stopped(StopReason::Requested) | PiEnd::Exited => EndReason::PiExited,
            PiEnd::Stopped(StopReason::DaemonShutdown) => EndReason::DaemonShutdown,
            PiEnd::Stopped(StopReason::Restart) => EndReason::Restart,
        }
    }
}

/// The refusal of a prompt sent to a session the daemon is restarting.
pub const RESTARTING: &str = "this session is restarting for new credentials; send again in a moment";

#[derive(Debug, Clone, Copy)]
pub struct StopOutcome {
    pub forced: bool,
}

/// What other tasks may read about a session without asking it.
#[derive(Debug, Clone)]
pub struct Shared {
    pub key: SessionKey,
    pub workspace: PathBuf,
    pub relation: crate::project::Relation,
    pub mode: LaunchMode,
    pub id: Option<String>,
    pub file: Option<String>,
    pub status: SessionStatus,
    /// Unix milliseconds of `status`'s last change, or the launch.
    pub active_at: u64,
    pub clients: usize,
    pub pid: Option<u32>,
    pub title: Option<String>,
}

impl Shared {
    pub fn info(&self) -> LiveInfo {
        LiveInfo {
            key: self.key,
            id: self.id.clone(),
            file: self.file.clone(),
            workspace: self.workspace.clone(),
            relation: self.relation.clone(),
            mode: self.mode,
            status: self.status,
            active_at: self.active_at,
            clients: self.clients,
            pid: self.pid,
            title: self.title.clone(),
        }
    }
}

#[derive(Clone)]
pub struct SessionHandle {
    pub key: SessionKey,
    pub tx: mpsc::UnboundedSender<SessionCmd>,
    pub shared: Arc<Mutex<Shared>>,
    /// The sandbox's tag, for a sandboxed session: the kernel's refusals carry it.
    pub tag: Option<String>,
    /// The session's view, decided at launch: what `facts` answers.
    pub facts: Arc<crate::agent::facts::Facts>,
    /// The credential proxy pi started behind, when it did: its rules name the secrets pi's requests get.
    pub proxy: Option<Arc<launch::fnox::Proxy>>,
}

impl SessionHandle {
    pub fn snapshot(&self) -> Shared {
        lock(&self.shared).clone()
    }

    pub async fn attach(&self, client: ClientId, tx: ClientTx) -> bool {
        let (done, wait) = oneshot::channel();
        if self.tx.send(SessionCmd::Attach { client, tx, done }).is_err() {
            return false;
        }
        wait.await.is_ok()
    }

    pub async fn detach(&self, client: ClientId) -> Vec<Outstanding> {
        let (done, wait) = oneshot::channel();
        if self.tx.send(SessionCmd::Detach { client, done }).is_err() {
            return Vec::new();
        }
        wait.await.unwrap_or_default()
    }

    pub async fn stop(&self, reason: StopReason) -> Option<StopOutcome> {
        let (done, wait) = oneshot::channel();
        self.tx
            .send(SessionCmd::Stop {
                reason,
                done: Some(done),
            })
            .ok()?;
        wait.await.ok()
    }
}

pub fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// What a running pi says about its conversation: the daemon keeps it in the session's record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Identity {
    pub file: Option<PathBuf>,
    pub name: Option<String>,
    /// Unix milliseconds of the conversation's newest message, once it has one.
    pub message_at: Option<u64>,
}

/// Called by a session task when it ends, and when its status changes.
pub struct Hooks {
    /// pi ended, and how: the daemon's shutdown leaves a kept session to resume at the next start.
    pub ended: Box<dyn Fn(SessionKey, PiEnd) + Send + Sync>,
    /// pi's session file or name changed (a kept session saves them).
    pub identity: Box<dyn Fn(SessionKey, Identity) + Send + Sync>,
    pub status_changed: Arc<Notify>,
    /// Wakes view connections to re-send the session list (they skip unchanged lists).
    pub list_changed: tokio::sync::broadcast::Sender<()>,
    /// A `[sandbox.network.connections]` entry was saved from a network question: the daemon tells every live session.
    pub network_entry_saved: Box<dyn Fn(crate::config::NetworkTarget, PathBuf) + Send + Sync>,
    /// pi published its provider's rate limits (`status:limits`): the daemon keeps the newest per account.
    pub limits: Box<dyn Fn(SessionKey, limits::Report) + Send + Sync>,
    /// The session's context facts may have changed (a watcher came, a run settled), or nobody watches any more
    /// (`watched: false`): the daemon reads them off the task, debounced, and hands them back (`ContextFacts`). It also
    /// says the provider the session uses now, for its limits.
    pub context_wanted: Box<dyn Fn(SessionKey, ContextWanted) + Send + Sync>,
}

/// What a session asks the daemon for its context.
#[derive(Debug, Clone)]
pub struct ContextWanted {
    /// Whether some app watches the session: live reads (tracker, forge) happen only then.
    pub watched: bool,
    /// The session's current model provider, for its limits.
    pub provider: Option<String>,
}

pub struct LaunchSpec {
    pub key: SessionKey,
    pub workspace: crate::project::Workspace,
    pub mode: LaunchMode,
    pub session: SessionArg,
    pub env: Env,
    /// Behind fnox: the one-time token the helper that becomes pi reports its start with, in the helper's own
    /// environment.
    pub launch_token: Option<String>,
    /// The sandbox, for sandboxed launches: `piton sandbox-exec` reads it from the environment and removes it before
    /// pi starts.
    pub policy: Option<launch::sandbox::Policy>,
    /// The session's view (runtime, kept grants, protected files, global tier, workspace): what `facts` answers and
    /// what a protected write is checked against.
    pub facts: crate::agent::facts::Facts,
    /// The credential proxy pi starts behind, when fnox is used for this workspace.
    pub proxy: Option<launch::fnox::Proxy>,
    /// What commands the user approves run with, for sandboxed launches.
    pub commands: Option<launch::sandbox::grant::CommandPolicies>,
    /// The source checkout and the workspace's checkout.
    pub source: PathBuf,
    pub checkout: PathBuf,
    /// The `[[sandbox.commands]]` the launch resolved.
    pub grants: Vec<crate::config::Listed<crate::config::CommandGrant>>,
    /// The configuration levels the launch read.
    pub levels: Vec<PathBuf>,
    /// What the session starts with a warning about.
    pub warnings: Vec<launch::LaunchWarning>,
    /// For a filtered network: pi's trusted hosts, and where the gate reaches hosts (`None`: behind fnox, reported once
    /// fnox runs).
    pub network: Option<NetworkSpec>,
    /// Whether pi loads the project's own resources (`--approve`), from the user's trust decision.
    pub project_trusted: bool,
    /// The pi package's parts pi loads.
    pub package: launch::package::PackageLoad,
    /// pi's initial session name (`--name`): the session's title.
    pub name: Option<String>,
    /// How the context panel names where it runs: host, or the sandbox's profile and presets.
    pub context_mode: context::Mode,
}

/// What a session with a filtered network starts its gate with.
pub struct NetworkSpec {
    pub catalog: crate::pi::catalog::Catalog,
    pub route: Option<crate::launch::sandbox::network::Route>,
    /// The `ssh` wrapper's folder, when the daemon made it.
    pub ssh: Option<PathBuf>,
}
