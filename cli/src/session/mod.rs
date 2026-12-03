//! One task per pi process. It owns pi's stdin and stdout, routes responses to the client that asked, broadcasts
//! events, keeps the replay state that neither `get_state` nor `get_entries` contains, and runs the stop sequence.

pub mod attachments;
mod commands;
mod draft;
mod lifecycle;
mod lifts;
mod live;
mod network;
mod notice;
mod prompts;
mod questions;
mod record;
mod replay;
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
    view::DEFAULT_WINDOW as DEFAULT_VIEW_WINDOW,
};
use self::{
    prompts::PromptQueue,
    questions::{
        Ended, PendingChange, PendingDelete, PendingLift, PendingRename, PendingWrite, Question, Questions, Showing,
        Unanswered,
    },
    replay::Replay,
    view::{Change, StateInput, View},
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

/// Where a watcher resumes from.
#[derive(Debug, Clone, Copy)]
pub enum WatchFrom {
    /// A snapshot of the newest `limit` items.
    Snapshot { limit: usize },
    /// The changes after `seq`, or a snapshot when they're no longer kept.
    Seq { seq: u64, limit: usize },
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
    GetState,
    /// The conversation, to (re)build the session view.
    GetEntries,
}

impl Internal {
    /// pi's name for the command, as in its responses.
    fn kind(&self) -> &'static str {
        match self {
            Internal::GetState => "get_state",
            Internal::GetEntries => "get_entries",
        }
    }

    fn rpc(&self, id: String) -> Value {
        match self {
            Internal::GetState | Internal::GetEntries => json!({"id": id, "type": self.kind()}),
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
    },
    Unwatch {
        watcher: ClientId,
    },
    History {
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
}

/// Called by a session task when it ends, and when its status changes.
pub struct Hooks {
    /// pi ended, and why: the daemon's shutdown leaves a kept session to resume at the next start.
    pub ended: Box<dyn Fn(SessionKey, EndReason) + Send + Sync>,
    /// pi's session file or name changed (a kept session saves them).
    pub identity: Box<dyn Fn(SessionKey, Identity) + Send + Sync>,
    pub status_changed: Arc<Notify>,
    /// Wakes view connections to re-send the session list (they skip unchanged lists).
    pub list_changed: tokio::sync::broadcast::Sender<()>,
    /// A `[sandbox.network.connections]` entry was saved from a network question: the daemon tells every live session.
    pub network_entry_saved: Box<dyn Fn(crate::config::NetworkTarget, PathBuf) + Send + Sync>,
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
}

/// What a session with a filtered network starts its gate with.
pub struct NetworkSpec {
    pub catalog: crate::pi::catalog::Catalog,
    pub route: Option<crate::launch::sandbox::network::Route>,
    /// The `ssh` wrapper's folder, when the daemon made it.
    pub ssh: Option<PathBuf>,
}

/// The gate of a session with a filtered network, deciding through the session's channel.
fn start_gate(spec: NetworkSpec, tx: &mpsc::UnboundedSender<SessionCmd>) -> Result<network::Network, LaunchError> {
    let asks = tx.clone();
    let decide: crate::launch::sandbox::network::Decide = Arc::new(move |user, to| {
        let asks = asks.clone();
        Box::pin(async move {
            let (reply, verdict) = oneshot::channel();
            let gone = crate::launch::sandbox::network::Verdict::Deny {
                reason: "Piton's sandbox refused it: the session ended".into(),
            };
            if asks.send(SessionCmd::NetworkAsk { user, to, reply }).is_err() {
                return gone;
            }
            verdict.await.unwrap_or(gone)
        })
    });
    let (refused_tx, mut refused_rx) = mpsc::unbounded_channel();
    let refusals = tx.clone();
    tokio::spawn(async move {
        while let Some(refused) = refused_rx.recv().await {
            if refusals.send(SessionCmd::GateRefused(refused)).is_err() {
                return;
            }
        }
    });
    let gate = crate::launch::sandbox::network::Gate::start(decide, spec.route, refused_tx).map_err(|source| {
        LaunchError::Spawn {
            program: "the network gate".into(),
            source,
        }
    })?;
    Ok(network::Network::new(gate, spec.catalog, spec.ssh))
}

pub fn spawn(config: Arc<DaemonConfig>, mut spec: LaunchSpec, hooks: Hooks) -> Result<SessionHandle, LaunchError> {
    let helper = launch::helper()?;
    let mut argv = launch::command_line(&config, &spec.session, spec.project_trusted, &spec.package);
    // The session's title names pi's session from its start, so naming can't half-fail apart from the launch.
    if let Some(name) = &spec.name {
        argv.extend(["--name".into(), name.clone()]);
    }
    let encoding = |e: serde_json::Error| LaunchError::Spawn {
        program: "launch environment".into(),
        source: std::io::Error::other(e),
    };
    let (tx, rx) = mpsc::unbounded_channel();
    // A filtered network's gate, with pi's own proxy user in its policy.
    let mut extra = Env::new();
    if let Some(token) = &spec.launch_token {
        extra.insert(crate::agent::LAUNCH_TOKEN_ENV.into(), token.clone());
    }
    let mut network = match spec.network.take() {
        Some(network) => Some(start_gate(network, &tx)?),
        None => None,
    };
    if let (Some(network), Some(policy)) = (&mut network, &mut spec.policy) {
        network.issue(network::PI_USER, policy);
    }
    if let Some(policy) = &spec.policy {
        extra.insert(
            launch::sandbox::POLICY_ENV.into(),
            serde_json::to_string(policy).map_err(encoding)?,
        );
    }
    let launch::Process { program, args, env } =
        launch::process(spec.mode, argv, &spec.env, spec.proxy.as_ref(), extra, &helper)?;
    // Argument values can contain provider credentials; only structural metadata belongs in persistent logs.
    crate::debug!(
        "session {}: launching {:?} with {} arguments",
        spec.key,
        spec.mode,
        args.len() + 1
    );
    let program = &program;
    let mut child = Command::new(program)
        .args(&args)
        .current_dir(&spec.workspace.path)
        .env_clear()
        .envs(&env)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .map_err(|source| LaunchError::Spawn {
            program: program.clone(),
            source,
        })?;

    let shared = Arc::new(Mutex::new(Shared {
        key: spec.key,
        relation: spec.workspace.relation.clone(),
        workspace: spec.workspace.path.clone(),
        mode: spec.mode,
        id: None,
        file: match &spec.session {
            SessionArg::New(_) => None,
            SessionArg::Resume(file, _) => Some(file.to_string_lossy().into_owned()),
        },
        status: SessionStatus::Idle,
        clients: 0,
        pid: child.id(),
        title: None,
    }));
    let handle = SessionHandle {
        key: spec.key,
        tx,
        shared: shared.clone(),
        tag: spec.policy.as_ref().map(|p| p.tag.clone()).filter(|t| !t.is_empty()),
        facts: Arc::new(spec.facts.clone()),
        proxy: spec.proxy.clone().map(Arc::new),
    };

    let stdin = child.stdin.take().expect("piped stdin");
    let stdout = child.stdout.take().expect("piped stdout");
    let stderr = child.stderr.take().expect("piped stderr");

    let (pi_tx, mut pi_rx) = mpsc::unbounded_channel::<String>();
    tokio::spawn(async move {
        let mut stdin = stdin;
        while let Some(line) = pi_rx.recv().await {
            if stdin.write_all(line.as_bytes()).await.is_err() || stdin.write_all(b"\n").await.is_err() {
                break;
            }
        }
        // Dropping stdin closes it: pi's orderly-shutdown signal.
    });

    let session_tag = spec.policy.as_ref().map(|p| p.tag.clone()).unwrap_or_default();
    let commands = spec.commands.map(|policies| commands::Commands {
        policies,
        shell: crate::agent::PiShell::read(&spec.env, &config.paths.home, &spec.workspace.path),
        env: spec.env.clone(),
        source: spec.source.clone(),
        checkout: spec.checkout.clone(),
        paths: config.paths.clone(),
        grants: spec.grants.clone(),
        levels: spec.levels.clone(),
        session_grants: HashMap::new(),
    });
    let task = SessionTask {
        config,
        identity: None,
        protected: spec.facts.protected,
        questions: Questions::default(),
        workers_allowed: std::collections::HashSet::new(),
        commands,
        calls: commands::Calls::new(&session_tag),
        process: commands::ProcessBlocks::default(),
        shared,
        hooks,
        pi_tx: Some(pi_tx),
        clients: BTreeMap::new(),
        pending: HashMap::new(),
        next_internal: 0,
        replay: Replay::default(),
        startup: Startup {
            warnings: spec.warnings,
            fnox: spec.proxy.as_ref().map(|_| launch::fnox::StartupLog::default()),
            announced: false,
        },
        stderr_tail: Vec::new(),
        writer: None,
        stopping: None,
        stop_waiters: Vec::new(),
        pgid: child.id().map(|pid| Pid::from_raw(pid as i32)),
        view: View::new(spec.key),
        watchers: BTreeMap::new(),
        sent: HashMap::new(),
        sent_order: VecDeque::new(),
        prompts: PromptQueue::default(),
        network,
        lifts: lifts::Lifts::default(),
        lifts_out: None,
        pi_pid: None,
        next_stream: 1,
    };
    tokio::spawn(task.run(
        child,
        rx,
        BufReader::new(stdout).lines(),
        BufReader::new(stderr).lines(),
    ));

    let _ = handle.tx.send(SessionCmd::Internal(Internal::GetState));
    // Builds the view from the saved conversation (empty for a new session).
    let _ = handle.tx.send(SessionCmd::Internal(Internal::GetEntries));
    Ok(handle)
}

/// A command pi hasn't answered yet, keyed by the id piton sent it with.
enum Pending {
    Client {
        client: ClientId,
        outstanding: Outstanding,
    },
    Internal(Internal),
    View {
        command: String,
        reply: ViewReply,
    },
    /// A native client's message; its replies wait in [`SessionTask::sent`].
    Send {
        command: String,
        message: String,
    },
}

/// A native client's message by its id. A client that lost its connection before the reply sends the message again
/// with the same id; it must reach pi only once.
enum Sent {
    /// Forwarded to pi, no response yet: every send of it gets pi's response.
    Waiting(Vec<ViewReply>),
    /// pi accepted it: a repeat gets the same reply. (A refused message is forgotten, so a repeat tries again.)
    Accepted(Value),
}

/// How many message ids a session remembers for repeats.
const SENT_KEPT: usize = 256;

enum StopPhase {
    /// stdin closed; SIGTERM at the deadline.
    Closing,
    /// SIGTERM sent; SIGKILL at the deadline.
    Terminating,
    Killed,
}

/// A stop in progress: why, where it is, and when it moves on.
struct Stopping {
    reason: StopReason,
    phase: StopPhase,
    deadline: Instant,
}

struct SessionTask {
    config: Arc<DaemonConfig>,
    /// pi's file and name as last reported to the daemon.
    identity: Option<Identity>,
    protected: crate::agent::Protected,
    /// Every question for the user: one showing, the rest waiting their turn (`questions.rs`).
    questions: Questions,
    /// Worker operations the user allowed for the rest of this session.
    workers_allowed: std::collections::HashSet<crate::agent::workers::WorkerOp>,
    /// What approved commands run with: sandboxed sessions only.
    commands: Option<commands::Commands>,
    /// The bash calls pi is running, and whose sandbox each tag is.
    calls: commands::Calls,
    /// The blocked processes' refusals offered already (an MCP server, an extension).
    process: commands::ProcessBlocks,
    shared: Arc<Mutex<Shared>>,
    hooks: Hooks,
    pi_tx: Option<mpsc::UnboundedSender<String>>,
    clients: BTreeMap<ClientId, ClientTx>,
    pending: HashMap<String, Pending>,
    next_internal: u64,
    replay: Replay,
    /// How this pi started: the launch's warnings and fnox's.
    startup: Startup,
    stderr_tail: Vec<String>,
    writer: Option<ClientId>,
    stopping: Option<Stopping>,
    stop_waiters: Vec<oneshot::Sender<StopOutcome>>,
    pgid: Option<Pid>,
    view: View,
    watchers: BTreeMap<ClientId, Watcher>,
    /// Native clients' messages by id, oldest first in `sent_order`.
    sent: HashMap<String, Sent>,
    sent_order: VecDeque<String>,
    /// pi gets one `prompt` at a time; see [`PromptQueue`].
    prompts: PromptQueue,
    /// A filtered network's gate and its questions: sandboxed sessions whose network isn't open.
    network: Option<network::Network>,
    /// What pi's live sandbox is widened for, and its stream.
    lifts: lifts::Lifts,
    /// pi's open `lifts` stream: where grants go, and its number (a closed stream ends only its own grants).
    lifts_out: Option<(u64, mpsc::UnboundedSender<LiftsOut>)>,
    /// pi's pid, from its stream: a refusal of another pid is a process pi started (an MCP server).
    pi_pid: Option<i32>,
    next_stream: u64,
}

struct Watcher {
    tx: WatchTx,
    limit: usize,
    /// Waiting for the rebuild to finish before getting a snapshot.
    awaiting_snapshot: bool,
}

const STDERR_TAIL: usize = 20;

/// How this pi started, for the user: the launch's warnings, the secrets fnox couldn't read (for a session behind the
/// proxy), and whether attached clients were told yet. fnox prints its warnings before it starts pi, so everything is
/// announced once pi's first record arrives.
#[derive(Default)]
struct Startup {
    warnings: Vec<launch::LaunchWarning>,
    fnox: Option<launch::fnox::StartupLog>,
    announced: bool,
}

impl Startup {
    /// The conversation's notice: the launch's warnings, then fnox's, one paragraph each.
    fn notice(&self) -> Option<String> {
        let lines: Vec<String> = self
            .warnings
            .iter()
            .map(ToString::to_string)
            .chain(self.fnox.as_ref().and_then(launch::fnox::StartupLog::notice))
            .collect();
        (!lines.is_empty()).then(|| lines.join("\n\n"))
    }
}

/// The id of the records the daemon sends about how pi started in pi's `extension_ui_request` format.
const STARTUP_UI_ID: &str = "piton:startup";

/// The sandbox a process block (not a running call's) came from, which decides the policy it's judged against.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BlockedSandbox {
    /// pi's own, or a process pi started (an MCP server): pi's policy, lifted live or by an entry.
    Pi,
    /// A command's: a call's background job that outlived it. The command policy; only an entry, never pi's token.
    Command,
}

/// The folders where host processes create sockets and files of their own: the temp roots and pi's `$TMPDIR`, as
/// written and real. No folder at or below them is offered from the block question.
fn shared_folders(env: &launch::Env) -> Vec<std::path::PathBuf> {
    let mut folders: Vec<std::path::PathBuf> = launch::sandbox::WRITE_ROOTS
        .iter()
        .map(std::path::PathBuf::from)
        .chain(["/tmp", "/var/folders"].map(std::path::PathBuf::from))
        .collect();
    if let Some(tmp) = env.get("TMPDIR").filter(|t| !t.is_empty()) {
        let tmp = std::path::PathBuf::from(tmp);
        folders.push(crate::agent::canonical_target(&tmp));
        folders.push(tmp);
    }
    folders
}

/// Where an entry saved from the block question goes, in the sandbox's terms.
/// A live lift's path with symlinks resolved, as Seatbelt matches: a file that doesn't exist yet keeps its name under
/// its folder's real path.
fn resolve_live(lift: &launch::sandbox::grant::LiveLift) -> launch::sandbox::grant::LiveLift {
    use launch::sandbox::grant::LiveLift;
    match lift {
        LiveLift::Read { path } => LiveLift::Read {
            path: crate::agent::canonical_target(path),
        },
        LiveLift::Write { path } => LiveLift::Write {
            path: crate::agent::canonical_target(path),
        },
        LiveLift::Service { .. } | LiveLift::Listen => lift.clone(),
    }
}

fn grant_scope(scope: crate::agent::block::PersistScope) -> launch::sandbox::grant::Scope {
    match scope {
        crate::agent::block::PersistScope::Project => launch::sandbox::grant::Scope::Project,
        crate::agent::block::PersistScope::Global => launch::sandbox::grant::Scope::Everywhere,
    }
}

/// The warning notification for an attached client (pi.nvim), when the startup notice has something.
fn startup_notify(startup: &Startup) -> Option<Arc<str>> {
    let message = startup.notice()?;
    let record = json!({
        "type": "extension_ui_request",
        "id": STARTUP_UI_ID,
        "method": "notify",
        "notifyType": "warning",
        "message": message,
    });
    Some(record.to_string().into())
}

impl SessionTask {
    async fn run(
        mut self,
        mut child: Child,
        mut rx: mpsc::UnboundedReceiver<SessionCmd>,
        mut stdout: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
        mut stderr: tokio::io::Lines<BufReader<tokio::process::ChildStderr>>,
    ) {
        let mut stdout_open = true;
        let mut stderr_open = true;
        loop {
            let stop_deadline = self.stopping.as_ref().map(|s| s.deadline);
            let question_deadline = self.questions.deadline();
            // A question waiting behind a dialog of pi's with a timeout shows when that dialog expires.
            let pi_dialog_expiry = match self.questions.is_waiting() {
                true => self.replay.pi_dialog_expiry(),
                false => None,
            };
            tokio::select! {
                line = stdout.next_line(), if stdout_open => match line {
                    Ok(Some(line)) => self.on_pi_line(line),
                    Ok(None) | Err(_) => stdout_open = false,
                },
                line = stderr.next_line(), if stderr_open => match line {
                    Ok(Some(line)) => {
                        if self.startup.fnox.as_mut().is_some_and(|log| log.read(&line)) {
                            self.on_unresolved_secrets();
                        }
                        self.stderr_tail.push(line);
                        if self.stderr_tail.len() > STDERR_TAIL {
                            self.stderr_tail.remove(0);
                        }
                    }
                    Ok(None) | Err(_) => stderr_open = false,
                },
                cmd = rx.recv() => match cmd {
                    Some(SessionCmd::Stop { reason, done }) => self.begin_stop(reason, done),
                    Some(cmd) => self.on_cmd(cmd),
                    // Every handle is gone: nothing can reach this session any more.
                    None => self.begin_stop(StopReason::Requested, None),
                },
                _ = child.wait(), if !stdout_open => break,
                _ = sleep_until(stop_deadline.unwrap_or_else(Instant::now)), if stop_deadline.is_some() => {
                    self.advance_stop();
                }
                _ = sleep_until(question_deadline.unwrap_or_else(Instant::now)), if question_deadline.is_some() => {
                    let ended = self.questions.expire(Instant::now());
                    self.after_ended(ended);
                }
                _ = sleep_until(pi_dialog_expiry.unwrap_or_else(Instant::now)), if pi_dialog_expiry.is_some() => {
                    self.ask_next();
                    self.sync_shared();
                    self.publish_view_state();
                }
            }
        }
        // Drain the rest of stderr for the report.
        while let Ok(Some(line)) = stderr.next_line().await {
            self.stderr_tail.push(line);
        }
        let keep = self.stderr_tail.len().saturating_sub(STDERR_TAIL);
        self.stderr_tail.drain(..keep);

        let forced = matches!(
            self.stopping,
            Some(Stopping {
                phase: StopPhase::Terminating | StopPhase::Killed,
                ..
            })
        );
        // The first stop's reason decides: a client requested it, the daemon is shutting down, or it restarts.
        let end_reason = match self.stopping.as_ref().map(|s| s.reason) {
            None | Some(StopReason::Requested) => EndReason::PiExited,
            Some(StopReason::DaemonShutdown) => EndReason::DaemonShutdown,
            Some(StopReason::Restart) => EndReason::Restart,
        };
        let stderr_lines = match end_reason {
            EndReason::PiExited => self.stderr_tail.clone(),
            EndReason::DaemonShutdown | EndReason::Restart => Vec::new(),
        };
        let end = Frame::Control(Arc::new(AttachControl::End {
            reason: end_reason,
            stderr: stderr_lines,
        }));
        for tx in self.clients.values() {
            let _ = tx.send(end.clone());
        }
        for waiter in self.stop_waiters.drain(..) {
            let _ = waiter.send(StopOutcome { forced });
        }
        let key = lock(&self.shared).key;
        let exit = match child.try_wait() {
            Ok(Some(status)) => status.to_string(),
            Ok(None) | Err(_) => "unknown status".into(),
        };
        let requested = match self.stopping {
            Some(_) => "stopped",
            None => "pi exited on its own",
        };
        crate::log!(
            "session {key}: ended ({requested}, {exit}{}), {} client(s) told {end_reason:?}",
            if forced { ", force-stopped" } else { "" },
            self.clients.len()
        );
        if self.stopping.is_none() || forced {
            // pi's stderr is forwarded to attached clients above, not persisted: extensions/providers may print secrets.
            crate::log!(
                "session {key}: {} stderr lines withheld from persistent logging",
                self.stderr_tail.len()
            );
        }
        (self.hooks.ended)(key, end_reason);
        self.hooks.status_changed.notify_one();
    }

    fn on_cmd(&mut self, cmd: SessionCmd) {
        match cmd {
            SessionCmd::Attach { client, tx, done } => {
                for line in self.replay.frames() {
                    let _ = tx.send(Frame::Record(line));
                }
                // A client that attaches after the announcement gets the notification too.
                if let Some(notify) = Some(&self.startup).filter(|s| s.announced).and_then(startup_notify) {
                    let _ = tx.send(Frame::Record(notify));
                }
                self.clients.insert(client, tx);
                self.sync_shared();
                let _ = done.send(());
            }
            SessionCmd::Detach { client, done } => {
                self.clients.remove(&client);
                let mut outstanding = Vec::new();
                self.pending.retain(|_, p| match p {
                    Pending::Client {
                        client: c,
                        outstanding: o,
                    } if *c == client => {
                        outstanding.push(o.clone());
                        false
                    }
                    // A view command's reply belongs to a watcher, not an rpc client.
                    Pending::Client { .. } | Pending::Internal(_) | Pending::View { .. } | Pending::Send { .. } => true,
                });
                if self.writer == Some(client) {
                    self.writer = None;
                }
                self.sync_shared();
                let _ = done.send(outstanding);
            }
            SessionCmd::FromClient { client, command } => self.handle_client_command(client, command),
            SessionCmd::Internal(command) => self.internal(command),
            SessionCmd::Watch { watcher, tx, from } => self.watch(watcher, tx, from),
            SessionCmd::Unwatch { watcher } => {
                self.watchers.remove(&watcher);
                self.sync_shared();
            }
            SessionCmd::History { before, limit, reply } => {
                let _ = reply.send(Ok(self.view.history(before, limit)));
            }
            SessionCmd::ToolOutput { call_id, reply } => {
                let _ = reply.send(
                    self.view
                        .tool_output(&call_id)
                        .cloned()
                        .ok_or_else(|| format!("no output for tool call {call_id}")),
                );
            }
            SessionCmd::Image { image, reply } => {
                let _ = reply.send(
                    self.view
                        .image(image)
                        .map(|i| serde_json::json!(i))
                        .ok_or_else(|| format!("no image {image}")),
                );
            }
            SessionCmd::View {
                watcher,
                command,
                reply,
            } => self.view_command(watcher, command, reply),
            SessionCmd::Protected(ask) => self.protected(ask),
            SessionCmd::WorkerQuestion { asked } => self.worker_question(asked),
            SessionCmd::Settle => self.settle(),
            SessionCmd::RunCommand { request, reply } => self.run_command(request, reply),
            SessionCmd::RunFailed { request, last, reply } => self.run_failed(request, last, reply),
            SessionCmd::Refusal(refusal) => self.on_refusal(refusal),
            SessionCmd::NetworkAsk { user, to, reply } => self.network_ask(user, to, reply),
            SessionCmd::GateRefused(refused) => self.gate_refused(refused),
            SessionCmd::GateUpstream { url } => self.gate_upstream(&url),
            SessionCmd::NetworkEntrySaved { target, file } => self.network_entry_saved(target, file),
            SessionCmd::Lift { request, reply } => self.lift(request, reply),
            SessionCmd::Lifts(event) => self.lifts_event(event),
            SessionCmd::Stop { .. } => unreachable!("handled in run"),
        }
    }

    /// A change to a protected file the agent asked for: refused unless the paths are this session's protected files
    /// (and, for a delete or rename, the entries are as it needs); otherwise asked of the user with a dialog every client
    /// shows. Every change asks.
    fn protected(&mut self, ask: crate::agent::ProtectedAsk) {
        use crate::agent::{ChangeOutcome, ProtectedAsk};
        match ask {
            ProtectedAsk::Write { request, reply } => self.protected_write(request, reply),
            ProtectedAsk::Delete { request, reply } => match crate::agent::check_delete(&self.protected, &request.path)
            {
                Ok(entry) => self.enqueue(Question::Protected(PendingChange::Delete(PendingDelete {
                    root: entry.root,
                    path: entry.path,
                    controls: entry.controls,
                    reply,
                }))),
                Err(reason) => {
                    let _ = reply.send(ChangeOutcome::Refused { reason });
                }
            },
            ProtectedAsk::Rename { request, reply } => {
                match crate::agent::check_rename(&self.protected, &request.from, &request.to) {
                    Ok((from, to)) => self.enqueue(Question::Protected(PendingChange::Rename(PendingRename {
                        from_root: from.root,
                        from: from.path,
                        from_controls: from.controls,
                        to_root: to.root,
                        to: to.path,
                        to_controls: to.controls,
                        reply,
                    }))),
                    Err(reason) => {
                        let _ = reply.send(ChangeOutcome::Refused { reason });
                    }
                }
            }
        }
    }

    fn protected_write(
        &mut self,
        request: crate::agent::WriteRequest,
        reply: oneshot::Sender<crate::agent::WriteOutcome>,
    ) {
        use crate::agent::WriteOutcome;
        // The path as the file system will resolve it: the existing parent's canonical path and the name.
        let path = crate::agent::canonical_target(&request.path);
        let Some(file) = self.protected.check(&path) else {
            let _ = reply.send(WriteOutcome::Refused {
                reason: format!(
                    "{} isn't a protected file of this session; write it with the write or edit tool",
                    request.path.display()
                ),
            });
            return;
        };
        self.enqueue(Question::Protected(PendingChange::Write(PendingWrite {
            root: file.root,
            path,
            controls: file.controls,
            content: request.content,
            reply,
        })));
    }

    /// A client's answer to a protected change's dialog.
    fn answer_protected(&mut self, change: PendingChange, deadline: Option<Instant>, answer: &Map<String, Value>) {
        match change {
            PendingChange::Write(write) => self.answer_protected_write(write, answer),
            PendingChange::Delete(delete) => self.answer_protected_delete(delete, deadline, answer),
            PendingChange::Rename(rename) => self.answer_protected_rename(rename, deadline, answer),
        }
    }

    /// Delete or not, and tell the agent; the first option asks again.
    fn answer_protected_delete(
        &mut self,
        pending: PendingDelete,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::{
            ChangeAnswer, ChangeOutcome, Removable, Removed, answer::Once, read_change_answer, remove_entry,
        };
        let key = lock(&self.shared).key;
        let outcome = match read_change_answer(answer) {
            None => return self.show(Question::Protected(PendingChange::Delete(pending)), deadline),
            Some(ChangeAnswer::Narrowest(Once(()))) => {
                match remove_entry(&pending.root, &pending.path, Removable::FileOrLink) {
                    Ok(Removed::Removed) => {
                        crate::log!("session {key}: protected delete of {} approved", pending.path.display());
                        ChangeOutcome::Done
                    }
                    Ok(Removed::Missing) => ChangeOutcome::Refused {
                        reason: format!("approved, but {} no longer exists", pending.path.display()),
                    },
                    Err(e) => ChangeOutcome::Refused {
                        reason: format!("approved, but can't delete {}: {e}", pending.path.display()),
                    },
                }
            }
            Some(ChangeAnswer::Deny(())) => {
                crate::log!("session {key}: protected delete of {} denied", pending.path.display());
                ChangeOutcome::Denied
            }
            Some(ChangeAnswer::Session(never) | ChangeAnswer::Always(never)) => match never {},
        };
        let _ = pending.reply.send(outcome);
    }

    /// Rename or not, and tell the agent; the first option asks again.
    fn answer_protected_rename(
        &mut self,
        pending: PendingRename,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::{ChangeAnswer, ChangeOutcome, answer::Once, read_change_answer, rename_entry};
        let key = lock(&self.shared).key;
        let outcome = match read_change_answer(answer) {
            None => return self.show(Question::Protected(PendingChange::Rename(pending)), deadline),
            Some(ChangeAnswer::Narrowest(Once(()))) => {
                match rename_entry(&pending.from_root, &pending.from, &pending.to_root, &pending.to) {
                    Ok(()) => {
                        crate::log!(
                            "session {key}: protected rename of {} to {} approved",
                            pending.from.display(),
                            pending.to.display()
                        );
                        ChangeOutcome::Done
                    }
                    Err(e) => ChangeOutcome::Refused {
                        reason: format!("approved, but can't rename {}: {e}", pending.from.display()),
                    },
                }
            }
            Some(ChangeAnswer::Deny(())) => {
                crate::log!("session {key}: protected rename of {} denied", pending.from.display());
                ChangeOutcome::Denied
            }
            Some(ChangeAnswer::Session(never) | ChangeAnswer::Always(never)) => match never {},
        };
        let _ = pending.reply.send(outcome);
    }

    /// A client's answer to a protected write's dialog: write or not, and tell the agent.
    fn answer_protected_write(&mut self, pending: PendingWrite, answer: &Map<String, Value>) {
        use crate::agent::{WriteAnswer, WriteApproval, WriteOutcome, answer::Once, read_write_answer, write_approved};
        let key = lock(&self.shared).key;
        let outcome = match read_write_answer(answer) {
            WriteAnswer::Narrowest(Once(WriteApproval { content, notes })) => {
                let modified = content.as_ref().is_some_and(|c| *c != pending.content);
                let content = content.unwrap_or(pending.content);
                match write_approved(&pending.root, &pending.path, &content) {
                    Ok(()) => {
                        crate::log!("session {key}: protected write to {} approved", pending.path.display());
                        WriteOutcome::Approved {
                            modified,
                            content,
                            notes,
                        }
                    }
                    Err(e) => WriteOutcome::Refused {
                        reason: format!("approved, but can't write {}: {e}", pending.path.display()),
                    },
                }
            }
            WriteAnswer::Deny(notes) => {
                crate::log!("session {key}: protected write to {} rejected", pending.path.display());
                WriteOutcome::Rejected { notes }
            }
            WriteAnswer::Session(never) | WriteAnswer::Always(never) => match never {},
        };
        let _ = pending.reply.send(outcome);
    }

    fn watch(&mut self, watcher: ClientId, tx: WatchTx, from: WatchFrom) {
        let limit = match from {
            WatchFrom::Snapshot { limit } | WatchFrom::Seq { limit, .. } => limit,
        };
        let resumed = match from {
            WatchFrom::Seq { seq, .. } if !self.view.reset_pending() => self.view.changes_since(seq),
            WatchFrom::Seq { .. } | WatchFrom::Snapshot { .. } => None,
        };
        let awaiting_snapshot = match resumed {
            Some(lines) => {
                for line in lines {
                    let _ = tx.send(line);
                }
                false
            }
            None if self.view.reset_pending() => {
                crate::log!(
                    "session {}: watcher {watcher} waits for the view rebuild to finish",
                    lock(&self.shared).key
                );
                true
            }
            None => {
                let _ = tx.send(self.view.snapshot(limit).to_string().into());
                false
            }
        };
        self.watchers.insert(
            watcher,
            Watcher {
                tx,
                limit,
                awaiting_snapshot,
            },
        );
        self.sync_shared();
    }

    fn send_waiting_snapshots(&mut self) {
        for w in self.watchers.values_mut().filter(|w| w.awaiting_snapshot) {
            let _ = w.tx.send(self.view.snapshot(w.limit).to_string().into());
            w.awaiting_snapshot = false;
        }
    }

    /// Sends committed view changes to every watcher that has its snapshot.
    fn broadcast(&mut self, changes: Vec<Change>) {
        for change in changes {
            let committed = self.view.commit(change);
            for w in self.watchers.values() {
                if !w.awaiting_snapshot {
                    let _ = w.tx.send(committed.line.clone());
                }
            }
            if committed.reset {
                // After a reset every watcher needs a new snapshot.
                for w in self.watchers.values_mut() {
                    let _ = w.tx.send(self.view.snapshot(w.limit).to_string().into());
                    w.awaiting_snapshot = false;
                }
            }
        }
    }

    fn publish_view_state(&mut self) {
        // The block question goes to `view` clients typed; its `rpc` rendering is for `piton attach` only.
        let block = self.questions.showing_block();
        let rpc_only = block.map(|(_, dialog)| dialog);
        let dialogs: Vec<Value> = self
            .replay
            .pending_dialogs()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .filter(|d| d.get("id").and_then(Value::as_str) != rpc_only || rpc_only.is_none())
            .collect();
        let questions: Vec<Value> = block.iter().map(|(q, _)| q.question.view()).collect();
        let input = {
            let shared = lock(&self.shared);
            StateInput {
                status: shared.status,
                workspace: shared.workspace.clone(),
                mode: shared.mode,
                session_id: shared.id.clone(),
                session_file: shared.file.clone(),
                dialogs,
                questions,
            }
        };
        if let Some(change) = self.view.publish_state(input) {
            lock(&self.shared).title = self.view.title();
            // The id, file, or title may have changed.
            let _ = self.hooks.list_changed.send(());
            self.broadcast(vec![change]);
        }
        self.report_identity();
    }

    /// A native client's command: steering commands make it the writer, like pi RPC from an rpc client.
    fn view_command(&mut self, watcher: ClientId, command: ViewCommand, reply: ViewReply) {
        let (rpc, pending) = match command {
            ViewCommand::Send {
                message,
                text,
                images,
                mode,
            } => {
                if self.restarting() {
                    let _ = reply.send(Err(RESTARTING.into()));
                    return;
                }
                match self.sent.get_mut(&message) {
                    Some(Sent::Waiting(replies)) => {
                        replies.push(reply);
                        return;
                    }
                    Some(Sent::Accepted(data)) => {
                        let _ = reply.send(Ok(data.clone()));
                        return;
                    }
                    None => {}
                }
                // pi decides whether a run is active: it starts a run when idle and applies `streamingBehavior` only
                // during one. The session's status can't decide it: it follows pi's events, which lag behind (a
                // message sent right after another would find the session still idle, and pi would refuse it).
                let behavior = match mode {
                    SendMode::Prompt | SendMode::FollowUp => "followUp",
                    SendMode::Steer => "steer",
                };
                let mut rpc = json!({"type": "prompt", "message": text, "streamingBehavior": behavior});
                if !images.is_empty() {
                    rpc["images"] = Value::Array(images);
                }
                self.remember_sent(message.clone(), Sent::Waiting(vec![reply]));
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::Send { command, message })
            }
            ViewCommand::Abort => {
                let rpc = json!({"type": "abort"});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::Rename { name } => {
                let rpc = json!({"type": "set_session_name", "name": name});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::Models => {
                let rpc = json!({"type": "get_available_models"});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::SetModel(model) => {
                let rpc = json!({"type": "set_model", "provider": model.provider, "modelId": model.id});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::SetThinking(level) => {
                let rpc = json!({"type": "set_thinking_level", "level": level.as_str()});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::Decide { question, answer } => {
                let result = self.decide(&question, &answer);
                let _ = reply.send(result.map(|()| json!({})));
                self.sync_shared();
                self.publish_view_state();
                return;
            }
            ViewCommand::Answer { request_id, answer } => {
                let mut response = match answer {
                    Value::Object(map) => map,
                    Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_) => {
                        let _ = reply.send(Err("answer must be an object".into()));
                        return;
                    }
                };
                response.insert("type".into(), json!("extension_ui_response"));
                response.insert("id".into(), json!(request_id));
                let answered = self.replay.has_dialog(&request_id);
                self.handle_client_command(watcher, response);
                let _ = reply.send(match answered {
                    true => Ok(json!({})),
                    false => Err("that question was already answered or expired".into()),
                });
                self.publish_view_state();
                return;
            }
        };
        let Value::Object(mut command) = rpc else { return };
        self.next_internal += 1;
        let id = format!("piton:v{watcher}:{}", self.next_internal);
        self.writer = Some(watcher);
        command.insert("id".into(), Value::String(id.clone()));
        self.pending.insert(id, pending);
        self.send_to_pi(&Value::Object(command));
    }

    fn remember_sent(&mut self, message: String, sent: Sent) {
        if self.sent.insert(message.clone(), sent).is_none() {
            self.sent_order.push_back(message);
        }
        while self.sent_order.len() > SENT_KEPT {
            if let Some(oldest) = self.sent_order.pop_front() {
                self.sent.remove(&oldest);
            }
        }
    }

    /// pi answered a native client's message: reply to every send of it, and remember an accepted one for repeats.
    fn answer_sent(&mut self, message: &str, result: Result<Value, String>) {
        let waiting = match self.sent.remove(message) {
            Some(Sent::Waiting(replies)) => replies,
            Some(Sent::Accepted(_)) | None => Vec::new(),
        };
        for reply in waiting {
            let _ = reply.send(result.clone());
        }
        match result {
            Ok(data) => {
                self.sent.insert(message.to_string(), Sent::Accepted(data));
            }
            Err(_) => self.sent_order.retain(|m| m != message),
        }
    }

    fn handle_client_command(&mut self, client: ClientId, mut command: Map<String, Value>) {
        let kind = command_type(&command);
        match kind.as_str() {
            "extension_ui_response" => {
                let id = command.get("id").and_then(Value::as_str).map(str::to_string);
                let Some(id) = id else { return };
                if !self.replay.answer_dialog(&id) {
                    // Already answered by another client, expired, or unknown: pi would ignore it.
                    return;
                }
                // The session's own questions: answered here, never sent to pi (which didn't ask).
                if let Some(showing) = self.questions.take_answered(&id) {
                    self.answer(showing, &command);
                    self.ask_next();
                    // The status first, then the state with it: the dialog closes in every client.
                    self.sync_shared();
                    self.publish_view_state();
                    return;
                }
                self.writer = Some(client);
                self.send_to_pi(&Value::Object(command));
                // pi's dialog closed: a question waiting for it may show now.
                self.ask_next();
                self.sync_shared();
                self.publish_view_state();
                return;
            }
            "prompt" | "steer" | "follow_up" | "bash" if self.restarting() => {
                // pi.nvim shows the error response; the prompt never reaches a pi that's stopping.
                if let Some(tx) = self.clients.get(&client) {
                    let mut response = json!({
                        "type": "response",
                        "command": kind,
                        "success": false,
                        "error": RESTARTING,
                    });
                    if let Some(id) = command.get("id") {
                        response["id"] = id.clone();
                    }
                    let _ = tx.send(Frame::Record(response.to_string().into()));
                }
                return;
            }
            "prompt" | "steer" | "follow_up" | "abort" | "bash" => self.writer = Some(client),
            _ => {}
        }
        self.next_internal += 1;
        let id = format!("piton:c{client}:{}", self.next_internal);
        let original_id = command.insert("id".into(), Value::String(id.clone()));
        self.pending.insert(
            id,
            Pending::Client {
                client,
                outstanding: Outstanding {
                    original_id,
                    command: kind,
                },
            },
        );
        self.send_to_pi(&Value::Object(command));
    }

    /// Writes a command to pi. A `prompt` waits until pi answered the one before it ([`PromptQueue`]).
    fn send_to_pi(&mut self, value: &Value) {
        let prompt_id = match (
            value.get("type").and_then(Value::as_str),
            value.get("id").and_then(Value::as_str),
        ) {
            (Some("prompt"), Some(id)) => Some(id.to_string()),
            (Some(_) | None, Some(_) | None) => None,
        };
        match prompt_id {
            Some(id) => {
                if let Some(prompt) = self.prompts.submit(id, value.clone()) {
                    self.write_to_pi(&prompt);
                }
            }
            None => self.write_to_pi(value),
        }
    }

    fn write_to_pi(&mut self, value: &Value) {
        if let Some(tx) = &self.pi_tx {
            let _ = tx.send(value.to_string());
        }
    }

    /// fnox named another secret it couldn't read: the conversation's notice and the status entry show the list.
    fn on_unresolved_secrets(&mut self) {
        let Some(status) = self.startup.fnox.as_ref().and_then(launch::fnox::StartupLog::status) else {
            return;
        };
        if let Some(notice) = self.startup.notice() {
            let changes = self.view.set_startup_notice(notice);
            self.broadcast(changes);
        }
        let record = json!({
            "type": "extension_ui_request",
            "id": STARTUP_UI_ID,
            "method": "setStatus",
            "statusKey": "piton-fnox",
            "statusText": status,
        });
        self.emit_record(record);
        // A warning read after pi's first record: tell the clients again, with the whole notice.
        if let Some(notify) = Some(&self.startup).filter(|s| s.announced).and_then(startup_notify) {
            for tx in self.clients.values() {
                let _ = tx.send(Frame::Record(notify.clone()));
            }
        }
    }

    /// pi is up, so fnox has printed its startup warnings: show the startup notice and tell the attached clients once.
    fn announce_startup(&mut self) {
        if self.startup.announced {
            return;
        }
        self.startup.announced = true;
        if !self.startup.warnings.is_empty()
            && let Some(notice) = self.startup.notice()
        {
            let changes = self.view.set_startup_notice(notice);
            self.broadcast(changes);
        }
        if let Some(notify) = startup_notify(&self.startup) {
            for tx in self.clients.values() {
                let _ = tx.send(Frame::Record(notify.clone()));
            }
        }
    }

    /// A record the daemon makes in pi's format: tracked for replay like pi's own, and sent to attached clients.
    fn emit_record(&mut self, record: Value) {
        let Value::Object(map) = record else { return };
        let kind = map.get("type").and_then(Value::as_str).unwrap_or_default().to_string();
        let line: Arc<str> = Value::Object(map.clone()).to_string().into();
        self.replay.track(&kind, &map, &line);
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(line.clone()));
        }
    }

    fn on_pi_line(&mut self, line: String) {
        self.announce_startup();
        let Ok(Value::Object(record)) = serde_json::from_str::<Value>(&line) else {
            return;
        };
        let kind = record
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if kind == "response" || kind == "bash_execution_update" {
            self.route_response(kind == "response", record);
            return;
        }
        let line: Arc<str> = line.into();
        for ended in self.calls.track(&kind, &record) {
            if let Some(network) = &mut self.network {
                network.forget(&ended);
            }
        }
        self.track(&kind, &record, &line);
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(line.clone()));
        }
        let changes = self.view.apply(&kind, &record);
        self.broadcast(changes);
        match kind.as_str() {
            // The name changed: the title follows, and a kept session saves it. The thinking level is the state's too.
            "session_info_changed" | "thinking_level_changed" => self.publish_view_state(),
            _ => {}
        }
        if kind == "compaction_end" && record.get("result").is_some() {
            // The conversation was rewritten: rebuild the view from entries.
            self.internal(Internal::GetEntries);
        }
        // A question whose dialog left with the run, or a dialog of pi's that closed, frees the slot.
        self.settle();
    }

    /// One of the session's questions as a dialog: to every client like a dialog of pi's, and kept for replay until
    /// it's answered, as the session's own (it never holds the slot against itself).
    fn show_dialog(&mut self, record: Value) {
        let Value::Object(map) = record else { return };
        let line: Arc<str> = Value::Object(map.clone()).to_string().into();
        self.replay
            .track_as("extension_ui_request", &map, &line, replay::Owner::Piton);
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(line.clone()));
        }
    }

    /// A question waits its turn, and shows at once when the slot is free.
    fn enqueue(&mut self, question: Question) {
        crate::log!(
            "session {}: asking a {} question",
            lock(&self.shared).key,
            question.kind()
        );
        self.questions.enqueue(question);
        self.ask_next();
        self.sync_shared();
        self.publish_view_state();
    }

    /// Shows the next question when the slot is free: nothing showing, and no dialog of pi's pending. Called after
    /// everything that can free it.
    fn ask_next(&mut self) {
        let pi_dialog = self.replay.pi_dialog_pending();
        while let Some((question, deadline)) =
            self.questions
                .next(pi_dialog, Instant::now(), self.config.approval_timeout)
        {
            let question = match question {
                // The user allowed this operation for the session while it waited: answered without asking.
                Question::Worker(asked) => match asked.operation() {
                    Some(op) if self.workers_allowed.contains(&op) => {
                        asked.approve_for_session();
                        continue;
                    }
                    Some(_) | None => Question::Worker(asked),
                },
                // The stream may have opened or closed since it was queued: decide liftability now.
                Question::Process(process) => Question::Process(self.refresh_live(process)),
                question @ (Question::Protected(_) | Question::Block(_) | Question::Network(_) | Question::Lift(_)) => {
                    question
                }
            };
            self.show(question, deadline);
            return;
        }
    }

    /// Shows `question` under a fresh dialog: from the queue, or again after an answer that decided nothing yet (its
    /// next stage, "Choose an answer below"), keeping the deadline it had.
    fn show(&mut self, question: Question, deadline: Option<Instant>) {
        self.next_internal += 1;
        let id = format!("piton:{}:{}", question.kind(), self.next_internal);
        let record = match &question {
            Question::Protected(PendingChange::Write(write)) => {
                // The file as it is now, so the diff is against what the write replaces.
                let before = std::fs::read_to_string(&write.path).ok();
                crate::agent::write_dialog(&id, &write.path, write.controls, before.as_deref(), &write.content)
            }
            Question::Protected(PendingChange::Delete(delete)) => crate::agent::delete_dialog(
                &id,
                &delete.path,
                delete.controls,
                crate::agent::Entry::at(&delete.path).as_ref(),
            ),
            Question::Protected(PendingChange::Rename(rename)) => {
                crate::agent::rename_dialog(&id, &rename.from, rename.from_controls, &rename.to, rename.to_controls)
            }
            Question::Block(block) => match block.stage {
                commands::Stage::Choice => crate::agent::question::rpc_dialog(&id, &block.question),
                commands::Stage::Pattern(target, scope) => {
                    crate::agent::question::rpc_pattern_dialog(&id, &block.question.command, target, scope)
                }
            },
            Question::Process(process) => crate::agent::block::process_dialog(
                &id,
                &process.process,
                &process.refusal,
                &process.live,
                process.offer.as_ref(),
            ),
            Question::Network(network) => {
                let who = match network.waiting.first() {
                    Some(first) => self.who(&first.user),
                    None => "A connection".to_string(),
                };
                crate::agent::block::network_dialog(&id, &who, &network.to.to_string())
            }
            Question::Worker(asked) => asked.dialog(&id),
            Question::Lift(lift) => crate::agent::lift::dialog(
                &id,
                &crate::agent::lift::LiftRequest {
                    targets: lift.targets.clone(),
                    reason: lift.reason.clone(),
                },
            ),
        };
        self.questions.show(question, id, deadline);
        self.show_dialog(record);
    }

    /// A client answered the showing question's dialog: its kind reads the answer.
    fn answer(&mut self, showing: Showing, answer: &Map<String, Value>) {
        let Showing { question, deadline, .. } = showing;
        match question {
            Question::Protected(change) => self.answer_protected(change, deadline, answer),
            Question::Block(block) => self.answer_question(block, deadline, answer),
            Question::Process(process) => self.answer_process(process, answer),
            Question::Network(network) => self.answer_network(network, deadline, answer),
            Question::Worker(asked) => self.answer_worker_question(asked, deadline, answer),
            Question::Lift(lift) => self.answer_lift(lift, deadline, answer),
        }
    }

    /// Drops questions whose asker stopped waiting, and ends the showing one when it can't be answered any more; then
    /// the next shows.
    fn settle(&mut self) {
        let replay = &self.replay;
        let ended = self.questions.settle(|dialog| replay.has_dialog(dialog));
        self.after_ended(ended);
    }

    /// A question ended unanswered (its kind told its asker): its dialog closes in every client, and the next shows.
    fn after_ended(&mut self, ended: Option<Ended>) {
        if let Some(Ended { dialog, kind, why }) = ended {
            let key = lock(&self.shared).key;
            match why {
                Unanswered::RunEnded => crate::log!("session {key}: a {kind} question ended with the run"),
                Unanswered::TimedOut => {
                    crate::log!("session {key}: a {kind} question timed out");
                    self.replay.answer_dialog(&dialog);
                }
                Unanswered::AskerLeft => {
                    crate::log!("session {key}: a {kind} question was withdrawn");
                    self.replay.answer_dialog(&dialog);
                }
            }
        }
        self.ask_next();
        self.sync_shared();
        self.publish_view_state();
    }

    /// A run the agent or pi's process asks the daemon for: a bash call is refused unless it's a sandboxed session's
    /// running call; anything a per-command grant matches runs with it; a rerun, or a widened or host run from pi's
    /// process, is asked of the user.
    fn run_command(&mut self, request: crate::agent::RunRequest, reply: oneshot::Sender<crate::agent::RunDecision>) {
        use crate::agent::RunDecision;
        let key = lock(&self.shared).key;
        let Some(commands) = &self.commands else {
            let _ = reply.send(RunDecision::NotRun {
                reason: "only a sandboxed session runs commands through the daemon".into(),
            });
            return;
        };
        match commands.decide(&mut self.calls, &request) {
            commands::First::Decided(decision) => {
                match &decision {
                    // Every call runs here; only a widened or host one is worth a line in the daemon log.
                    RunDecision::Run(approved) => match &approved.runtime {
                        crate::agent::Runtime::Session(_) => {}
                        crate::agent::Runtime::Widened { .. } => {
                            crate::log!("session {key}: running a command with its per-command grant");
                        }
                        crate::agent::Runtime::Host { .. } => {
                            crate::log!("session {key}: running a command on the host by its per-command entry");
                        }
                    },
                    RunDecision::NotRun { reason } => crate::log!("session {key}: command request refused: {reason}"),
                }
                let decision = self.with_gate_user(decision);
                let _ = reply.send(decision);
            }
            commands::First::Ask {
                refusals,
                tag,
                note,
                widen,
            } => {
                let reason = request.reason.clone();
                let asker = match &request.origin {
                    crate::agent::run::Origin::Pi { .. } => crate::agent::question::Asker::Pi { reason },
                    crate::agent::run::Origin::BashCall { .. } | crate::agent::run::Origin::Typed { .. } => {
                        crate::agent::question::Asker::Agent { reason }
                    }
                };
                self.next_internal += 1;
                let question = commands.question(
                    format!("piton:question:{}", self.next_internal),
                    &request,
                    asker,
                    refusals,
                    note,
                    &widen,
                );
                crate::log!("session {key}: asking to run a command outside the sandbox");
                self.ask_question(question, request, tag, widen, reply);
            }
        }
    }

    /// The block question waits its turn: `rpc` clients get it as pi's dialog, kept for replay until answered; `view`
    /// clients get the typed question in the state instead.
    fn ask_question(
        &mut self,
        question: crate::agent::question::Question,
        request: crate::agent::RunRequest,
        tag: String,
        widen: commands::Widen,
        reply: oneshot::Sender<crate::agent::RunDecision>,
    ) {
        self.enqueue(Question::Block(Box::new(commands::PendingQuestion {
            question,
            stage: commands::Stage::Choice,
            request,
            tag,
            widen,
            reply,
        })));
    }

    /// A call that failed in the session's own sandbox: asked about when a block recorded for it is one an approved
    /// rerun lifts, otherwise reported to the agent with its blocks.
    fn run_failed(
        &mut self,
        request: crate::agent::RunRequest,
        last: bool,
        reply: oneshot::Sender<crate::agent::Failed>,
    ) {
        use crate::agent::Failed;
        let key = lock(&self.shared).key;
        let Some(commands) = &self.commands else {
            let _ = reply.send(Failed::Report {
                blocks: Vec::new(),
                note: None,
            });
            return;
        };
        match commands.after_failure(&mut self.calls, &request, last) {
            commands::AfterFailure::Wait => {
                let _ = reply.send(Failed::Wait);
            }
            commands::AfterFailure::Report { blocks, note } => {
                if !blocks.is_empty() {
                    crate::log!(
                        "session {key}: a command failed on blocks not asked about: {}",
                        blocks.join("; ")
                    );
                }
                let _ = reply.send(Failed::Report { blocks, note });
            }
            commands::AfterFailure::Ask {
                blocks,
                refusals,
                tag,
                note,
            } => {
                self.next_internal += 1;
                let question = commands.question(
                    format!("piton:question:{}", self.next_internal),
                    &request,
                    crate::agent::question::Asker::Piton,
                    refusals,
                    note,
                    &commands::Widen::All,
                );
                crate::log!(
                    "session {key}: a command failed on a block; asking to run it again: {}",
                    blocks.join("; ")
                );
                let (decided, decision) = oneshot::channel();
                self.ask_question(question, request, tag, commands::Widen::All, decided);
                let _ = reply.send(Failed::Asked { blocks, decision });
            }
        }
    }

    /// An `rpc` client's answer to the block question's dialog: show it again, switch the runtime, ask for the
    /// pattern, or decide.
    fn answer_question(
        &mut self,
        pending: Box<commands::PendingQuestion>,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        let next = commands::rpc_answer(pending.stage, &pending.question, answer);
        let mut pending = pending;
        match next {
            commands::Next::Decided(answer) => return self.decide_question(*pending, answer),
            commands::Next::AskAgain => pending.stage = commands::Stage::Choice,
            commands::Next::Switch => {
                pending.question = pending.question.switched();
                pending.stage = commands::Stage::Choice;
            }
            commands::Next::AskPattern(target, scope) => pending.stage = commands::Stage::Pattern(target, scope),
        }
        self.show(Question::Block(pending), deadline);
    }

    /// A `view` client's typed answer to the block question (`session.decide`).
    fn decide(&mut self, question: &str, answer: &Value) -> Result<(), String> {
        let gone = || "that question was already answered or expired".to_string();
        match self.questions.showing_block() {
            Some((block, _)) if block.question.id == question => {}
            Some(_) | None => return Err(gone()),
        }
        let answer = crate::agent::question::parse_decision(answer)?;
        let (pending, dialog) = self.questions.take_decided(question).ok_or_else(gone)?;
        // The `rpc` rendering's dialog closes in every attached client.
        self.replay.answer_dialog(&dialog);
        self.decide_question(*pending, answer);
        self.ask_next();
        Ok(())
    }

    /// The user's decision, from either rendering: save the entry when asked, then run or refuse.
    fn decide_question(&mut self, pending: commands::PendingQuestion, answer: crate::agent::question::Answer) {
        use crate::agent::{
            RunDecision,
            question::{Answer, Target},
        };
        let key = lock(&self.shared).key;
        let where_ = |target: Target| match target {
            Target::Sandbox => "in the sandbox",
            Target::Host => "on the host",
        };
        let decision = match answer {
            Answer::Deny(()) => {
                crate::log!("session {key}: the user denied running a command outside the sandbox");
                // The agent mustn't ask again in this run for what the user just declined.
                match &pending.request.origin {
                    crate::agent::run::Origin::BashCall { call_id, .. } => self.calls.decline(call_id),
                    crate::agent::run::Origin::Typed { .. } | crate::agent::run::Origin::Pi { .. } => {}
                }
                RunDecision::NotRun {
                    reason: "the user declined to run it outside the sandbox; don't ask again for this command".into(),
                }
            }
            Answer::Narrowest(crate::agent::answer::Once(target)) => match &self.commands {
                Some(commands) => {
                    crate::log!("session {key}: the user approved running a command {}", where_(target));
                    RunDecision::Run(Box::new(commands.approved_rerun(
                        &pending.request,
                        &pending.tag,
                        target,
                        &pending.widen,
                    )))
                }
                None => return,
            },
            Answer::Session(target) => match &mut self.commands {
                Some(commands) => {
                    crate::log!(
                        "session {key}: the user approved running a command {} for this session",
                        where_(target)
                    );
                    commands.allow_for_session(&pending.question.command, &pending.widen, target);
                    RunDecision::Run(Box::new(commands.approved_rerun(
                        &pending.request,
                        &pending.tag,
                        target,
                        &pending.widen,
                    )))
                }
                None => return,
            },
            Answer::Always(always) => match &mut self.commands {
                Some(commands) => {
                    let target = always.target;
                    let shown = always.pattern.pattern().to_string();
                    let note = match commands.persist(always, &pending.widen) {
                        Ok(path) => format!(" (saved `bash({shown})` in {}; new sessions use it)", path.display()),
                        Err(e) => format!(" (couldn't save the entry for `{shown}`: {e})"),
                    };
                    // The session read its saved entries at launch: the exact command stays approved until it ends.
                    commands.allow_for_session(&pending.question.command, &pending.widen, target);
                    crate::log!(
                        "session {key}: the user approved running a command {}{note}",
                        where_(target)
                    );
                    RunDecision::Run(Box::new(commands.approved_rerun(
                        &pending.request,
                        &pending.tag,
                        target,
                        &pending.widen,
                    )))
                }
                None => return,
            },
        };
        let decision = self.with_gate_user(decision);
        let _ = pending.reply.send(decision);
    }

    /// A command run in a sandbox with a filtered network gets the gate as its own proxy user, named by its tag, so the
    /// gate decides its connections under its policy and the question names its command. Forgotten when its call ends.
    fn with_gate_user(&mut self, decision: crate::agent::RunDecision) -> crate::agent::RunDecision {
        use crate::agent::{RunDecision, Runtime};
        let Some(network) = &mut self.network else {
            return decision;
        };
        match decision {
            RunDecision::Run(mut approved) => {
                match &mut approved.runtime {
                    Runtime::Session(policy) | Runtime::Widened { policy, .. } => {
                        let user = policy.tag.clone();
                        network.issue(&user, policy);
                    }
                    Runtime::Host { .. } => {}
                }
                RunDecision::Run(approved)
            }
            not_run @ RunDecision::NotRun { .. } => not_run,
        }
    }

    /// A connection the gate holds: allowed or refused at once when the sandbox's entries, pi's hosts, or the session's
    /// answers decide it; otherwise it waits for the user, joining the question about the same destination when one is
    /// showing or waiting.
    fn network_ask(
        &mut self,
        user: crate::launch::sandbox::network::User,
        to: crate::launch::sandbox::Destination,
        reply: oneshot::Sender<crate::launch::sandbox::network::Verdict>,
    ) {
        let Some(network) = &mut self.network else {
            let _ = reply.send(network::refused(&to, "this session has no gate"));
            return;
        };
        let Some(waiting) = network.decide(user, to, reply) else {
            return;
        };
        self.enqueue(Question::Network(network::NetworkQuestion::new(waiting)));
    }

    /// Who a proxy user is, as the network question names it: pi, or the call's command.
    fn who(&self, user: &crate::launch::sandbox::network::User) -> String {
        match self.calls.owner(&user.0) {
            commands::TagOwner::Call(id) => self
                .calls
                .command_of(&id)
                .map_or_else(|| "A command".to_string(), |c| format!("`{c}`")),
            commands::TagOwner::PiRun => "A run from pi's process (an extension or a workflow tool)".to_string(),
            commands::TagOwner::Session
            | commands::TagOwner::GoneCall
            | commands::TagOwner::Typed
            | commands::TagOwner::Other => "pi (an MCP server, an extension, or pi itself)".to_string(),
        }
    }

    /// The user's answer to a network question.
    fn answer_network(
        &mut self,
        question: network::NetworkQuestion,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::block::NetworkAnswer;
        let key = lock(&self.shared).key;
        let to = question.to.clone();
        let Some(network) = &mut self.network else {
            question.settle(&network::refused(&to, "this session has no gate"));
            return;
        };
        let verdict = match crate::agent::block::read_network_answer(answer) {
            NetworkAnswer::AskAgain => {
                // Shown again: the connections keep waiting under a new dialog.
                self.show(Question::Network(question), deadline);
                return;
            }
            NetworkAnswer::Session => {
                crate::log!("session {key}: the user allowed {to} for this session");
                network.allow_for_session(to.clone());
                crate::launch::sandbox::network::Verdict::Allow { literal: false }
            }
            NetworkAnswer::Persist(scope) => {
                let entry = crate::config::NetworkTarget::Host {
                    host: to.host.clone(),
                    port: Some(to.port),
                };
                let saved = self
                    .commands
                    .as_ref()
                    .map(|c| c.persist_lift(scope, &crate::launch::sandbox::grant::Lift::Network(entry.clone())));
                match saved {
                    Some(Ok(file)) => {
                        crate::log!(
                            "session {key}: saved `{}` in {}",
                            crate::launch::sandbox::grant::Lift::Network(entry.clone()).entry(),
                            file.display()
                        );
                        // Every live session that reads this file takes it (this one included), and new calls inherit it.
                        (self.hooks.network_entry_saved)(entry, file);
                        crate::launch::sandbox::network::Verdict::Allow { literal: false }
                    }
                    Some(Err(e)) => {
                        crate::log!("session {key}: couldn't save the entry: {e}");
                        self.show_notice(format!(
                            "Couldn't save the sandbox entry: {e}; allowed for this session"
                        ));
                        if let Some(network) = &mut self.network {
                            network.allow_for_session(to.clone());
                        }
                        crate::launch::sandbox::network::Verdict::Allow { literal: false }
                    }
                    None => network::refused(&to, "no configuration to save to"),
                }
            }
            NetworkAnswer::NotNow => network::refused(&to, "the user didn't allow it"),
        };
        question.settle(&verdict);
    }

    /// A connection the gate refused: recorded for the call that made it (its block list shows it), else logged.
    fn gate_refused(&mut self, refused: crate::launch::sandbox::network::Refused) {
        let key = lock(&self.shared).key;
        crate::log!("session {key}: the gate refused {} ({})", refused.to, refused.user.0);
        if let commands::TagOwner::Call(id) = self.calls.owner(&refused.user.0) {
            self.calls.note(
                &id,
                commands::CallRefusal {
                    process: commands::GATE_PROCESS.into(),
                    operation: "network-outbound".into(),
                    target: refused.to.to_string(),
                },
            );
        }
    }

    /// A connection entry saved from a network question: when this session's configuration reads `file`, every sandbox
    /// it has and every call it starts from now on reaches the destination, as after a restart.
    fn network_entry_saved(&mut self, target: crate::config::NetworkTarget, file: PathBuf) {
        let Some(network) = &mut self.network else { return };
        let Some(commands) = &mut self.commands else { return };
        if !commands.reads(&file) {
            return;
        }
        let source = crate::launch::sandbox::Source::Config {
            key: format!("sandbox.network.connections.\"{target}\""),
            from: crate::launch::sandbox::Provenance::File { path: file },
        };
        network.add_entry(target.clone(), source.clone());
        commands.add_network_entry(target, source);
        crate::log!("session {}: took a saved connection entry", lock(&self.shared).key);
    }

    /// fnox's proxy URL: the gate forwards every allowed connection through it from now on.
    fn gate_upstream(&mut self, url: &str) {
        let key = lock(&self.shared).key;
        match (&self.network, crate::launch::sandbox::network::parse_upstream(url)) {
            (Some(network), Some(route)) => {
                network.gate.set_route(route);
                crate::log!("session {key}: the gate forwards through fnox's proxy");
            }
            (Some(_), None) => crate::log!("session {key}: fnox's proxy URL isn't one the gate can use"),
            (None, _) => {}
        }
    }

    /// A refusal the kernel recorded for this session: kept for the bash call it belongs to, or, for a process that
    /// isn't one, asked about: lifted in pi's running sandbox, or saved as the entry that lifts it, or reported when
    /// neither can.
    fn on_refusal(&mut self, refusal: crate::daemon::Refusal) {
        use crate::{
            agent::block::{Live, NoLive},
            launch::sandbox::grant::{self, Refused, Scope},
        };
        let summary = refusal.summary();
        // A call's sandbox: kept for that call, shown when it's asked to run again. A typed command: the user saw it fail
        // and it's never rerun. A run from pi's process: its caller reads the exit and output. pi's own sandbox: lifted
        // live. A call's background job outliving it: it can't take pi's token, so only an entry.
        let blocked = match self.calls.owner(&refusal.tag) {
            commands::TagOwner::Call(id) => {
                self.calls.note(&id, commands::CallRefusal::from(&refusal));
                return;
            }
            commands::TagOwner::Typed | commands::TagOwner::PiRun | commands::TagOwner::Other => return,
            commands::TagOwner::Session => BlockedSandbox::Pi,
            commands::TagOwner::GoneCall => BlockedSandbox::Command,
        };
        let Some(commands) = &self.commands else { return };
        let key = lock(&self.shared).key;
        if !self
            .process
            .first(&refusal.process, &refusal.operation, &refusal.target)
        {
            return;
        }
        // A refusal programs hit and recover from: logged, never a notice or a question.
        if grant::incidental(&refusal.operation, &refusal.target) {
            crate::log!("session {key}: {} was blocked: {summary} (incidental)", refusal.process);
            return;
        }
        if let Some(silenced) = crate::launch::sandbox::silenced(
            &commands.policies.silence,
            &refusal.process,
            &refusal.operation,
            &refusal.target,
        ) {
            crate::log!(
                "session {key}: {} was blocked: {summary} (silenced by {}, {})",
                refusal.process,
                silenced.describe(),
                silenced.source
            );
            return;
        }
        let projects = [commands.source.as_path(), commands.checkout.as_path()];
        let shared = shared_folders(&commands.env);
        // pi's sandbox is judged by pi's policy; a command's (a call's background job) by the command policy, which keeps
        // pi's credentials closed whatever an entry opens.
        let judged = match blocked {
            BlockedSandbox::Pi => &commands.policies.launch,
            BlockedSandbox::Command => &commands.policies.session,
        };
        let widened = |lift: &grant::Lift, scope: Scope| {
            let file = commands
                .scope_file(match scope {
                    Scope::Project => crate::agent::block::PersistScope::Project,
                    Scope::Everywhere => crate::agent::block::PersistScope::Global,
                })
                .ok_or_else(|| "no file for that scope".to_string())?;
            match blocked {
                BlockedSandbox::Pi => commands.policies.resolver.with(&lift.entries(), &file),
                BlockedSandbox::Command => commands.policies.widened_command(&lift.entries(), &file),
            }
        };
        let refused = Refused {
            operation: &refusal.operation,
            target: &refusal.target,
            pid: refusal.pid,
        };
        let bounds = grant::Bounds {
            projects: &projects,
            home: &commands.paths.home,
            shared: &shared,
            credentials: commands.policies.credentials,
        };
        let decided = grant::lift_for(judged, refused, &bounds, widened);
        // What a token opens in pi's own sandbox, checked against every covering deny.
        let live = match (blocked, self.lifts.stream()) {
            (BlockedSandbox::Command, _) => Live::No(NoLive::OtherProcess),
            (BlockedSandbox::Pi, lifts::Stream::Closed) => Live::No(NoLive::NoStream),
            (BlockedSandbox::Pi, lifts::Stream::Open) => {
                match grant::live_lift(&commands.policies.launch, refused, &bounds) {
                    Ok(lift) => Live::Lift(lift),
                    Err(why) => Live::No(NoLive::Refused(why.to_string())),
                }
            }
        };
        let process = &refusal.process;
        let question = |offer: Option<grant::Offer>, live: Live| commands::ProcessQuestion {
            process: process.clone(),
            operation: refusal.operation.clone(),
            target: refusal.target.clone(),
            pid: refusal.pid,
            refusal: summary.clone(),
            live,
            offer,
        };
        let notice = match (decided, live) {
            // An entry the user wrote decides it: only logged.
            (Err(grant::NoLift::Decided(grant::DeniedBy::UserDeny)), _) => {
                crate::log!("session {key}: {process} was blocked: {summary} (your own [sandbox] entry)");
                return;
            }
            // A credential read is a probe programs recover from: a notice, as for bash calls, never a question.
            (
                Err(why @ grant::NoLift::Decided(grant::DeniedBy::Credential(crate::launch::sandbox::Access::Read))),
                _,
            ) => notice::notice(
                &notice::Blocked {
                    process,
                    operation: &refusal.operation,
                    target: &refusal.target,
                    summary: &summary,
                },
                &why,
                &notice::Context {
                    home: &commands.paths.home,
                    claude: notice::ClaudeSignIn::of(commands.policies.claude_login),
                },
            ),
            (Ok(offer), live) => {
                crate::log!("session {key}: {process} was blocked: {summary}");
                let question = question(Some(offer), live);
                self.enqueue(Question::Process(question));
                return;
            }
            // No saved form (Git's control files, the keychain with fnox off), but pi's sandbox can be widened now.
            (Err(_), live @ Live::Lift(_)) => {
                crate::log!("session {key}: {process} was blocked: {summary} (liftable while it runs)");
                let question = question(None, live);
                self.enqueue(Question::Process(question));
                return;
            }
            (Err(why), Live::No(_)) => notice::notice(
                &notice::Blocked {
                    process,
                    operation: &refusal.operation,
                    target: &refusal.target,
                    summary: &summary,
                },
                &why,
                &notice::Context {
                    home: &commands.paths.home,
                    claude: notice::ClaudeSignIn::of(commands.policies.claude_login),
                },
            ),
        };
        crate::log!("session {key}: {notice}");
        self.show_notice(notice);
    }

    /// A warning in the session view (the apps) and as a notification to attached clients (pi.nvim).
    fn show_notice(&mut self, text: String) {
        let changes = self.view.add_notice(text.clone());
        self.broadcast(changes);
        self.next_internal += 1;
        let record: Arc<str> = json!({
            "type": "extension_ui_request",
            "id": format!("piton:notice:{}", self.next_internal),
            "method": "notify",
            "notifyType": "warning",
            "message": text,
        })
        .to_string()
        .into();
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(record.clone()));
        }
    }

    /// A queued question's live answer, as of now: a question queued without a stream gets one once pi's opened, and
    /// loses it when it closed.
    fn refresh_live(&self, mut question: commands::ProcessQuestion) -> commands::ProcessQuestion {
        use crate::agent::block::{Live, NoLive};
        question.live = match (&question.live, self.lifts.stream()) {
            (Live::No(NoLive::OtherProcess | NoLive::Refused(_)), _) => question.live,
            (Live::Lift(_), lifts::Stream::Closed) => Live::No(NoLive::NoStream),
            (Live::Lift(_), lifts::Stream::Open) | (Live::No(NoLive::NoStream), lifts::Stream::Closed) => question.live,
            (Live::No(NoLive::NoStream), lifts::Stream::Open) => {
                let Some(commands) = &self.commands else {
                    return question;
                };
                let projects = [commands.source.as_path(), commands.checkout.as_path()];
                let shared = shared_folders(&commands.env);
                let bounds = crate::launch::sandbox::grant::Bounds {
                    projects: &projects,
                    home: &commands.paths.home,
                    shared: &shared,
                    credentials: commands.policies.credentials,
                };
                let refused = crate::launch::sandbox::grant::Refused {
                    operation: &question.operation,
                    target: &question.target,
                    pid: question.pid,
                };
                match crate::launch::sandbox::grant::live_lift(&commands.policies.launch, refused, &bounds) {
                    Ok(lift) => Live::Lift(lift),
                    Err(why) => Live::No(NoLive::Refused(why.to_string())),
                }
            }
        };
        question
    }

    /// The user's answer to a process question: lift it in pi's running sandbox until the run settles or for the
    /// session, save the entry (and lift it now), or leave it.
    fn answer_process(&mut self, question: commands::ProcessQuestion, answer: &Map<String, Value>) {
        use crate::agent::{
            answer::{Answer, UntilSettled},
            block::Live,
        };
        let key = lock(&self.shared).key;
        // pi's own process takes the grant at once; another (an MCP server pi started) once it's started again.
        let who = match self.pi_pid {
            Some(pi) if pi == question.pid => lifts::Who::Pi,
            Some(_) | None => lifts::Who::Child,
        };
        let block = || lifts::Block {
            process: question.process.clone(),
            operation: question.operation.clone(),
            target: question.target.clone(),
            who,
        };
        let answer = crate::agent::block::read_process_answer(answer, &question.live, question.offer.is_some());
        let live = match &question.live {
            Live::Lift(lift) => Some(lift.clone()),
            Live::No(_) => None,
        };
        match answer {
            // Shown again, under a new dialog.
            None => self.show(Question::Process(question), None),
            Some(Answer::Deny(())) => {
                crate::log!("session {key}: the user left {} blocked for now", question.process);
            }
            Some(Answer::Narrowest(UntilSettled(()))) => {
                if let Some(lift) = live {
                    crate::log!("session {key}: {} lifted until the run settles", lift.describe());
                    self.grant_live(lift, lifts::Scope::UntilSettled, Some(block()));
                }
            }
            Some(Answer::Session(())) => {
                if let Some(lift) = live {
                    crate::log!("session {key}: {} lifted for the session", lift.describe());
                    self.grant_live(lift, lifts::Scope::Session, Some(block()));
                }
            }
            Some(Answer::Always(scope)) => {
                let Some(offer) = &question.offer else { return };
                let Some(commands) = &mut self.commands else { return };
                let entry = offer.at(grant_scope(scope)).clone();
                match commands.persist_lift(scope, &entry) {
                    Ok(path) => {
                        crate::log!("session {key}: saved `{}` in {}", entry.entry(), path.display());
                        // Later bash calls get it now, as after a restart.
                        if let Err(e) = commands.add_saved_entry(&entry, &path) {
                            crate::log!("session {key}: the saved entry doesn't resolve for commands: {e}");
                        }
                        // pi's own sandbox gets it now, for the session; new sessions read the entry. The block isn't
                        // asked about again: the entry covers it from now on.
                        if let Some(lift) = live {
                            let effects = self.lifts.grant(lift, lifts::Scope::Session, Some(block()));
                            self.apply_lifts(effects);
                        }
                    }
                    Err(e) => {
                        crate::log!("session {key}: couldn't save the entry: {e}");
                        self.show_notice(format!("Couldn't save the sandbox entry: {e}"));
                    }
                }
            }
        }
    }

    /// Grants `lift` on pi's stream and applies what that did.
    fn grant_live(
        &mut self,
        lift: crate::launch::sandbox::grant::LiveLift,
        scope: lifts::Scope,
        block: Option<lifts::Block>,
    ) {
        let effects = self.lifts.grant(lift, scope, block);
        self.apply_lifts(effects);
    }

    /// Sends what the lifts state machine decided, asks about ended grants' blocks again, and reports failures.
    fn apply_lifts(&mut self, effects: lifts::Effects) {
        let lifts::Effects { send, forget, failed } = effects;
        if let Some((_, out)) = &self.lifts_out {
            for line in send {
                let _ = out.send(match line {
                    lifts::Out::Grant { id, lift, for_child } => LiftsOut::Grant { id, lift, for_child },
                    lifts::Out::Revoke { id } => LiftsOut::Revoke { id },
                });
            }
        }
        for block in forget {
            self.process.forget(&block.process, &block.operation, &block.target);
        }
        for (lift, why) in failed {
            let key = lock(&self.shared).key;
            crate::log!(
                "session {key}: couldn't widen pi's sandbox for {}: {why}",
                lift.describe()
            );
            self.show_notice(format!("Couldn't widen pi's sandbox for {}: {why}", lift.describe()));
        }
    }

    /// pi's `lifts` stream.
    fn lifts_event(&mut self, event: LiftsEvent) {
        let key = lock(&self.shared).key;
        match event {
            LiftsEvent::Opened { out, id, pi } => {
                self.pi_pid = Some(pi);
                let stream = self.next_stream;
                self.next_stream += 1;
                let effects = self.lifts.opened();
                self.apply_lifts(effects);
                self.lifts_out = Some((stream, out));
                let _ = id.send(stream);
                crate::log!("session {key}: pi's sandbox can be widened while it runs");
            }
            LiftsEvent::Consumed { id } => {
                let effects = self.lifts.reply(id, lifts::Reply::Consumed);
                self.apply_lifts(effects);
            }
            LiftsEvent::Failed { id, message } => {
                let effects = self.lifts.reply(id, lifts::Reply::Failed(message));
                self.apply_lifts(effects);
            }
            LiftsEvent::Closed { stream } => {
                // Only the open stream's closing ends the grants: a replaced one's already did.
                if self.lifts_out.as_ref().is_some_and(|(open, _)| *open == stream) {
                    self.lifts_out = None;
                    let effects = self.lifts.closed();
                    self.apply_lifts(effects);
                    crate::log!("session {key}: pi's lift stream closed");
                }
            }
        }
    }

    /// pi's run settled: every "until the run settles" grant ends.
    fn lifts_settled(&mut self) {
        let effects = self.lifts.settled();
        self.apply_lifts(effects);
    }

    /// An explicit lift from code in pi's process: answered from a session approval when one covers every target,
    /// refused when a target is floor, otherwise asked in its turn.
    fn lift(
        &mut self,
        request: crate::agent::lift::LiftRequest,
        reply: oneshot::Sender<crate::agent::lift::LiftDecision>,
    ) {
        use crate::agent::lift::LiftDecision;
        let key = lock(&self.shared).key;
        let Some(commands) = &self.commands else {
            let _ = reply.send(LiftDecision::Refused {
                reason: "only a sandboxed session has a sandbox to widen".into(),
            });
            return;
        };
        if request.targets.is_empty() {
            let _ = reply.send(LiftDecision::Refused {
                reason: "nothing to lift".into(),
            });
            return;
        }
        let mut targets = Vec::with_capacity(request.targets.len());
        for target in &request.targets {
            let resolved = resolve_live(target);
            if let Err(why) = crate::launch::sandbox::grant::check_live(
                &commands.policies.launch,
                &resolved,
                commands.policies.credentials,
            ) {
                crate::log!("session {key}: lift of {} refused: {why}", resolved.describe());
                let _ = reply.send(LiftDecision::Refused {
                    reason: format!("{}: {why}", resolved.describe()),
                });
                return;
            }
            targets.push(resolved);
        }
        if targets.iter().all(|t| self.lifts.covers(t)) {
            let _ = reply.send(LiftDecision::Granted(targets));
            return;
        }
        crate::log!("session {key}: asking about a lift: {}", request.reason);
        self.enqueue(Question::Lift(PendingLift {
            targets,
            reason: request.reason,
            reply,
        }));
    }

    /// The user's answer to an explicit lift.
    fn answer_lift(&mut self, pending: PendingLift, deadline: Option<Instant>, answer: &Map<String, Value>) {
        use crate::agent::{
            answer::{Answer, Once},
            lift::LiftDecision,
        };
        let key = lock(&self.shared).key;
        match crate::agent::lift::read_answer(answer) {
            // Asks again, under a new dialog.
            None => self.show(Question::Lift(pending), deadline),
            Some(Answer::Narrowest(Once(()))) => {
                crate::log!("session {key}: lift approved once");
                let _ = pending.reply.send(LiftDecision::Granted(pending.targets));
            }
            Some(Answer::Session(())) => {
                crate::log!("session {key}: lift approved for the session");
                // Later requests and blocks for these are answered without asking; pi's sandbox is widened for them.
                for target in &pending.targets {
                    self.grant_live(target.clone(), lifts::Scope::Session, None);
                }
                let _ = pending.reply.send(LiftDecision::Granted(pending.targets));
            }
            Some(Answer::Always(never)) => match never {},
            Some(Answer::Deny(())) => {
                crate::log!("session {key}: lift denied");
                let _ = pending.reply.send(LiftDecision::Denied);
            }
        }
    }

    /// A worker operation's question: answered "for this session" at once when the user allowed the operation earlier
    /// in this session; otherwise asked in its turn, with a dialog every client shows.
    fn worker_question(&mut self, asked: crate::agent::workers::Asked) {
        if asked.operation().is_some_and(|op| self.workers_allowed.contains(&op)) {
            asked.approve_for_session();
            return;
        }
        self.enqueue(Question::Worker(asked));
    }

    /// A client's answer to a worker question: answered, or shown again.
    fn answer_worker_question(
        &mut self,
        asked: crate::agent::workers::Asked,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::workers::Answered;
        match asked.answer(answer) {
            Answered::AskAgain(asked) => self.show(Question::Worker(asked), deadline),
            Answered::Done { for_session } => {
                if let Some(op) = for_session {
                    self.workers_allowed.insert(op);
                }
            }
        }
    }

    fn internal(&mut self, command: Internal) {
        match command {
            Internal::GetEntries => self.view.begin_reset(),
            Internal::GetState => {}
        }
        self.next_internal += 1;
        let id = format!("piton:i:{}", self.next_internal);
        let rpc = command.rpc(id.clone());
        self.pending.insert(id, Pending::Internal(command));
        self.send_to_pi(&rpc);
    }

    /// pi's temporary state now, as records for the view's rebuild: the in-progress message and running tools.
    fn live_records(&self) -> Vec<Map<String, Value>> {
        self.replay
            .live_lines()
            .into_iter()
            .filter_map(|l| match serde_json::from_str::<Value>(&l) {
                Ok(Value::Object(map)) => Some(map),
                Ok(_) | Err(_) => None,
            })
            .collect()
    }

    fn route_response(&mut self, is_response: bool, mut record: Map<String, Value>) {
        let Some(id) = record.get("id").and_then(Value::as_str).map(str::to_string) else {
            return;
        };
        if is_response && let Some(next) = self.prompts.answered(&id) {
            self.write_to_pi(&next);
        }
        let pending = if is_response { self.pending.remove(&id) } else { None };
        let route = match pending {
            Some(p) => Some(p),
            // `bash_execution_update` repeats the command id while the command is still pending.
            None if !is_response => self.pending.get(&id).and_then(|p| match p {
                Pending::Client { client, outstanding } => Some(Pending::Client {
                    client: *client,
                    outstanding: outstanding.clone(),
                }),
                Pending::Internal(command) => Some(Pending::Internal(command.clone())),
                // Native clients don't send `bash`; nothing streams to a view reply.
                Pending::View { .. } | Pending::Send { .. } => None,
            }),
            None => None,
        };
        match route {
            Some(Pending::Client { client, outstanding }) => {
                if is_response {
                    self.after_response(&outstanding.command, &record);
                }
                match outstanding.original_id {
                    Some(original) => record.insert("id".into(), original),
                    None => record.remove("id"),
                };
                if let Some(tx) = self.clients.get(&client) {
                    let _ = tx.send(Frame::Record(Value::Object(record).to_string().into()));
                }
            }
            Some(Pending::Internal(command)) if is_response => self.after_response(command.kind(), &record),
            Some(Pending::View { command, reply }) if is_response => {
                self.after_response(&command, &record);
                let result = match command.as_str() {
                    // The list as the apps take it, with the session's current model and level as its default.
                    "get_available_models" => view_result(&record).map(|data| self.view.model_list(&data)),
                    // Its reply carries the whole model; the view state says what changed.
                    "set_model" | "set_thinking_level" => view_result(&record).map(|_| json!({})),
                    _ => view_result(&record),
                };
                let _ = reply.send(result);
            }
            Some(Pending::Send { command, message }) if is_response => {
                self.after_response(&command, &record);
                self.answer_sent(&message, view_result(&record));
            }
            Some(Pending::Internal(_) | Pending::View { .. } | Pending::Send { .. }) | None => {}
        }
    }

    /// Keeps the session's id and file current after commands that change the conversation.
    fn after_response(&mut self, command: &str, record: &Map<String, Value>) {
        let success = record.get("success").and_then(Value::as_bool).unwrap_or(false);
        if !success {
            if command == "get_entries" {
                let key = lock(&self.shared).key;
                crate::log!("session {key}: get_entries failed; the view keeps its previous items");
                let changes = self.view.cancel_reset();
                self.broadcast(changes);
                // Watchers that waited for the rebuild get the view as it is, instead of waiting forever.
                self.send_waiting_snapshots();
            }
            return;
        }
        match command {
            "get_state" => {
                if let Some(Value::Object(data)) = record.get("data") {
                    let mut shared = lock(&self.shared);
                    shared.id = data.get("sessionId").and_then(Value::as_str).map(str::to_string);
                    shared.file = data.get("sessionFile").and_then(Value::as_str).map(str::to_string);
                    drop(shared);
                    self.view.on_state_data(data);
                }
                self.publish_view_state();
            }
            "get_entries" => {
                if let Some(Value::Object(data)) = record.get("data") {
                    let live = self.live_records();
                    let reset = self.view.finish_reset(data, &live);
                    self.broadcast(vec![reset]);
                    self.publish_view_state();
                }
            }
            "switch_session" | "new_session" | "fork" | "clone" => {
                // The conversation changed: forget the old one's temporary state, ask for the new identity, and
                // rebuild the view.
                self.replay.forget_conversation();
                self.internal(Internal::GetState);
                self.internal(Internal::GetEntries);
            }
            // pi emits no event for its own name change, or a model change, over RPC: read it back. (A thinking change
            // emits `thinking_level_changed`, but a model change clamps the level without one.)
            "set_session_name" | "set_model" | "set_thinking_level" => self.internal(Internal::GetState),
            _ => {}
        }
    }

    fn track(&mut self, kind: &str, record: &Map<String, Value>, line: &Arc<str>) {
        self.replay.track(kind, record, line);
        // Not `agent_end`: retries, compaction, steering, and follow-ups continue after it.
        if kind == "agent_settled" {
            self.lifts_settled();
        }
        self.sync_shared();
    }

    fn status(&self) -> SessionStatus {
        if self.stopping.is_some() {
            return SessionStatus::Stopping;
        }
        if self.replay.needs_input() {
            return SessionStatus::NeedsInput;
        }
        if self.replay.working() {
            return SessionStatus::Working;
        }
        SessionStatus::Idle
    }

    fn sync_shared(&mut self) {
        let status = self.status();
        let clients = self.clients.len() + self.watchers.len();
        let (status_changed, list_changed) = {
            let mut shared = lock(&self.shared);
            let status_changed = shared.status != status;
            let list_changed = status_changed || shared.clients != clients;
            shared.status = status;
            shared.clients = clients;
            (status_changed, list_changed)
        };
        if status_changed {
            self.hooks.status_changed.notify_one();
        }
        if list_changed {
            let _ = self.hooks.list_changed.send(());
        }
    }

    /// Tells the daemon pi's file and name when either changed.
    fn report_identity(&mut self) {
        let file = lock(&self.shared).file.clone().map(PathBuf::from);
        let identity = Identity {
            file,
            name: self.view.session_name().map(str::to_string),
        };
        if self.identity.as_ref() != Some(&identity) {
            self.identity = Some(identity.clone());
            (self.hooks.identity)(lock(&self.shared).key, identity);
        }
    }

    /// Starts stopping pi for `reason`; a later stop only waits for the first.
    fn begin_stop(&mut self, reason: StopReason, done: Option<oneshot::Sender<StopOutcome>>) {
        self.stop_waiters.extend(done);
        if self.stopping.is_some() {
            return;
        }
        self.pi_tx = None; // closes pi's stdin once the writer drains
        self.stopping = Some(Stopping {
            reason,
            phase: StopPhase::Closing,
            deadline: Instant::now() + self.config.stop.terminate_after.get(),
        });
        self.sync_shared();
    }

    /// Whether the daemon is restarting this session: prompts are refused until the new pi runs.
    fn restarting(&self) -> bool {
        match self.stopping.as_ref().map(|s| s.reason) {
            Some(StopReason::Restart) => true,
            Some(StopReason::Requested | StopReason::DaemonShutdown) | None => false,
        }
    }

    fn advance_stop(&mut self) {
        let Some(stopping) = &mut self.stopping else {
            return;
        };
        let key = lock(&self.shared).key;
        let (signal, next, after) = match stopping.phase {
            StopPhase::Closing => {
                crate::log!("session {key}: pi didn't exit after stdin closed; sending SIGTERM");
                (
                    Signal::SIGTERM,
                    StopPhase::Terminating,
                    self.config.stop.kill_after.get(),
                )
            }
            StopPhase::Terminating => {
                crate::log!("session {key}: pi didn't exit after SIGTERM; sending SIGKILL");
                (Signal::SIGKILL, StopPhase::Killed, Duration::from_secs(3600))
            }
            StopPhase::Killed => return,
        };
        stopping.phase = next;
        stopping.deadline = Instant::now() + after;
        self.signal(signal);
    }

    fn signal(&self, signal: Signal) {
        if let Some(pgid) = self.pgid {
            let _ = killpg(pgid, signal);
        }
    }
}

