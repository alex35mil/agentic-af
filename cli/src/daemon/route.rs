//! The creation route: every Piton session is created, run, resumed, discarded, deleted, and archived here, whoever
//! asks (the apps, the CLI). The daemon keeps every session's record (`session::Record`) in memory and in the state
//! database, and changes its state only through `Placement::next`, saving each result. See "Sessions" in
//! docs/design.md.
//!
//! Each session's route operations run one at a time (its own lock), so two clients can't run its steps twice.

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use serde::{Deserialize, Serialize};

use super::Daemon;
use crate::{
    launch::{LaunchError, LaunchMode, SessionArg},
    project::{
        WorkerRefusal,
        name::Naming,
        update::{CreateUpdate, Sha},
    },
    relations::TrackerItem,
    session::{
        self, CheckoutOf, DraftKey, DraftTarget, Event, Identity, Lifecycle, NewCheckout, Next, PendingWorkerStatus,
        Placement, Record, Run, SessionCmd, SessionEntry, SessionHandle, SessionKey, Step, StepError, ViewCommand,
        WorkerPlacement, lock,
    },
};

/// How long each step may take; the title's own timeout (`pi::title::TIMEOUT`) is shorter.
const WORKER_TIMEOUT: Duration = Duration::from_secs(300);
const LAUNCH_TIMEOUT: Duration = Duration::from_secs(60);
const PROMPT_TIMEOUT: Duration = Duration::from_secs(30);
/// How long the launch step waits for pi to name its session file.
const FILE_TIMEOUT: Duration = Duration::from_secs(20);
/// How close before the daemon's shutdown pi may exit by itself and still count as ending with it: at a restart or
/// logout macOS signals every process, pi often a moment before the daemon.
const SHUTDOWN_WINDOW: Duration = Duration::from_secs(10);

/// The sessions' records, as saved, and one lock per session for its route operations.
#[derive(Default)]
pub struct Records {
    records: std::sync::Mutex<BTreeMap<SessionKey, Record>>,
    locks: std::sync::Mutex<BTreeMap<SessionKey, Arc<tokio::sync::Mutex<()>>>>,
}

/// A session to create, whoever asks: from a saved new-session draft (the apps' submit), or from a target and the first
/// prompt (the CLI, agents). Either way the session starts at its first step.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
pub enum CreateRequest {
    Draft {
        draft: DraftKey,
    },
    Direct {
        target: Box<super::drafts::TargetRequest>,
        text: String,
        /// The session's title; else the tracker item's, else one generated from the first prompt.
        #[serde(default)]
        title: Option<String>,
    },
}

/// What a retry answers about the failed step.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct RetryAnswers {
    /// The commit whose protected-file changes the user approved, for a new worker refused with `protected_files_update`.
    #[serde(default)]
    pub approve: Option<Sha>,
}

