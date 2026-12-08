//! Reading a live session's context facts for its panel, off the session's task: its work item and pull requests (the
//! workflow's records, then the tracker and forge), what its checkout changes (Git), and its account's rate limits. A
//! read follows an event, never a timer: the session asks (`context_wanted`) when a watcher comes and when a run
//! settles; a write through the project's tracker or forge MCP server reports itself (`context_changed`); and while the
//! session is watched, a change to the workflow's records or the checkout's Git state does (`ContextWatch`). Reads are
//! debounced per session, run in the background, and handed back as `ContextFacts` and `ContextLimits`.
//!
//! The tracker and forge are read only while some app watches the session. Their answer is reused for a minute while it
//! covers every pull request listed; a write through their servers drops it. Between reads the last answer (or its
//! problem) stays. Nothing here runs for a session nobody watches.

use std::{
    collections::BTreeMap,
    sync::Arc,
    time::{Duration, Instant},
};

use super::{Daemon, lock};
use crate::session::{
    ContextWanted, SessionCmd, SessionKey,
    context::{BranchInfo, Facts, LimitsBox, Problem, PullRequest, Work, WorkItem},
};

/// How long a session's reads wait for more asks before they run.
const DEBOUNCE: Duration = Duration::from_secs(2);
/// How long the tracker and forge's answer is reused.
const LIVE_FOR: Duration = Duration::from_secs(60);

/// How long a project's parents (its Epics and parent Tasks, `project::work_parents`) are reused before they're read
/// again: the session list is rebuilt on every change, and a parent's Tasks change rarely.
const PARENTS_FOR: Duration = Duration::from_secs(5);

/// Each project's parents as last read, for the session list's groups.
#[derive(Default)]
pub struct ParentsCache {
    read: std::sync::Mutex<BTreeMap<std::path::PathBuf, (Instant, Vec<crate::project::ParentRecord>)>>,
}

impl ParentsCache {
    /// `source`'s parents, read again when the last read is older than [`PARENTS_FOR`].
    pub fn read(&self, source: &std::path::Path) -> Vec<crate::project::ParentRecord> {
        let mut read = lock(&self.read);
        match read.get(source) {
            Some((at, parents)) if at.elapsed() < PARENTS_FOR => parents.clone(),
            Some(_) | None => {
                let parents = crate::project::work_parents(source);
                read.insert(source.to_path_buf(), (Instant::now(), parents.clone()));
                parents
            }
        }
    }
}

/// Per session: whether a read is scheduled, the provider its limits follow, and the last live answer.
#[derive(Default)]
pub struct Reads {
    sessions: BTreeMap<SessionKey, SessionReads>,
}

#[derive(Default)]
struct SessionReads {
    scheduled: bool,
    watched: bool,
    provider: Option<String>,
    live: Option<(Instant, Live)>,
    /// Writes through the tracker or forge so far: a read stores its live answer only when none came since it began,
    /// so a read already running when a write lands can't put the old answer back.
    writes: u64,
    /// The resend scheduled for the earliest reset of the limits sent, so a window past it reads as reset: its
    /// generation, a newer one replacing it.
    reset_timer: u64,
    /// The files watched while some app watches the session.
    watch: Option<ContextWatch>,
}

impl SessionReads {
    /// The session asked for its context: says whether a read is to be scheduled. Nobody watching stops everything:
    /// no read, the reset timer's generation moves on (a pending one finds itself stale), and the next watcher gets
    /// fresh live facts.
    fn wanted(&mut self, wanted: ContextWanted) -> bool {
        self.watched = wanted.watched;
        self.provider = wanted.provider;
        match wanted.watched {
            false => {
                self.live = None;
                self.watch = None;
                self.reset_timer += 1;
                false
            }
            true => self.schedule(),
        }
    }

    /// Whether a read is to be scheduled now: one at a time.
    fn schedule(&mut self) -> bool {
        !std::mem::replace(&mut self.scheduled, true)
    }

    /// A write through the tracker or forge: their last answer is stale, and a read already running mustn't keep it.
    fn written(&mut self) {
        self.live = None;
        self.writes += 1;
    }

    /// A write through MCP server `server`, the project's tracker and forge going through `servers`: when it's one of
    /// them and an app watches, their answer is dropped. Says whether a read is to be scheduled.
    fn write_through(&mut self, server: &str, servers: &[String]) -> bool {
        if !self.watched || !servers.iter().any(|s| s == server) {
            return false;
        }
        self.written();
        self.schedule()
    }