/// pi's response to a native client's command as the client's reply.
fn view_result(record: &Map<String, Value>) -> Result<Value, String> {
    match record.get("success").and_then(Value::as_bool) {
        Some(true) => Ok(record.get("data").cloned().unwrap_or(json!({}))),
        Some(false) | None => Err(record
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("pi refused the command")
            .to_string()),
    }
}

fn command_type(command: &Map<String, Value>) -> String {
    command
        .get("type")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Temp is shared with host processes, as written and real; pi's own `$TMPDIR` too.
    #[test]
    fn shared_folders_hold_temp() {
        let env: launch::Env = [("TMPDIR".to_string(), "/var/folders/x/T/".to_string())].into();
        let shared = shared_folders(&env);
        for folder in ["/private/tmp", "/tmp", "/private/var/folders", "/var/folders/x/T/"] {
            assert!(shared.contains(&std::path::PathBuf::from(folder)), "{folder}");
        }
    }

    /// The startup notice holds the launch's warnings, then the secrets fnox couldn't read; nothing when both are empty.
    #[test]
    fn the_startup_notice_holds_launch_warnings_and_fnox_secrets() {
        assert_eq!(Startup::default().notice(), None);
        let mut startup = Startup {
            warnings: vec![launch::LaunchWarning::NoClaudeToken],
            fnox: Some(launch::fnox::StartupLog::default()),
            announced: false,
        };
        let notice = startup.notice().unwrap();
        assert!(notice.contains("CLAUDE_CODE_OAUTH_TOKEN"), "{notice}");
        let log = startup.fnox.as_mut().unwrap();
        log.read("fnox proxy: 'GH' is not set; requests that need it are refused until it is");
        let notice = startup.notice().unwrap();
        let (warning, fnox) = notice.split_once("\n\n").unwrap();
        assert!(
            warning.contains("CLAUDE_CODE_OAUTH_TOKEN") && fnox.contains("GH"),
            "{notice}"
        );
        assert!(startup_notify(&startup).unwrap().contains("piton:startup"));
    }
}
