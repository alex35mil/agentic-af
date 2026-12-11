//! The task that runs one pi: it owns pi's stdin and stdout and drives the session's models (questions, commands,
//! the network gate, lifts, the view). Its handlers are split by job, one child module each.

mod asking;
mod bash_runs;
mod clients;
mod context;
mod handover;
mod pi_io;
mod protected_writes;
mod sandbox_events;
mod stop;

use super::*;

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
        active_at: super::now_ms(),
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
    let window_zones = config.zones.window;
    let mut view = View::new(spec.key);
    view.set_verbs(config.verbs.clone());
    let task = SessionTask {
        config,
        window_zones,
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
        view,
        watchers: BTreeMap::new(),
        sent: HashMap::new(),
        sent_order: VecDeque::new(),
        prompts: PromptQueue::default(),
        network,
        lifts: lifts::Lifts::default(),
        lifts_out: None,
        pi_pid: None,
        next_stream: 1,
        context: crate::session::context::Parts {
            environment: crate::session::context::Environment {
                mode: spec.context_mode.clone(),
                clients: Vec::new(),
                fnox: match &spec.proxy {
                    Some(proxy) => crate::session::context::Fnox::On {
                        secrets: proxy.secrets().into_iter().map(str::to_string).collect(),
                    },
                    None => crate::session::context::Fnox::Off,
                },
            },
            ..Default::default()
        },
        context_sent: None,
        queue_sent: None,
    };
    tokio::spawn(task.run(
        child,
        rx,
        BufReader::new(stdout).lines(),
        BufReader::new(stderr).lines(),
    ));

    let _ = handle.tx.send(SessionCmd::Internal(Internal::State));
    // Builds the view from the saved conversation (empty for a new session).
    let _ = handle.tx.send(SessionCmd::Internal(Internal::Entries));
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
    /// What the session's widgets show, and the context last sent to watchers (sent again only when it changed).
    context: crate::session::context::Parts,
    context_sent: Option<Arc<str>>,
    /// `[zones.window]` as last handed (`WindowZones`): the task's `config` is the one it started with.
    window_zones: crate::config::Zones,
    /// The queue as attached clients last got it (pi's `queue_update`, made from the daemon's queue).
    queue_sent: Option<Value>,
}

struct Watcher {
    tx: WatchTx,
    /// The app's device and name, for the context's client list.
    device: crate::config::Device,
    name: Option<String>,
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
        // The first stop's reason decides: a client requested it, the daemon is shutting down, or it restarts. With no
        // stop, pi exited by itself.
        let pi_end = match self.stopping.as_ref().map(|s| s.reason) {
            Some(reason) => PiEnd::Stopped(reason),
            None => PiEnd::Exited,
        };
        let end_reason = pi_end.client_reason();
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
        (self.hooks.ended)(key, pi_end);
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
                self.publish_context();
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
                self.publish_context();
                let _ = done.send(outstanding);
            }
            SessionCmd::FromClient { client, command } => self.handle_client_command(client, command),
            SessionCmd::Internal(command) => self.internal(command),
            SessionCmd::Watch {
                watcher,
                tx,
                from,
                device,
                name,
            } => self.watch(watcher, tx, from, device, name),
            SessionCmd::Unwatch { watcher } => {
                self.watchers.remove(&watcher);
                self.sync_shared();
                self.publish_context();
                if self.watchers.is_empty() {
                    // Nobody watches: the daemon stops its reads and the limits' reset timer.
                    self.want_context();
                }
            }
            SessionCmd::ContextFacts(facts) => {
                self.context.facts = *facts;
                self.publish_context();
            }
            SessionCmd::ContextLimits(limits) => {
                self.context.limits = limits;
                self.publish_context();
            }
            SessionCmd::WindowZones(zones) => {
                self.window_zones = zones;
                self.context.stats = self.context.stats.take().map(|stats| stats.rezoned(zones));
                self.publish_context();
            }
            SessionCmd::Verbs(verbs) => self.view.set_verbs(verbs),
            SessionCmd::ConversationHistory { before, limit, reply } => {
                let _ = reply.send(Ok(self.view.conversation_history(before, limit)));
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
            SessionCmd::FileReview { dialog, reply } => {
                let review = self
                    .replay
                    .pending_dialog(&dialog)
                    .ok_or_else(|| format!("no pending dialog {dialog}"))
                    .and_then(|line| {
                        serde_json::from_str::<serde_json::Value>(line)
                            .ok()
                            .and_then(|record| super::file_review::ReviewTitle::of_dialog(&record))
                            .ok_or_else(|| format!("dialog {dialog} isn't a file review"))
                    })
                    .map(|review| (review, lock(&self.shared).workspace.clone()));
                let _ = reply.send(review);
            }
            SessionCmd::ToolDiff { call_id, reply } => {
                let change = self
                    .view
                    .file_change(&call_id)
                    .ok_or_else(|| format!("tool call {call_id} isn't an edit or a write"))
                    .map(|(change, before)| (change, before, lock(&self.shared).workspace.clone()));
                let _ = reply.send(change);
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
            SessionCmd::Queue { op, reply } => {
                let _ = reply.send(self.queue_request(op));
            }
            SessionCmd::QueueChange { command, reply } => {
                let _ = reply.send(self.queue_change(command));
            }
            SessionCmd::Stop { .. } => unreachable!("handled in run"),
        }
    }

    fn internal(&mut self, command: Internal) {
        match command {
            Internal::Entries => self.view.begin_reset(),
            Internal::State | Internal::SessionStats => {}
        }
        self.next_internal += 1;
        let id = format!("piton:i:{}", self.next_internal);
        let rpc = command.rpc(id.clone());
        self.pending.insert(id, Pending::Internal(command));
        self.send_to_pi(&rpc);
    }

    fn track(&mut self, kind: &str, record: &Map<String, Value>, line: &Arc<str>) {
        self.replay.track(kind, record, line);
        // Not `agent_end`: retries, compaction, steering, and follow-ups continue after it.
        if kind == "agent_settled" {
            self.lifts_settled();
            self.context_moved();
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
            if status_changed {
                shared.active_at = super::now_ms();
            }
            shared.status = status;
            shared.clients = clients;
            (status_changed, list_changed)
        };
        if status_changed {
            self.hooks.status_changed.notify_one();
            // The view state has the status, and what it allows (a queued message's Send Now only while idle).
            self.publish_view_state();
        }
        if list_changed {
            let _ = self.hooks.list_changed.send(());
        }
    }

    /// Tells the daemon pi's file, name, and newest message time when any changed.
    fn report_identity(&mut self) {
        let file = lock(&self.shared).file.clone().map(PathBuf::from);
        let identity = Identity {
            file,
            name: self.view.session_name().map(str::to_string),
            message_at: self.view.last_message_at(),
        };
        if self.identity.as_ref() != Some(&identity) {
            self.identity = Some(identity.clone());
            (self.hooks.identity)(lock(&self.shared).key, identity);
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