    /// The live answer to reuse for `pulls`: one younger than [`LIVE_FOR`] that read every one of them.
    fn reusable(&self, pulls: &[u64]) -> Option<Live> {
        self.live
            .as_ref()
            .filter(|(at, live)| at.elapsed() < LIVE_FOR && pulls.iter().all(|p| live.pulls_read.contains(p)))
            .map(|(_, live)| live.clone())
    }

    /// Whether a reset timer of `generation` still applies when it fires.
    fn timer_current(&self, generation: u64) -> bool {
        self.watched && self.reset_timer == generation
    }
}

/// The last tracker and forge answer for a session.
#[derive(Clone, Default, Debug, PartialEq)]
struct Live {
    item: Option<crate::tracker::live::ItemState>,
    pulls: Vec<crate::tracker::live::PullStateNow>,
    /// The pull requests it asked about: a list with one it didn't is read again.
    pulls_read: Vec<u64>,
    problems: Vec<Problem>,
    at: u64,
}

impl Live {
    /// This read over the one before it: a role whose read failed keeps the previous read's values (its problem says
    /// why they're old); a role that answered replaces them.
    fn over(self, previous: Option<&Live>) -> Live {
        let failed = |role: crate::tracker::ListedRole| self.problems.iter().any(|p| p.role == role);
        let item = match (failed(crate::tracker::ListedRole::Tracker), previous) {
            (true, Some(previous)) => previous.item.clone(),
            (true, None) | (false, _) => self.item.clone(),
        };
        let pulls = match (failed(crate::tracker::ListedRole::Forge), previous) {
            (true, Some(previous)) => previous.pulls.clone(),
            (true, None) | (false, _) => self.pulls.clone(),
        };
        Live { item, pulls, ..self }
    }
}

impl Daemon {
    /// A session asked for its context.
    pub(super) fn context_wanted(self: &Arc<Self>, key: SessionKey, wanted: ContextWanted) {
        let watched = wanted.watched;
        let (schedule, unwatched_files) = {
            let mut reads = lock(&self.context_reads);
            let entry = reads.sessions.entry(key).or_default();
            let schedule = entry.wanted(wanted);
            (schedule, watched && entry.watch.is_none())
        };
        if unwatched_files {
            self.watch_context_files(key);
        }
        self.send_limits(key);
        if schedule {
            self.schedule_read(key);
        }
    }

    /// Starts watching the files a session's facts come from: its source's workflow records and its checkout's Git
    /// state. A watch that can't start leaves the session to its other events.
    fn watch_context_files(self: &Arc<Self>, key: SessionKey) {
        let Some(record) = self.records.get(key) else { return };
        let Some(workspace) = record.workspace() else { return };
        let daemon = Arc::downgrade(self);
        // notify calls back on its own thread, outside the runtime: the read is scheduled through the runtime's handle.
        let runtime = tokio::runtime::Handle::current();
        let watch = ContextWatch::start(&record.project, &workspace, move || {
            let daemon = daemon.clone();
            runtime.spawn(async move {
                if let Some(daemon) = daemon.upgrade() {
                    daemon.context_files_changed(key);
                }
            });
        });
        match watch {
            Ok(watch) => {
                let mut reads = lock(&self.context_reads);
                if let Some(entry) = reads.sessions.get_mut(&key).filter(|e| e.watched) {
                    entry.watch = Some(watch);
                }
            }
            Err(e) => crate::debug!("context of {}: can't watch its files: {e}", workspace.display()),
        }
    }

    /// A session ended: its reads go.
    pub(super) fn context_ended(&self, key: SessionKey) {
        lock(&self.context_reads).sessions.remove(&key);
    }