/// Why a route request is refused.
#[derive(Debug, Clone, Serialize, thiserror::Error)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RouteError {
    #[error("no session {key}")]
    Unknown { key: SessionKey },
    /// The session's state doesn't take the request.
    #[error("{message}")]
    WrongState { state: &'static str, message: String },
    #[error("{message}")]
    Project { message: String },
    #[error("{message}")]
    DraftTooLarge { size: usize, limit: usize, message: String },
    /// A live pi has this conversation open.
    #[error("session {session} has this conversation open")]
    FileInUse { session: SessionKey },
    #[error("no draft {}", key.as_str())]
    NoDraft { key: DraftKey },
    /// A pi file given by path belongs to a recorded session: act on that session instead.
    #[error("this conversation is session {session}'s")]
    Recorded { session: SessionKey },
    /// A path given as a pi session file isn't one of the project's.
    #[error("{} isn't one of this project's pi session files", path.display())]
    NotASessionFile { path: PathBuf },
    #[error("{message}")]
    State { message: String },
    /// An image wasn't attached, or isn't there.
    #[error(transparent)]
    Image(#[from] crate::session::attachments::AttachError),
}

impl From<crate::state::StateError> for RouteError {
    fn from(e: crate::state::StateError) -> Self {
        RouteError::State { message: e.to_string() }
    }
}

impl From<session::TransitionError> for RouteError {
    fn from(e: session::TransitionError) -> Self {
        RouteError::WrongState {
            state: e.state,
            message: e.to_string(),
        }
    }
}

/// The pis that exited by themselves lately, for the daemon's shutdown to keep: one state, changed only through its
/// methods, under one lock that `pi_ended` and the shutdown both hold while they change a record, so an exit can't
/// land between the shutdown's look and its own stop.
#[derive(Debug)]
pub enum Exits {
    Running {
        /// Each exit's session, the file it stopped on, and when, oldest first.
        recent: Vec<(SessionKey, PathBuf, std::time::Instant)>,
    },
    ShuttingDown,
}

impl Default for Exits {
    fn default() -> Self {
        Exits::Running { recent: Vec::new() }
    }
}

/// What an unrequested pi exit comes to.
#[derive(Debug, PartialEq, Eq)]
enum ExitFate {
    /// The session stops; the exit is noted in case the daemon shuts down next.
    Stop,
    /// The daemon is shutting down: the session ended with it, so its record stays for the next start.
    Keep,
}

impl Exits {
    /// Notes that `key`'s pi exited by itself on `file` at `now`, dropping notes too old to matter.
    fn exited(&mut self, key: SessionKey, file: PathBuf, now: std::time::Instant) -> ExitFate {
        match self {
            Exits::Running { recent } => {
                recent.retain(|(k, _, at)| *k != key && now.saturating_duration_since(*at) <= SHUTDOWN_WINDOW);
                recent.push((key, file, now));
                ExitFate::Stop
            }
            Exits::ShuttingDown => ExitFate::Keep,
        }
    }

    /// `key`'s pi ended some other way (a stop, a restart): an earlier exit no longer says how it ended.
    fn forget(&mut self, key: SessionKey) {
        match self {
            Exits::Running { recent } => recent.retain(|(k, _, _)| *k != key),
            Exits::ShuttingDown => {}
        }
    }

    /// The daemon starts shutting down at `now`: the sessions whose pi exited within the window, each with the file it
    /// stopped on. Every exit from now on is kept.
    fn shut_down(&mut self, now: std::time::Instant) -> Vec<(SessionKey, PathBuf)> {
        match std::mem::replace(self, Exits::ShuttingDown) {
            Exits::Running { recent } => recent
                .into_iter()
                .filter(|(_, _, at)| now.saturating_duration_since(*at) <= SHUTDOWN_WINDOW)
                .map(|(key, file, _)| (key, file))
                .collect(),
            Exits::ShuttingDown => Vec::new(),
        }
    }
}

/// What follows a session's pi ending.
enum AfterEnd {
    /// It stops (or its run fails at its launch).
    Stop,
    /// It resumes on its file at once: a restart.
    Resume,
}

/// Where a request's checks apply: the apps' requests are held to the roots; the CLI's aren't.
#[derive(Debug, Clone, Copy)]
pub enum Caller {
    Apps,
    Cli,
}

/// A created session, or the repository's trust question first.
#[derive(Debug)]
pub enum Created {
    Session(Box<SessionEntry>),
    TrustNeeded(crate::trust::TrustNeeded),
}

/// What a client joining a checkout finds there.
pub enum Joinable {
    Live(SessionHandle),
    /// A run is starting or resuming its pi (as after a daemon restart): wait for it with [`Daemon::await_live`].
    Starting(SessionKey),
    Nothing,
}

/// Why a client can't join a session.
#[derive(Debug, thiserror::Error)]
pub enum JoinError {
    #[error(transparent)]
    Route(#[from] RouteError),
    /// Its run failed at a step.
    #[error("{0}")]
    Failed(Box<StepError>),
    /// It stopped, or it has no checkout to run in.
    #[error("the session is {state}")]
    NotRunning { state: &'static str },
    #[error("the session didn't start in time")]
    TimedOut,
}

/// What happens to a worker's sessions when the worker is deleted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorkerSessions {
    /// Conversations are archived, the rest removed.
    Archive,
    /// Every session is deleted, with its pi file.
    Delete,
}

type Result<T> = std::result::Result<T, RouteError>;

impl Records {
    fn lock_of(&self, key: SessionKey) -> Arc<tokio::sync::Mutex<()>> {
        lock(&self.locks).entry(key).or_default().clone()
    }

    pub fn get(&self, key: SessionKey) -> Option<Record> {
        lock(&self.records).get(&key).cloned()
    }

    pub fn all(&self) -> Vec<Record> {
        lock(&self.records).values().cloned().collect()
    }

    /// The record with `file` as its pi file, in any state.
    pub fn with_file(&self, file: &Path) -> Option<Record> {
        lock(&self.records)
            .values()
            .find(|r| r.placement.file().map(PathBuf::as_path) == Some(file))
            .cloned()
    }

    /// The sessions in `project`'s worker `name`, active or archived.
    pub fn in_worker(&self, project: &Path, name: &str) -> Vec<Record> {
        lock(&self.records)
            .values()
            .filter(|r| r.project == project && r.placement.worker_name() == Some(name))
            .cloned()
            .collect()
    }
}

impl Daemon {
    /// Reads the saved sessions at start: a live one (its pi ended with the daemon) is resuming, a step that was running
    /// was interrupted, and a worker session whose worker is gone is archived. The first new key is above every saved
    /// one. `resume_restored` then starts the resumes.
    pub(super) fn load_sessions(&self) -> std::result::Result<(), crate::state::StateError> {
        let state = lock(&self.state);
        let mut records = lock(&self.records.records);
        for record in state.sessions()? {
            let gone = record.workspace().is_none_or(|w| !w.is_dir());
            let key = record.key;
            match at_start(&record.placement, gone) {
                None => {
                    crate::log!("session {key}: removed: its worker is gone");
                    state.delete_session(key)?;
                }
                Some(placement) if placement == record.placement => {
                    records.insert(key, record);
                }
                Some(placement) => {
                    let changed = Record { placement, ..record };
                    state.put_session(&changed)?;
                    records.insert(key, changed);
                }
            }
        }
        // A draft whose session is gone (removed at start) goes with it.
        let mut drafts = Vec::new();
        for draft in state.drafts()? {
            match draft.target.session() {
                Some(session) if !records.contains_key(&session) => state.delete_draft(&draft.key)?,
                Some(_) | None => drafts.push(draft),
            }
        }
        // Images whose draft is gone (removed above, or while the daemon was down) go too.
        let kept: Vec<_> = drafts.iter().map(|d| (d.key.clone(), d.images.clone())).collect();
        self.attachments.keep_only(&kept);
        self.drafts.replace(drafts);
        if let Some(max) = state.max_session_key()? {
            self.next_key.fetch_max(max + 1, std::sync::atomic::Ordering::Relaxed);
        }
        crate::log!("sessions: {} saved", records.len());
        Ok(())
    }

    /// Starts pi again for every session that was live when the daemon stopped, on its own file, as a resume: a
    /// failure shows as a failed resume to retry or cancel.
    pub(super) fn resume_restored(self: &Arc<Self>) {
        let resuming: Vec<SessionKey> = lock(&self.records.records)
            .values()
            .filter(|r| {
                matches!(
                    r.placement.lifecycle(),
                    Some(Lifecycle::Creating {
                        run: Run::Resume { .. },
                        step: Step::Launch
                    })
                )
            })
            .map(|r| r.key)
            .collect();
        for key in resuming {
            crate::log!("session {key}: resuming: it was live when the daemon stopped");
            let daemon = self.clone();
            tokio::spawn(async move {
                let held = daemon.records.lock_of(key).lock_owned().await;
                daemon.spawn_steps(key, None, held);
            });
        }
    }

    /// The daemon starts shutting down: a session whose pi exited by itself just before (macOS signals every process at
    /// a restart or logout, pi often first) ended with the daemon, so it's live again and resumes at the next start. One
    /// resumed or changed since is left as it is. From now on `pi_ended` keeps every exit.
    pub(super) fn keep_shutdown_exits(&self) {
        let mut exits = lock(&self.exits);
        for (key, file) in exits.shut_down(std::time::Instant::now()) {
            let stopped_there = self
                .records
                .get(key)
                .is_some_and(|record| match record.placement.lifecycle() {
                    Some(Lifecycle::Stopped { file: stopped }) => *stopped == file,
                    Some(Lifecycle::Creating { .. } | Lifecycle::Live { .. } | Lifecycle::Failed { .. }) | None => {
                        false
                    }
                });
            if !stopped_there {
                continue;
            }
            match self.transition(key, Event::EndedWithDaemon) {
                Ok(_) => crate::log!("session {key}: ended with the daemon's shutdown; resumes at the next start"),
                Err(e) => crate::log!("session {key}: can't keep it for the next start: {e}"),
            }
        }
    }

    /// Saves a new record and tells the apps.
    fn insert(&self, record: &Record) -> Result<()> {
        let mut records = lock(&self.records.records);
        lock(&self.state).put_session(record)?;
        records.insert(record.key, record.clone());
        drop(records);
        let _ = self.list_changed.send(());
        Ok(())
    }

    /// Changes the current record with `change` and saves it, with the records held throughout, so a change made
    /// meanwhile (a state, another field) is never undone by a stale copy. `change` returns false to leave it as it is.
    /// The new record, or `Unknown`.
    fn update(&self, key: SessionKey, change: impl FnOnce(&mut Record) -> bool) -> Result<Record> {
        let mut records = lock(&self.records.records);
        let current = records.get(&key).ok_or(RouteError::Unknown { key })?;
        let mut record = current.clone();
        if !change(&mut record) {
            return Ok(record);
        }
        record.updated_at = session::now_ms();
        lock(&self.state).put_session(&record)?;
        records.insert(key, record.clone());
        drop(records);
        let _ = self.list_changed.send(());
        Ok(record)
    }

    fn record(&self, key: SessionKey) -> Result<Record> {
        self.records.get(key).ok_or(RouteError::Unknown { key })
    }

    /// Applies `event` to the session's current state and saves the result, with the records held throughout: the new
    /// record, or `None` when it's gone.
    fn transition(&self, key: SessionKey, event: Event) -> Result<Option<Record>> {
        let mut records = lock(&self.records.records);
        let current = records.get(&key).ok_or(RouteError::Unknown { key })?;
        match current.placement.next(event)? {
            Next::State(placement) => {
                let mut record = current.clone();
                record.placement = placement;
                record.updated_at = session::now_ms();
                lock(&self.state).put_session(&record)?;
                records.insert(key, record.clone());
                drop(records);
                let _ = self.list_changed.send(());
                Ok(Some(record))
            }
            Next::Removed => {
                drop(records);
                self.forget(key)?;
                Ok(None)
            }
        }
    }

    /// Removes a session's record and draft.
    fn forget(&self, key: SessionKey) -> Result<()> {
        let mut records = lock(&self.records.records);
        lock(&self.state).delete_session(key)?;
        records.remove(&key);
        drop(records);
        if let Some(draft) = self.drafts.of_session(key) {
            self.drop_draft(&draft.key)?;
        }
        lock(&self.records.locks).remove(&key);
        let _ = self.list_changed.send(());
        Ok(())
    }

    /// The session list: every record but archived ones, each with its current item (the latest it took up).
    pub fn session_entries(&self) -> Vec<SessionEntry> {
        let live: BTreeMap<SessionKey, session::LiveInfo> = lock(&self.sessions)
            .iter()
            .map(|(key, handle)| (*key, handle.snapshot().info()))
            .collect();
        let current = self.current_tracker_items();
        let records = lock(&self.records.records);
        let drafts = self.drafts.all();
        let draft_of = |key: SessionKey| {
            drafts
                .iter()
                .find(|d| d.target.session() == Some(key))
                .map(session::ListedDraft::from)
        };
        records
            .values()
            .filter_map(|r| {
                SessionEntry::of(
                    r,
                    current.get(&r.key).cloned(),
                    live.get(&r.key).cloned(),
                    draft_of(r.key),
                )
            })
            .collect()
    }

    /// The session list's groups: each Epic's or parent Task's child sessions, from each project's work relations
    /// (`session::groups`).
    pub fn session_groups(&self, sessions: &[SessionEntry]) -> Vec<session::groups::SessionGroup> {
        let projects: std::collections::BTreeSet<PathBuf> = sessions
            .iter()
            .filter(|s| s.item.is_some())
            .map(|s| s.project.clone())
            .collect();
        let parents: BTreeMap<PathBuf, Vec<crate::relations::ParentRecord>> = projects
            .into_iter()
            .map(|project| {
                let parents = self.parents(&project);
                (project, parents)
            })
            .collect();
        session::groups::groups(sessions, &parents)
    }

    /// One session's list entry.
    pub fn session_entry(&self, key: SessionKey) -> Option<SessionEntry> {
        self.session_entries().into_iter().find(|e| e.key == key)
    }

    /// Checks `path` is a project `caller` may open sessions in, and returns its source checkout and the checkout
    /// `path` is (a worker names its project and itself).
    pub(super) fn project_of(&self, path: &Path, caller: Caller) -> Result<(PathBuf, CheckoutOf)> {
        let project = |message: String| RouteError::Project { message };
        let checked = match caller {
            Caller::Apps => {
                let roots = crate::apps::workspace_roots(&self.config().roots);
                crate::apps::check_workspace(&roots, path).map_err(|e| project(e.to_string()))?
            }
            Caller::Cli => path.to_path_buf(),
        };
        let workspace = crate::launch::resolve_workspace(&checked).map_err(|e| project(e.to_string()))?;
        if workspace.path != workspace.checkout {
            return Err(project(format!(
                "{} is a folder inside a checkout: open its checkout",
                workspace.path.display()
            )));
        }
        let source = workspace.source().to_path_buf();
        let checkout = session::checkout_of(&source, &workspace.checkout).ok_or_else(|| {
            project(format!(
                "{} isn't a checkout of {}",
                workspace.checkout.display(),
                source.display()
            ))
        })?;
        Ok((source, checkout))
    }

    /// Creates a session from a new-session draft or a target and its first prompt: checks the project and its trust,
    /// saves the record at its first step with the prompt as its draft, and runs the steps in the background.
    pub async fn create_session(self: &Arc<Self>, request: CreateRequest, caller: Caller) -> Result<Created> {
        let (draft, title) = match request {
            CreateRequest::Draft { draft } => {
                let draft = self.drafts.get(&draft).ok_or(RouteError::NoDraft { key: draft })?;
                // Checked again: the project may have changed since the draft was made.
                let target = match &draft.target {
                    DraftTarget::NewSession {
                        project,
                        checkout,
                        mode,
                        item,
                        choice,
                    } => super::drafts::TargetRequest::NewSession {
                        project: project.clone(),
                        checkout: checkout.clone(),
                        mode: Some(*mode),
                        item: item.clone(),
                        choice: choice.clone(),
                    },
                    DraftTarget::Session { .. } => {
                        return Err(RouteError::WrongState {
                            state: "draft",
                            message: "this draft is a session's already".into(),
                        });
                    }
                };
                self.check_new_session(&target, caller)?;
                (draft, None)
            }
            CreateRequest::Direct { target, text, title } => {
                self.check_new_session(&target, caller)?;
                if let Some(needed) = self.trust_question(&target)? {
                    return Ok(Created::TrustNeeded(needed));
                }
                (self.new_draft(*target, text, caller)?, title)
            }
        };
        if draft.text.trim().is_empty() && draft.images.is_empty() {
            return Err(RouteError::WrongState {
                state: "draft",
                message: "the first prompt is empty".into(),
            });
        }
        let DraftTarget::NewSession {
            project,
            checkout,
            mode,
            item,
            choice,
        } = draft.target.clone()
        else {
            return Err(RouteError::WrongState {
                state: "draft",
                message: "this draft is a session's already".into(),
            });
        };
        let request = super::drafts::TargetRequest::NewSession {
            project: project.clone(),
            checkout: checkout.clone(),
            mode: Some(mode),
            item: item.clone(),
            choice: choice.clone(),
        };
        if let Some(needed) = self.trust_question(&request)? {
            return Ok(Created::TrustNeeded(needed));
        }
        let now = session::now_ms();
        let key = self.next_key();
        let title = title
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty())
            .or_else(|| item.as_ref().map(|item| item.title.clone()));
        let has_title = title.is_some();
        let needs = |step: Step| match step {
            Step::Title => !has_title,
            Step::Worker => matches!(checkout, NewCheckout::NewWorker),
            Step::Launch | Step::Prompt => true,
        };
        let record = Record {
            key,
            project: project.clone(),
            mode,
            title,
            item,
            placement: Placement::created(&checkout, session::first_step(needs), choice),
            created_at: now,
            updated_at: now,
            message_at: None,
        };
        let held = self.records.lock_of(key).lock_owned().await;
        self.insert(&record)?;
        if let Some(item) = &record.item {
            self.session_took_up(key, item);
        }
        self.attach_draft(&draft, key)?;
        if let Err(e) = lock(&self.state).use_project(&project, now) {
            crate::log!("sessions: can't record {} as recent: {e}", project.display());
        }
        crate::log!("session {key}: created in {}", project.display());
        self.spawn_steps(key, None, held);
        Ok(Created::Session(Box::new(
            self.session_entry(key).ok_or(RouteError::Unknown { key })?,
        )))
    }

    /// Checks a new session's target as a draft's is checked.
    fn check_new_session(&self, target: &super::drafts::TargetRequest, caller: Caller) -> Result<()> {
        match target {
            super::drafts::TargetRequest::NewSession { project, .. } => self.project_of(project, caller).map(drop),
            super::drafts::TargetRequest::Session { .. } => Err(RouteError::WrongState {
                state: "draft",
                message: "a session is created from a new session's target".into(),
            }),
        }
    }

    /// The repository's trust question, when the user hasn't decided it yet: trust covers a project's workers.
    fn trust_question(&self, target: &super::drafts::TargetRequest) -> Result<Option<crate::trust::TrustNeeded>> {
        let super::drafts::TargetRequest::NewSession { project, .. } = target else {
            return Ok(None);
        };
        let workspace =
            crate::launch::resolve_workspace(project).map_err(|e| RouteError::Project { message: e.to_string() })?;
        let source = workspace.source().to_path_buf();
        let trust = self
            .trust_state(&workspace)
            .map_err(|e| RouteError::Project { message: e.to_string() })?;
        match trust {
            crate::trust::TrustState::Needed {
                grants,
                resources,
                added,
                ..
            } => Ok(Some(crate::trust::TrustNeeded {
                source,
                grants,
                resources,
                added,
            })),
            crate::trust::TrustState::NothingToTrust
            | crate::trust::TrustState::Trusted { .. }
            | crate::trust::TrustState::Declined { .. } => Ok(None),
        }
    }

    /// Retries a failed run from its failed step.
    pub async fn retry_session(self: &Arc<Self>, key: SessionKey, answers: RetryAnswers) -> Result<()> {
        let held = self.records.lock_of(key).lock_owned().await;
        let live = self.session(key).is_some();
        self.transition(key, Event::Retry { live })?;
        crate::log!("session {key}: retried");
        self.spawn_steps(key, answers.approve, held);
        Ok(())
    }

    /// Changes a failed first run's model and thinking level: its retry launches with them. Refused in any other state
    /// (a live session changes its pi's with `session.set_model` and `session.set_thinking`).
    pub async fn choose_model(&self, key: SessionKey, choice: crate::pi::models::ModelChoice) -> Result<()> {
        let _held = self.records.lock_of(key).lock_owned().await;
        self.transition(key, Event::Choose(choice))?;
        crate::log!("session {key}: its first run's model changed");
        Ok(())
    }

    /// Resumes a stopped session: pi launches on its file. The apps resume only in projects under the roots.
    pub async fn resume_session(self: &Arc<Self>, key: SessionKey, caller: Caller) -> Result<()> {
        let held = self.records.lock_of(key).lock_owned().await;
        let record = self.record(key)?;
        self.project_of(&record.project, caller)?;
        if let Some(file) = record.placement.file()
            && let Some(live) = self.live_with_file(&file.to_string_lossy(), key)
        {
            return Err(RouteError::FileInUse { session: live.key });
        }
        self.transition(key, Event::Resume)?;
        crate::log!("session {key}: resuming");
        self.spawn_steps(key, None, held);
        Ok(())
    }

    /// Resumes a pi session file no record has: a stopped record for it in `mode` first, then the resume.
    pub async fn resume_file(
        self: &Arc<Self>,
        project: &Path,
        file: &Path,
        mode: LaunchMode,
        caller: Caller,
    ) -> Result<SessionKey> {
        let (project, _) = self.project_of(project, caller)?;
        if let Some(record) = self.records.with_file(file) {
            self.resume_session(record.key, caller).await?;
            return Ok(record.key);
        }
        if let Some(live) = self.live_with_file(&file.to_string_lossy(), 0) {
            return Err(RouteError::FileInUse { session: live.key });
        }
        let summary = crate::pi::sessions::summarize(file, 0).ok_or_else(|| RouteError::NotASessionFile {
            path: file.to_path_buf(),
        })?;
        let stopped = Lifecycle::Stopped {
            file: file.to_path_buf(),
        };
        let placement = match session::checkout_of(&project, &summary.cwd) {
            Some(CheckoutOf::Source) => Placement::Source { lifecycle: stopped },
            Some(CheckoutOf::Worker { name }) => Placement::Worker {
                worker: WorkerPlacement::Active {
                    name,
                    lifecycle: stopped,
                },
            },
            None => {
                return Err(RouteError::NotASessionFile {
                    path: file.to_path_buf(),
                });
            }
        };
        let now = session::now_ms();
        let record = Record {
            key: self.next_key(),
            project,
            mode,
            title: summary.title(),
            item: None,
            placement,
            created_at: now,
            updated_at: now,
            message_at: None,
        };
        let key = record.key;
        self.insert(&record)?;
        self.resume_session(key, caller).await?;
        Ok(key)
    }

    /// What a client joining `checkout` (the source or a worker, canonical) finds there: the live session that changed
    /// last, else a run in progress there (a session starting, or resuming: a daemon restart resumes every session that
    /// was live), else nothing.
    pub fn joinable_in(&self, checkout: &Path) -> Joinable {
        let records = self.records.all();
        let latest = |records: Vec<&Record>| records.into_iter().max_by_key(|r| (r.updated_at, r.key)).map(|r| r.key);
        let here: Vec<&Record> = records
            .iter()
            .filter(|r| r.workspace().as_deref() == Some(checkout))
            .collect();
        let live = here.iter().copied().filter(|r| self.session(r.key).is_some()).collect();
        if let Some(handle) = latest(live).and_then(|key| self.session(key)) {
            return Joinable::Live(handle);
        }
        let starting = here
            .iter()
            .copied()
            .filter(|r| matches!(r.placement.lifecycle(), Some(Lifecycle::Creating { .. })))
            .collect();
        match latest(starting) {
            Some(key) => Joinable::Starting(key),
            None => Joinable::Nothing,
        }
    }

    /// The live session on pi's `file` in `project`, for a client moving to that conversation: a live one as it is, a
    /// stopped one resumed first, or a pi file of the project no record has resumed as a new session in `mode` (the mode
    /// of the session the client moves from: pi's own new conversation there made the file). Waits for a resume.
    pub async fn join_file(
        self: &Arc<Self>,
        project: &Path,
        file: &Path,
        mode: LaunchMode,
    ) -> std::result::Result<SessionHandle, JoinError> {
        let key = match self.records.with_file(file) {
            Some(record) => {
                if let Some(handle) = self.session(record.key) {
                    return Ok(handle);
                }
                match record.placement.lifecycle() {
                    // Resuming already: wait for it.
                    Some(Lifecycle::Creating { .. }) => {}
                    Some(Lifecycle::Live { .. } | Lifecycle::Failed { .. } | Lifecycle::Stopped { .. }) | None => {
                        self.resume_session(record.key, Caller::Cli).await?;
                    }
                }
                record.key
            }
            None => self.resume_file(project, file, mode, Caller::Cli).await?,
        };
        self.await_live(key).await
    }

    /// Waits until session `key` is live (its pi's handle) or its run fails.
    pub async fn await_live(&self, key: SessionKey) -> std::result::Result<SessionHandle, JoinError> {
        let mut changed = self.list_changed.subscribe();
        let deadline = tokio::time::Instant::now() + LAUNCH_TIMEOUT + FILE_TIMEOUT;
        loop {
            let record = self.record(key)?;
            match record.placement.lifecycle() {
                Some(Lifecycle::Live { .. }) => {
                    if let Some(handle) = self.session(key) {
                        return Ok(handle);
                    }
                }
                Some(Lifecycle::Creating { .. }) => {}
                Some(Lifecycle::Failed { error, .. }) => return Err(JoinError::Failed(Box::new(error.clone()))),
                Some(Lifecycle::Stopped { .. }) | None => {
                    return Err(JoinError::NotRunning {
                        state: record.placement.name(),
                    });
                }
            }
            match tokio::time::timeout_at(deadline, changed.recv()).await {
                Ok(Ok(()) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => {}
                Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) | Err(_) => return Err(JoinError::TimedOut),
            }
        }
    }

    /// Discards a draft or a failed first run, or cancels a failed resume. A worker it created stays: deleting it is
    /// the worker's deletion.
    pub async fn discard_session(&self, key: SessionKey) -> Result<()> {
        let _held = self.records.lock_of(key).lock_owned().await;
        match self.transition(key, Event::Discard)? {
            Some(_) => crate::log!("session {key}: kept on its file"),
            None => crate::log!("session {key}: discarded"),
        }
        Ok(())
    }

    /// Deletes a session for good: its record, its draft, and pi's file. Not while pi runs or its steps do.
    pub async fn delete_session(&self, key: SessionKey) -> Result<()> {
        let _held = self.records.lock_of(key).lock_owned().await;
        let record = self.record(key)?;
        let refuse = |state: &'static str| RouteError::WrongState {
            state,
            message: format!("a {state} session can't be deleted: stop it first"),
        };
        match &record.placement {
            Placement::Source {
                lifecycle: Lifecycle::Live { .. } | Lifecycle::Creating { .. },
            }
            | Placement::Worker {
                worker:
                    WorkerPlacement::Active {
                        lifecycle: Lifecycle::Live { .. } | Lifecycle::Creating { .. },
                        ..
                    }
                    | WorkerPlacement::Pending {
                        status: PendingWorkerStatus::Creating { .. },
                        ..
                    },
            } => return Err(refuse(record.placement.name())),
            Placement::Source {
                lifecycle: Lifecycle::Failed { .. } | Lifecycle::Stopped { .. },
            }
            | Placement::Worker {
                worker:
                    WorkerPlacement::Active {
                        lifecycle: Lifecycle::Failed { .. } | Lifecycle::Stopped { .. },
                        ..
                    }
                    | WorkerPlacement::Pending {
                        status: PendingWorkerStatus::Failed { .. },
                        ..
                    }
                    | WorkerPlacement::Archived { .. },
            } => {}
        }
        if self.session(key).is_some() {
            return Err(refuse("live"));
        }
        if let Some(file) = record.placement.file() {
            remove_pi_file(file)?;
        }
        self.forget(key)?;
        crate::log!("session {key}: deleted");
        Ok(())
    }

    /// Deletes a pi session file no record has, from a project's History.
    pub async fn delete_file(&self, project: &Path, file: &Path, caller: Caller) -> Result<()> {
        let (project, _) = self.project_of(project, caller)?;
        let not_one = || RouteError::NotASessionFile {
            path: file.to_path_buf(),
        };
        let file = std::fs::canonicalize(file).map_err(|_| not_one())?;
        if let Some(record) = self.records.with_file(&file) {
            return Err(RouteError::Recorded { session: record.key });
        }
        if let Some(live) = self.live_with_file(&file.to_string_lossy(), 0) {
            return Err(RouteError::FileInUse { session: live.key });
        }
        if !self.is_project_session_file(&project, &file).await {
            return Err(not_one());
        }
        remove_pi_file(&file)?;
        crate::log!("pi session file deleted from {}", project.display());
        Ok(())
    }

    /// Waits for the route lock of every session in `project`'s worker `name`, in key order: a step running there ends
    /// first, and no step starts until the guards drop. A worker deletion holds them from before it stops the pis until
    /// `archive_worker_sessions` has run, so no launch slips in between.
    pub(super) async fn hold_worker_sessions(&self, project: &Path, name: &str) -> HeldSessions {
        let mut keys: Vec<SessionKey> = self.records.in_worker(project, name).iter().map(|r| r.key).collect();
        keys.sort_unstable();
        let mut held = Vec::with_capacity(keys.len());
        for key in keys {
            held.push((key, self.records.lock_of(key).lock_owned().await));
        }
        HeldSessions(held)
    }

    /// Applies a deleted worker to its sessions (`CheckoutDeleted`), or deletes them with their pi files, under the
    /// locks `held` took. Their pis must have ended.
    pub(super) fn archive_worker_sessions(&self, name: &str, held: HeldSessions, sessions: WorkerSessions) {
        for (key, _guard) in held.0 {
            let Some(record) = self.records.get(key) else { continue };
            let outcome = match sessions {
                WorkerSessions::Archive => match self.record(key).map(|r| r.placement) {
                    Ok(Placement::Worker {
                        worker: WorkerPlacement::Archived { .. },
                    }) => Ok(()),
                    Ok(_) => self.transition(key, Event::CheckoutDeleted).map(|after| match after {
                        Some(_) => crate::log!("session {key}: archived: its worker {name} was deleted"),
                        None => crate::log!("session {key}: removed with its worker {name}"),
                    }),
                    Err(e) => Err(e),
                },
                WorkerSessions::Delete => {
                    let file = record.placement.file().cloned();
                    file.map_or(Ok(()), |f| remove_pi_file(&f))
                        .and_then(|()| self.forget(key))
                        .map(|()| crate::log!("session {key}: deleted with its worker {name}"))
                }
            };
            if let Err(e) = outcome {
                crate::log!("session {key}: {e}");
            }
        }
    }

    /// Renames a session in any state; a live one's pi gets the name too.
    pub async fn rename_session(&self, key: SessionKey, title: &str) -> Result<()> {
        let title = title.trim();
        if title.is_empty() {
            return Err(RouteError::WrongState {
                state: "any",
                message: "a title can't be empty".into(),
            });
        }
        self.update(key, |record| {
            record.title = Some(title.to_string());
            true
        })?;
        if let Some(handle) = self.session(key) {
            let (reply, rx) = tokio::sync::oneshot::channel();
            let command = SessionCmd::View {
                watcher: 0,
                command: ViewCommand::Rename {
                    name: title.to_string(),
                },
                reply,
            };
            if handle.tx.send(command).is_ok() {
                let _ = rx.await;
            }
        }
        Ok(())
    }

    /// pi's session file or name changed in a session's live pi: the record follows.
    pub(super) fn pi_identity(&self, key: SessionKey, identity: Identity) {
        if let Some(file) = identity.file
            && let Some(record) = self.records.get(key)
            && record.placement.file() != Some(&file)
        {
            match record.placement.lifecycle() {
                // The launch step records the file pi named; later switches move the session with it.
                Some(Lifecycle::Live { .. }) | Some(Lifecycle::Creating { step: Step::Prompt, .. }) => {
                    if let Err(e) = self.transition(key, Event::FileChanged { file }) {
                        crate::log!("session {key}: can't save pi's file: {e}");
                    }
                }
                Some(Lifecycle::Creating { .. } | Lifecycle::Failed { .. } | Lifecycle::Stopped { .. }) | None => {}
            }
        }
        if let Some(name) = identity.name {
            let saved = self.update(key, |record| {
                let changed = record.title.as_deref() != Some(&name);
                record.title = Some(name);
                changed
            });
            match saved {
                Ok(_) | Err(RouteError::Unknown { .. }) => {}
                Err(e) => crate::log!("session {key}: can't save pi's name: {e}"),
            }
        }
        if let Some(at) = identity.message_at {
            // It follows the conversation on screen: after `switch_session` to an older file, its newest message is
            // older, and that's the conversation's last activity now.
            let saved = self.update(key, |record| {
                let changed = record.message_at != Some(at);
                record.message_at = Some(at);
                changed
            });
            match saved {
                Ok(_) | Err(RouteError::Unknown { .. }) => {}
                Err(e) => crate::log!("session {key}: can't save its last message's time: {e}"),
            }
        }
    }

    /// A session's pi ended: a live session stops; a run in progress fails at its launch. Ended by the daemon's shutdown,
    /// the record stays as it was, so the next start resumes a live session (`Placement::at_start`); so does a live
    /// session whose pi exited by itself once the shutdown began, and one that exited just before it
    /// (`keep_shutdown_exits`). Ended for a restart, a live session goes straight to resuming on its file (a
    /// reconnecting client finds it starting), and its steps run now.
    pub(super) fn pi_ended(self: &Arc<Self>, key: SessionKey, end: session::PiEnd) {
        use session::{PiEnd, StopReason};
        let mut exits = lock(&self.exits);
        let Some(record) = self.records.get(key) else { return };
        let after = match (end, record.placement.lifecycle()) {
            (PiEnd::Stopped(StopReason::DaemonShutdown), _) => return,
            (_, Some(Lifecycle::Failed { .. } | Lifecycle::Stopped { .. }) | None) => return,
            (PiEnd::Stopped(StopReason::Restart), Some(Lifecycle::Live { .. })) => AfterEnd::Resume,
            // A run in progress fails at its launch, whatever ended it.
            (
                PiEnd::Stopped(StopReason::Requested | StopReason::Restart) | PiEnd::Exited,
                Some(Lifecycle::Creating { .. }),
            )
            | (PiEnd::Stopped(StopReason::Requested), Some(Lifecycle::Live { .. })) => AfterEnd::Stop,
            (PiEnd::Exited, Some(Lifecycle::Live { file })) => {
                match exits.exited(key, file.clone(), std::time::Instant::now()) {
                    ExitFate::Stop => AfterEnd::Stop,
                    ExitFate::Keep => {
                        crate::log!("session {key}: ended with the daemon's shutdown; resumes at the next start");
                        return;
                    }
                }
            }
        };
        match end {
            PiEnd::Exited => {}
            PiEnd::Stopped(_) => exits.forget(key),
        }
        let event = match after {
            AfterEnd::Stop => Event::PiEnded,
            AfterEnd::Resume => Event::PiRestarting,
        };
        if let Err(e) = self.transition(key, event) {
            crate::log!("session {key}: can't record its stop: {e}");
            return;
        }
        drop(exits);
        match after {
            AfterEnd::Stop => {}
            AfterEnd::Resume => {
                crate::log!("session {key}: resuming after its restart");
                let daemon = self.clone();
                tokio::spawn(async move {
                    let held = daemon.records.lock_of(key).lock_owned().await;
                    daemon.spawn_steps(key, None, held);
                });
            }
        }
    }

    /// Runs the session's steps in the background, holding its lock until they end. `approve` answers a new worker's
    /// protected files.
    fn spawn_steps(self: &Arc<Self>, key: SessionKey, approve: Option<Sha>, held: tokio::sync::OwnedMutexGuard<()>) {
        let daemon = self.clone();
        tokio::spawn(async move {
            if let Err(e) = daemon.run_steps(key, approve).await {
                crate::log!("session {key}: its steps stopped: {e}");
            }
            drop(held);
        });
    }

    /// The step a session's run is at, and whether it's a first run; `None` when no step runs.
    fn running_step(record: &Record) -> Option<(Step, bool)> {
        match &record.placement {
            Placement::Worker {
                worker:
                    WorkerPlacement::Pending {
                        status: PendingWorkerStatus::Creating { step },
                        ..
                    },
            } => Some((*step, true)),
            Placement::Source { .. } | Placement::Worker { .. } => match record.placement.lifecycle() {
                Some(Lifecycle::Creating { run, step }) => Some((*step, matches!(run, Run::First { .. }))),
                Some(Lifecycle::Live { .. } | Lifecycle::Failed { .. } | Lifecycle::Stopped { .. }) | None => None,
            },
        }
    }

    /// Runs the session's steps from its current one until it's live or a step fails.
    async fn run_steps(self: &Arc<Self>, key: SessionKey, mut approve: Option<Sha>) -> Result<()> {
        loop {
            let record = self.record(key)?;
            let Some((step, first_run)) = Self::running_step(&record) else {
                return Ok(());
            };
            crate::log!("session {key}: {} step", step.name());
            let outcome = self.run_step(&record, step, approve.take()).await;
            let record = self.record(key)?;
            let next = || match first_run {
                true => session::following_step(step, |s| record.needs(s)),
                false => None,
            };
            let event = match outcome {
                Ok(Done::Step) => Event::StepDone { next: next() },
                Ok(Done::Launched { file }) => Event::Launched { file, next: next() },
                Ok(Done::WorkerCreated { name }) => Event::WorkerCreated {
                    name,
                    next: next().unwrap_or(Step::Launch),
                },
                Ok(Done::CheckoutGone) => {
                    crate::log!("session {key}: its worker is gone");
                    Event::CheckoutDeleted
                }
                Err(error) => {
                    crate::log!("session {key}: {} step failed: {error}", step.name());
                    Event::StepFailed(error)
                }
            };
            match self.transition(key, event)? {
                Some(record) => match Self::running_step(&record) {
                    Some(_) => {}
                    None => {
                        if let Some(Lifecycle::Live { .. }) = record.placement.lifecycle() {
                            // The prompt is sent: the draft is done.
                            if first_run && let Some(draft) = self.drafts.of_session(key) {
                                self.drop_draft(&draft.key)?;
                            }
                            crate::log!("session {key}: live");
                        }
                        return Ok(());
                    }
                },
                None => return Ok(()),
            }
        }
    }

    async fn run_step(
        self: &Arc<Self>,
        record: &Record,
        step: Step,
        approve: Option<Sha>,
    ) -> std::result::Result<Done, StepError> {
        let timed = |after: Duration| StepError::TimedOut {
            step,
            after_secs: after.as_secs(),
        };
        match step {
            // Renamed while it waited (a failed title fixed by hand): nothing to make.
            Step::Title if record.title.is_some() => Ok(Done::Step),
            Step::Title => self.title_step(record).await.map(|()| Done::Step),
            Step::Worker => tokio::time::timeout(WORKER_TIMEOUT, self.worker_step(record, approve))
                .await
                .unwrap_or(Err(timed(WORKER_TIMEOUT))),
            Step::Launch => tokio::time::timeout(LAUNCH_TIMEOUT, self.launch_step(record))
                .await
                .unwrap_or(Err(timed(LAUNCH_TIMEOUT))),
            Step::Prompt => tokio::time::timeout(PROMPT_TIMEOUT, self.prompt_step(record))
                .await
                .unwrap_or(Err(timed(PROMPT_TIMEOUT)))
                .map(|()| Done::Step),
        }
    }

    /// The title from the draft, made in the project's source checkout in the session's mode.
    async fn title_step(&self, record: &Record) -> std::result::Result<(), StepError> {
        let prompt = self.drafts.of_session(record.key).map(|d| d.text).unwrap_or_default();
        // A prompt of images only has nothing to title: the title model takes text.
        let title = match prompt.trim().is_empty() {
            true => crate::pi::title::Title::named("Images"),
            false => self
                .title(&record.project, record.mode, &prompt)
                .await
                .map_err(|e| StepError::Title { message: e.to_string() })?,
        };
        // A title given meanwhile (a rename) wins.
        self.update(record.key, |current| {
            let unset = current.title.is_none();
            if unset {
                current.title = Some(title.as_str().to_string());
            }
            unset
        })
        .map(drop)
        .map_err(|e| StepError::Title { message: e.to_string() })
    }

    /// A new worker, named from the tracker item or the title.
    async fn worker_step(&self, record: &Record, approve: Option<Sha>) -> std::result::Result<Done, StepError> {
        let failed = |message: String| StepError::Worker {
            refusal: WorkerRefusal::Failed { message },
        };
        let naming = match (&record.item, &record.title) {
            (
                Some(TrackerItem {
                    reference: Some(reference),
                    title,
                    ..
                }),
                _,
            ) => Naming::Item { reference, title },
            (
                Some(TrackerItem {
                    reference: None, title, ..
                }),
                _,
            )
            | (None, Some(title)) => Naming::Title(title),
            (None, None) => return Err(failed("the session has no title to name its worker with".into())),
        };
        let slug = self
            .new_worker_name(&record.project, &naming)
            .map_err(|e| failed(e.to_string()))?;
        let request = crate::project::CreateRequest {
            source: record.project.clone(),
            name: slug.as_str().to_string(),
            label: record.title.clone(),
            item_id: record.item.as_ref().map(|item| item.id.to_string()),
            update: match approve {
                Some(target) => CreateUpdate::Approve { target },
                None => CreateUpdate::Ask,
            },
        };
        let worker = self
            .create_worker(request)
            .await
            .map_err(|refusal| StepError::Worker { refusal })?;
        let name = worker
            .path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .ok_or_else(|| failed(format!("{} has no name", worker.path.display())))?;
        Ok(Done::WorkerCreated { name })
    }

    /// pi in the session's checkout: new for a first run, on its file for a resume (or a first run pi saved). Done once
    /// pi names its session file.
    async fn launch_step(self: &Arc<Self>, record: &Record) -> std::result::Result<Done, StepError> {
        let Some(Lifecycle::Creating { run, .. }) = record.placement.lifecycle() else {
            return Err(StepError::Launch {
                message: "the session isn't launching".into(),
            });
        };
        let workspace = match record.workspace() {
            Some(workspace) if workspace.is_dir() => workspace,
            Some(_) | None => return Ok(Done::CheckoutGone),
        };
        let handle = match self.session(record.key) {
            Some(handle) => handle,
            None => {
                // A first run launches with its choice, also on the file pi saved before it failed; a resume keeps
                // the file's.
                let choice = match run {
                    Run::First { choice, .. } => choice.clone(),
                    Run::Resume { .. } => crate::pi::models::ModelChoice::default(),
                };
                let session = match run.file() {
                    Some(file) => {
                        if let Some(live) = self.live_with_file(&file.to_string_lossy(), record.key) {
                            return Err(StepError::FileInUse { session: live.key });
                        }
                        SessionArg::Resume(file.clone(), choice)
                    }
                    None => SessionArg::New(choice),
                };
                // pi's session is named with the session's title on every launch, so a rename made while it was
                // stopped holds.
                match self
                    .launch_in(&workspace, record.mode, session, record.key, record.title.clone())
                    .await
                {
                    Ok(handle) => handle,
                    Err(LaunchError::TrustNeeded(needed)) => return Err(StepError::TrustNeeded { needed: *needed }),
                    Err(e) => return Err(StepError::Launch { message: e.to_string() }),
                }
            }
        };
        // pi names its file in its first `get_state`, which the session task asks for at start.
        let deadline = tokio::time::Instant::now() + FILE_TIMEOUT;
        loop {
            if let Some(file) = handle.snapshot().file {
                return Ok(Done::Launched { file: file.into() });
            }
            if handle.tx.is_closed() {
                return Err(StepError::Launch {
                    message: "pi ended before it named its session file".into(),
                });
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(StepError::Launch {
                    message: "pi didn't name its session file".into(),
                });
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    /// The draft as pi's first prompt, its images with it, through the session's prompt queue; pi's answer decides it.
    async fn prompt_step(&self, record: &Record) -> std::result::Result<(), StepError> {
        let draft = self.drafts.of_session(record.key);
        let images = match &draft {
            Some(draft) => self
                .images_for_pi(&draft.key)
                .map_err(|e| StepError::Prompt { message: e.to_string() })?,
            None => Vec::new(),
        };
        let text = draft.map(|d| d.text).unwrap_or_default();
        let handle = self.session(record.key).ok_or_else(|| StepError::Prompt {
            message: "pi isn't running".into(),
        })?;
        let (reply, rx) = tokio::sync::oneshot::channel();
        let command = SessionCmd::View {
            watcher: 0,
            command: ViewCommand::Send {
                message: format!("piton:first:{}", record.key),
                text,
                images,
                mode: session::SendMode::Prompt,
            },
            reply,
        };
        handle.tx.send(command).map_err(|_| StepError::Prompt {
            message: "pi ended".into(),
        })?;
        match rx.await {
            Ok(Ok(_)) => Ok(()),
            Ok(Err(message)) => Err(StepError::Prompt { message }),
            Err(_) => Err(StepError::Prompt {
                message: "pi ended before answering".into(),
            }),
        }
    }

    /// Whether `file` (canonical) is a pi session file directly in the session folder of one of `project`'s checkouts.
    async fn is_project_session_file(&self, project: &Path, file: &Path) -> bool {
        let env = self.base_env.clone();
        let home = self.config().paths.home.clone();
        let trusted = crate::launch::resolve_workspace(project)
            .ok()
            .and_then(|ws| self.trust_state(&ws).ok())
            .is_some_and(|t| t.pi_trusts());
        let checkouts = self.checkouts_of(project);
        let file = file.to_path_buf();
        tokio::task::spawn_blocking(move || {
            checkouts.iter().any(|(_, path)| {
                let (folder, _) = crate::pi::sessions::folder(path, &env, &home, trusted);
                std::fs::canonicalize(&folder).is_ok_and(|folder| file.parent() == Some(folder.as_path()))
            }) && crate::pi::sessions::is_session_file(&file)
        })
        .await
        .unwrap_or(false)
    }
}

/// A saved session's placement when the daemon starts, `None` when it's removed: an active worker that's `gone`
/// takes `CheckoutDeleted` first (archived, so a live one isn't resumed in a missing folder; removed without a
/// conversation), then `Placement::at_start`.
fn at_start(placement: &Placement, gone: bool) -> Option<Placement> {
    let placement = match placement {
        Placement::Worker {
            worker: WorkerPlacement::Active { .. },
        } if gone => match placement.next(Event::CheckoutDeleted) {
            Ok(Next::State(archived)) => archived,
            Ok(Next::Removed) => return None,
            Err(_) => placement.clone(),
        },
        Placement::Source { .. } | Placement::Worker { .. } => placement.clone(),
    };
    Some(placement.at_start())
}

/// The route locks of a worker's sessions, held for a deletion (`hold_worker_sessions`).
pub(super) struct HeldSessions(Vec<(SessionKey, tokio::sync::OwnedMutexGuard<()>)>);

/// What a step that succeeded comes to.
enum Done {
    Step,
    /// pi runs, on this file.
    Launched {
        file: PathBuf,
    },
    WorkerCreated {
        name: String,
    },
    /// The session's worker is gone: the session is archived instead of failing.
    CheckoutGone,
}

/// Removes pi's session file; one that's already gone is fine.
fn remove_pi_file(file: &Path) -> Result<()> {
    match std::fs::remove_file(file) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(RouteError::State {
            message: format!("can't delete {}: {e}", file.display()),
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_start_archives_what_lost_its_clone_and_resumes_the_rest() {
        let file = || PathBuf::from("/s.jsonl");
        let active = |lifecycle| Placement::Worker {
            worker: WorkerPlacement::Active {
                name: "fix".into(),
                lifecycle,
            },
        };
        let archived = Placement::Worker {
            worker: WorkerPlacement::Archived {
                name: "fix".into(),
                file: file(),
            },
        };
        // A live session whose worker is gone is archived, not resumed.
        assert_eq!(
            at_start(&active(Lifecycle::Live { file: file() }), true),
            Some(archived.clone())
        );
        assert_eq!(
            at_start(
                &active(Lifecycle::Creating {
                    run: Run::first(Default::default()),
                    step: Step::Launch
                }),
                true
            ),
            None
        );
        // With its worker there, it resumes.
        assert_eq!(
            at_start(&active(Lifecycle::Live { file: file() }), false),
            Some(active(Lifecycle::Creating {
                run: Run::Resume { file: file() },
                step: Step::Launch
            }))
        );
        // The source and a pending worker have no worker to lose.
        let pending = Placement::Worker {
            worker: WorkerPlacement::Pending {
                status: PendingWorkerStatus::Failed {
                    step: Step::Worker,
                    error: StepError::Launch { message: "x".into() },
                },
                choice: Default::default(),
            },
        };
        assert_eq!(at_start(&pending, true), Some(pending.clone()));
        assert_eq!(at_start(&archived, true), Some(archived));
    }

    /// A shutdown keeps the pis that exited by themselves within the window before it, on the file each stopped on,
    /// but not an older exit or one whose pi ended some other way since; an exit after it began is kept at once.
    #[test]
    fn a_shutdown_keeps_the_exits_just_before_it() {
        let start = std::time::Instant::now();
        let at = |secs| start + Duration::from_secs(secs);
        let file = |name: &str| PathBuf::from(format!("/s/{name}.jsonl"));
        let mut exits = Exits::default();
        assert_eq!(exits.exited(1, file("old"), at(0)), ExitFate::Stop);
        assert_eq!(exits.exited(2, file("a"), at(15)), ExitFate::Stop);
        assert_eq!(exits.exited(3, file("b"), at(16)), ExitFate::Stop);
        exits.forget(3);
        // Exiting again replaces the earlier note.
        assert_eq!(exits.exited(2, file("a2"), at(17)), ExitFate::Stop);
        assert_eq!(exits.shut_down(at(20)), vec![(2, file("a2"))]);
        assert_eq!(exits.exited(4, file("c"), at(21)), ExitFate::Keep);
        assert!(exits.shut_down(at(22)).is_empty());
    }

    #[test]
    fn create_requests_parse() {
        let parse = |v: serde_json::Value| serde_json::from_value::<CreateRequest>(v).unwrap();
        assert!(matches!(
            parse(serde_json::json!({"draft": "d1"})),
            CreateRequest::Draft { draft } if draft.as_str() == "d1"
        ));
        assert!(matches!(
            parse(serde_json::json!({
                "target": {"kind": "new_session", "project": "/p", "checkout": {"kind": "new_worker"}},
                "text": "hi"
            })),
            CreateRequest::Direct { text, title: None, .. } if text == "hi"
        ));
        assert!(serde_json::from_value::<CreateRequest>(serde_json::json!({"draft": "a/b"})).is_err());
    }
}