    /// A call through MCP server `server` that may have changed something succeeded in the session. When it's the
    /// project's tracker or forge server and an app watches, their answer is dropped and the facts are read again.
    pub fn context_changed(self: &Arc<Self>, key: SessionKey, server: String) {
        if !lock(&self.context_reads).sessions.get(&key).is_some_and(|r| r.watched) {
            return;
        }
        let Some(workspace) = self.records.get(key).and_then(|record| record.workspace()) else {
            return;
        };
        // The servers come from the project's configuration on disk: off the async runtime, then back on it to read.
        let daemon = self.clone();
        let runtime = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let config = daemon.config();
            let trust = |workspace: &crate::project::Workspace| daemon.trust_state(workspace);
            let context = crate::tracker::Context {
                config: &config,
                integrations: &daemon.integrations,
                base_env: &daemon.base_env,
                trust: &trust,
            };
            let servers = crate::tracker::role_servers(&context, &workspace)
                .map_err(|e| crate::debug!("context of {}: servers: {e}", workspace.display()))
                .unwrap_or_default();
            let schedule = {
                let mut reads = lock(&daemon.context_reads);
                match reads.sessions.get_mut(&key) {
                    Some(entry) => entry.write_through(&server, &servers),
                    None => false,
                }
            };
            if schedule {
                runtime.spawn(async move { daemon.schedule_read(key) });
            }
        });
    }

    /// A watched file changed: the session's facts are read again.
    fn context_files_changed(self: &Arc<Self>, key: SessionKey) {
        let schedule = {
            let mut reads = lock(&self.context_reads);
            match reads.sessions.get_mut(&key) {
                Some(entry) if entry.watched => entry.schedule(),
                Some(_) | None => false,
            }
        };
        if schedule {
            self.schedule_read(key);
        }
    }

    /// Reads the session's facts after the debounce.
    fn schedule_read(self: &Arc<Self>, key: SessionKey) {
        let daemon = self.clone();
        tokio::spawn(async move {
            tokio::time::sleep(DEBOUNCE).await;
            daemon.read_context(key).await;
        });
    }

    /// `[verbs]` changed: every live session picks its next runs' verbs from these.
    pub(super) fn verbs_changed(self: &Arc<Self>, verbs: &crate::session::runs::Verbs) {
        for session in lock(&self.sessions).values() {
            let _ = session.tx.send(SessionCmd::Verbs(verbs.clone()));
        }
    }

    /// `[zones]` changed: every live session zones its context window by the new thresholds, and every watched one
    /// gets its limits zoned again.
    pub(super) fn zones_changed(self: &Arc<Self>, zones: crate::config::ZonesConfig) {
        for session in lock(&self.sessions).values() {
            let _ = session.tx.send(SessionCmd::WindowZones(zones.window));
        }
        let watched: Vec<SessionKey> = lock(&self.context_reads)
            .sessions
            .iter()
            .filter(|(_, r)| r.watched)
            .map(|(k, _)| *k)
            .collect();
        for session in watched {
            self.send_limits(session);
        }
    }

    /// A session's report of its account's limits: kept, and every watched session of that account gets them.
    pub(super) fn limits_reported(self: &Arc<Self>, key: SessionKey, report: crate::session::limits::Report) {
        let changed = lock(&self.limits).report(key, report);
        if changed {
            let watched: Vec<SessionKey> = lock(&self.context_reads)
                .sessions
                .iter()
                .filter(|(_, r)| r.watched)
                .map(|(k, _)| *k)
                .collect();
            for session in watched {
                self.send_limits(session);
            }
        }
    }

    /// Sends a session the limits box its panel shows now, and, while it's watched, again when the earliest window it
    /// shows in use passes its reset time, so that window then reads as reset.
    fn send_limits(self: &Arc<Self>, key: SessionKey) {
        let (provider, watched) = lock(&self.context_reads)
            .sessions
            .get(&key)
            .map_or((None, false), |r| (r.provider.clone(), r.watched));
        let config = self.config();
        let home = config.paths.home.clone();
        let zones = config.zones.limits;
        let now = crate::session::now_ms();
        let limits = provider.and_then(|provider| {
            let store = lock(&self.limits);
            let (kept, scope) = store.for_session(key, &provider)?;
            Some(LimitsBox {
                provider: kept.report.provider.clone(),
                five_hour: kept.report.five_hour.map(|w| w.at(now, zones)),
                weekly: kept.report.weekly.map(|w| w.at(now, zones)),
                at: kept.report.at,
                from_session: kept.session,
                scope: scope.map(|s| s.label(&home)),
            })
        });
        let next_reset = limits.as_ref().and_then(|box_| {
            [&box_.five_hour, &box_.weekly]
                .into_iter()
                .flatten()
                .filter_map(|window| match window {
                    crate::session::limits::WindowNow::Used { resets_at, .. } => *resets_at,
                    crate::session::limits::WindowNow::Reset { .. } => None,
                })
                .min()
        });
        if let Some(handle) = self.session(key) {
            let _ = handle.tx.send(SessionCmd::ContextLimits(limits));
        }
        if let (true, Some(reset)) = (watched, next_reset) {
            let generation = {
                let mut reads = lock(&self.context_reads);
                let Some(entry) = reads.sessions.get_mut(&key) else {
                    return;
                };
                entry.reset_timer += 1;
                entry.reset_timer
            };
            let wait = Duration::from_millis(reset.saturating_mul(1000).saturating_sub(now) + 1000);
            let daemon = self.clone();
            tokio::spawn(async move {
                tokio::time::sleep(wait).await;
                let current = lock(&daemon.context_reads)
                    .sessions
                    .get(&key)
                    .is_some_and(|r| r.timer_current(generation));
                if current {
                    daemon.send_limits(key);
                }
            });
        }
    }

    /// Reads a session's facts and hands them to it.
    async fn read_context(self: Arc<Self>, key: SessionKey) {
        let watched = {
            let mut reads = lock(&self.context_reads);
            let Some(entry) = reads.sessions.get_mut(&key) else {
                return;
            };
            entry.scheduled = false;
            entry.watched
        };
        if !watched {
            return;
        }
        let Some(record) = self.records.get(key) else { return };
        let Some(workspace) = record.workspace() else { return };
        let item = record.item.clone();
        let source = record.project.clone();
        let base = worker_base(&workspace, &source);
        // Git and the records off the async runtime: they're file reads and short processes.
        let local = {
            let (workspace, source, item, base) = (workspace.clone(), source.clone(), item.clone(), base.clone());
            tokio::task::spawn_blocking(move || {
                let work = item
                    .as_ref()
                    .and_then(|item| crate::project::work_for(&source, &item.id));
                let branch = crate::project::diff::branch(&workspace);
                let diff = base.as_deref().and_then(|base| {
                    crate::project::diff::read(&workspace, base)
                        .map_err(|e| crate::debug!("context of {}: diff: {e}", workspace.display()))
                        .ok()
                });
                (work, branch, diff)
            })
            .await
            .unwrap_or_default()
        };
        let (work_record, branch, diff) = local;
        let pulls: Vec<u64> = work_record
            .as_ref()
            .map(|w| w.pull_requests.iter().map(|p| p.number).collect())
            .unwrap_or_default();
        // The cached answer when it read every listed PR; otherwise a new read, kept only when no write came during it.
        let (cached, writes) = {
            let reads = lock(&self.context_reads);
            let entry = reads.sessions.get(&key);
            (entry.and_then(|e| e.reusable(&pulls)), entry.map_or(0, |e| e.writes))
        };
        let live = match cached {
            Some(live) => live,
            None => {
                let read = self
                    .read_live(&workspace, item.as_ref().map(|i| i.id.as_str()), &pulls)
                    .await;
                let mut reads = lock(&self.context_reads);
                let entry = reads.sessions.get_mut(&key);
                let live = read.over(entry.as_ref().and_then(|e| e.live.as_ref()).map(|(_, l)| l));
                if let Some(entry) = entry.filter(|e| e.writes == writes) {
                    entry.live = Some((Instant::now(), live.clone()));
                }
                live
            }
        };
        let work = item.map(|item| Work {
            item: WorkItem {
                reference: item.reference.clone(),
                title: item.title.clone(),
                url: live.item.as_ref().and_then(|s| s.url.clone()),
                status: live.item.as_ref().and_then(|s| s.status.clone()),
                phase: live.item.as_ref().and_then(|s| s.phase.clone()),
            },
            plan: work_record.as_ref().and_then(|w| w.plan.clone()),
            pull_requests: work_record
                .as_ref()
                .map(|w| {
                    w.pull_requests
                        .iter()
                        .map(|p| {
                            let now = live.pulls.iter().find(|s| s.number == p.number);
                            PullRequest {
                                number: p.number,
                                url: p.url.clone(),
                                child: p.child.clone(),
                                state: now.map(|s| s.state),
                                checks: now.and_then(|s| s.checks),
                            }
                        })
                        .collect()
                })
                .unwrap_or_default(),
            branch: branch_info(branch, base.clone()),
        });
        let facts = Facts {
            work,
            // Nothing would ship: no box.
            diff: diff.filter(|d| d.files > 0),
            checked_at: (live.at > 0).then_some(live.at),
            problems: live.problems.clone(),
        };
        if let Some(handle) = self.session(key) {
            let _ = handle.tx.send(SessionCmd::ContextFacts(Box::new(facts)));
        }
    }

    async fn read_live(&self, workspace: &std::path::Path, item: Option<&str>, pulls: &[u64]) -> Live {
        if item.is_none() && pulls.is_empty() {
            return Live::default();
        }
        let pulls_read = pulls.to_vec();
        let config = self.config();
        let trust = |workspace: &crate::project::Workspace| self.trust_state(workspace);
        let context = crate::tracker::Context {
            config: &config,
            integrations: &self.integrations,
            base_env: &self.base_env,
            trust: &trust,
        };
        let read = crate::tracker::live::read(&context, workspace, item, pulls).await;
        for (role, message) in &read.problems {
            crate::log!("context of {}: {role:?}: {message}", workspace.display());
        }
        Live {
            item: read.item,
            pulls: read.pulls,
            pulls_read,
            problems: read
                .problems
                .into_iter()
                .map(|(role, message)| Problem { role, message })
                .collect(),
            at: crate::session::now_ms(),
        }
    }
}

/// The files a watched session's facts come from, watched while some app watches it: the source's workflow records
/// (`.piton/.local/`, where a PR, a part, or a plan is recorded), and the checkout's Git state (`HEAD` and `index` in
/// its Git directory, `refs/` and `packed-refs` in the common one, from `git rev-parse`, so a linked worktree is
/// watched where its files are). Git's lock files are left out, so the daemon's own Git reads never set it off; its
/// objects and logs aren't watched. Dropping it stops the watch.
struct ContextWatch {
    _watcher: notify::RecommendedWatcher,
}

impl ContextWatch {
    fn start(
        source: &std::path::Path,
        checkout: &std::path::Path,
        changed: impl Fn() + Send + 'static,
    ) -> Result<Self, String> {
        use notify::{RecursiveMode, Watcher};
        let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            if let Ok(event) = event
                && event.paths.iter().any(|path| relevant(path))
            {
                changed();
            }
        })
        .map_err(|e| e.to_string())?;
        let mut watched = 0;
        // The records where they are (`.piton/.local` is often a link into another checkout's); before a first Task
        // creates them, the project's `.piton/`, so their creation is seen. The project folder itself is never watched
        // (a recursive watch of a whole checkout is costly); its `.piton/` created later is picked up at the next watch.
        let records = source.join(crate::project::SHARED_PATH);
        let records_root = records
            .canonicalize()
            .ok()
            .or_else(|| Some(source.join(crate::config::PITON_DIR)).filter(|dir| dir.is_dir()));
        if let Some(root) = records_root {
            watcher
                .watch(&root, RecursiveMode::Recursive)
                .map_err(|e| e.to_string())?;
            watched += 1;
        }
        if let Some((git_dir, common_dir)) = crate::project::diff::git_dirs(checkout) {
            // The Git directory itself, not recursively: HEAD and the index change there. Refs in the common one.
            watcher
                .watch(&git_dir, RecursiveMode::NonRecursive)
                .map_err(|e| e.to_string())?;
            if common_dir != git_dir {
                watcher
                    .watch(&common_dir, RecursiveMode::NonRecursive)
                    .map_err(|e| e.to_string())?;
            }
            let refs = common_dir.join("refs");
            if refs.exists() {
                watcher
                    .watch(&refs, RecursiveMode::Recursive)
                    .map_err(|e| e.to_string())?;
            }
            watched += 1;
        }
        match watched {
            0 => Err("no workflow records or Git directory to watch".into()),
            _ => Ok(Self { _watcher: watcher }),
        }
    }
}

/// Whether a changed path is one a session's facts follow: a workflow record (an entity's `metadata.json` or
/// `resource-ids.json`), or Git's `HEAD`, `index`, refs, and `packed-refs`. Lock files (Git's `index.lock`, a ref's
/// `.lock`) never count, nor does the rest of an entity's folder (its notes, reviews, scratch files), which the panel
/// doesn't read.
fn relevant(path: &std::path::Path) -> bool {
    if path.extension().is_some_and(|ext| ext == "lock") {
        return false;
    }
    match path.file_name().and_then(|name| name.to_str()) {
        Some("HEAD" | "index" | "packed-refs" | "metadata.json" | "resource-ids.json") => true,
        Some(_) | None => path.to_string_lossy().contains("/refs/"),
    }
}

/// The branch row: the checked-out branch flowing into its target. None on a detached HEAD, without a target, and for a
/// branch that is its own target (a worker back on `main` after shipping).
fn branch_info(branch: Option<String>, target: Option<String>) -> Option<BranchInfo> {
    match (branch, target) {
        (Some(name), Some(target)) if name != target => Some(BranchInfo { name, target }),
        (Some(_) | None, Some(_) | None) => None,
    }
}

/// The branch a checkout's work is measured against: a worker's recorded base, else the source's default branch.
fn worker_base(workspace: &std::path::Path, source: &std::path::Path) -> Option<String> {
    match crate::project::worker_info(workspace) {
        Ok(info) => Some(info.base.branch().to_string()),
        Err(_) => crate::project::diff::default_branch(source),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        session::context::{Checks, PullState},
        tracker::{
            ListedRole,
            live::{ItemState, PullStateNow},
        },
    };

    fn answered() -> Live {
        Live {
            item: Some(ItemState {
                url: Some("https://github.com/me/app/issues/514".into()),
                status: Some("In Progress".into()),
                phase: Some("Execution".into()),
            }),
            pulls: vec![PullStateNow {
                number: 563,
                state: PullState::Open,
                checks: Some(Checks::Passing),
            }],
            pulls_read: vec![563],
            problems: vec![],
            at: 1,
        }
    }

    fn failed(role: ListedRole) -> Problem {
        Problem {
            role,
            message: "timed out".into(),
        }
    }

    /// A role whose read failed keeps the last good values, with its problem and the new time; one that answered
    /// replaces them, even with nothing (an item the tracker no longer has).
    #[test]
    fn a_failed_read_keeps_the_last_good_values() {
        let previous = answered();
        let tracker_down = Live {
            problems: vec![failed(ListedRole::Tracker)],
            at: 2,
            pulls: vec![],
            pulls_read: vec![563],
            item: None,
        };
        let merged = tracker_down.over(Some(&previous));
        assert_eq!(merged.item, previous.item, "the tracker's Status kept");
        assert_eq!(merged.pulls, vec![], "the forge answered: its (empty) answer stands");
        assert_eq!((merged.at, merged.problems.len()), (2, 1));

        let both_down = Live {
            problems: vec![failed(ListedRole::Tracker), failed(ListedRole::Forge)],
            at: 3,
            ..Live::default()
        };
        let merged = both_down.over(Some(&previous));
        assert_eq!(
            (merged.item, merged.pulls),
            (previous.item.clone(), previous.pulls.clone())
        );

        let first_read_failed = Live {
            problems: vec![failed(ListedRole::Forge)],
            ..Live::default()
        };
        assert_eq!(
            first_read_failed.clone().over(None),
            first_read_failed,
            "nothing to keep"
        );
        assert_eq!(
            answered().over(Some(&both_down_values())),
            answered(),
            "an answer replaces"
        );
    }

    /// The last watcher leaving stops the session's reads: a pending reset timer is stale when it fires, the live cache
    /// is gone, and a new watcher schedules a read again.
    #[test]
    fn unwatching_stops_the_reset_timer_and_the_reads() {
        let watched = |watched| ContextWanted {
            watched,
            provider: Some("claude-code".into()),
        };
        let mut reads = SessionReads::default();
        assert!(reads.wanted(watched(true)), "the first ask schedules a read");
        assert!(!reads.wanted(watched(true)), "one at a time");
        reads.scheduled = false;
        reads.live = Some((Instant::now(), answered()));
        reads.reset_timer += 1;
        let generation = reads.reset_timer;
        assert!(reads.timer_current(generation));
        assert!(!reads.wanted(watched(false)), "nobody watches: no read");
        assert!(!reads.timer_current(generation), "the pending timer is stale");
        assert_eq!(reads.live, None, "the next watcher gets fresh live facts");
        assert!(reads.wanted(watched(true)));
    }

    fn both_down_values() -> Live {
        Live {
            item: Some(ItemState::default()),
            ..Live::default()
        }
    }

    /// The cached answer is reused only for the PRs it read: a newly listed PR, and a write through the tracker or forge,
    /// each read again. A read already running when the write lands mustn't keep its answer.
    #[test]
    fn the_live_answer_is_reused_only_while_it_covers_the_list_and_no_write_came() {
        let mut reads = SessionReads {
            live: Some((Instant::now(), answered())),
            ..SessionReads::default()
        };
        assert_eq!(reads.reusable(&[563]), Some(answered()));
        assert_eq!(reads.reusable(&[]), Some(answered()), "an item alone: still covered");
        assert_eq!(reads.reusable(&[563, 570]), None, "#570 is new: read again");

        let before = reads.writes;
        reads.written();
        assert_eq!(reads.reusable(&[563]), None, "a write drops it");
        assert_ne!(
            reads.writes, before,
            "a read that began before the write sees it moved and keeps nothing"
        );

        reads.live = Some((Instant::now() - LIVE_FOR - Duration::from_secs(1), answered()));
        assert_eq!(reads.reusable(&[563]), None, "older than a minute");
    }

    /// Only a write through the project's tracker or forge server drops their answer and reads again, and only while an
    /// app watches; a write through another server changes nothing.
    #[test]
    fn only_the_tracker_and_forge_servers_writes_read_again() {
        let servers = vec!["linear".to_string(), "github".to_string()];
        let watched = || SessionReads {
            watched: true,
            live: Some((Instant::now(), answered())),
            ..SessionReads::default()
        };
        let mut other = watched();
        assert!(!other.write_through("browser", &servers), "another server: no read");
        assert_eq!(other.reusable(&[563]), Some(answered()), "its answer stays");

        for server in ["linear", "github"] {
            let mut reads = watched();
            assert!(reads.write_through(server, &servers), "{server}: a read");
            assert_eq!(reads.reusable(&[563]), None, "{server}: the answer is dropped");
        }

        let mut unwatched = SessionReads {
            live: Some((Instant::now(), answered())),
            ..SessionReads::default()
        };
        assert!(!unwatched.write_through("github", &servers), "nobody watches: nothing");
    }

    /// No branch row for a branch flowing into itself (a worker back on `main` after shipping), a detached HEAD, or an
    /// unknown target.
    #[test]
    fn the_branch_row_needs_a_branch_other_than_its_target() {
        let row = |branch: Option<&str>, target: Option<&str>| {
            branch_info(branch.map(str::to_string), target.map(str::to_string)).map(|b| (b.name, b.target))
        };
        assert_eq!(
            row(Some("571-fix"), Some("main")),
            Some(("571-fix".into(), "main".into()))
        );
        assert_eq!(row(Some("main"), Some("main")), None);
        assert_eq!(row(None, Some("main")), None);
        assert_eq!(row(Some("571-fix"), None), None);
    }

    /// The watch follows the records and Git's HEAD, index, and refs, never Git's lock files or its objects.
    #[test]
    fn only_the_files_the_facts_come_from_count() {
        use std::path::Path;
        let records = format!("/p/{}/tasks/571", crate::project::SHARED_PATH);
        assert!(relevant(Path::new(&format!("{records}/metadata.json"))));
        assert!(relevant(Path::new(&format!("{records}/resource-ids.json"))));
        assert!(
            !relevant(Path::new(&format!("{records}/notes.md"))),
            "what the panel doesn't read"
        );
        assert!(!relevant(Path::new(&format!(
            "{records}/reviews/final-001/agent.jsonl"
        ))));
        assert!(relevant(Path::new("/p/.git/HEAD")));
        assert!(relevant(Path::new("/p/.git/index")));
        assert!(relevant(Path::new("/p/.git/refs/heads/main")));
        assert!(relevant(Path::new("/p/.git/packed-refs")));
        assert!(
            !relevant(Path::new("/p/.git/index.lock")),
            "the daemon's own reads mustn't set it off"
        );
        assert!(!relevant(Path::new("/p/.git/refs/heads/main.lock")));
        assert!(!relevant(Path::new("/p/.git/objects/ab/cdef")));
        assert!(!relevant(Path::new("/p/.git/FETCH_HEAD")));
    }
}
