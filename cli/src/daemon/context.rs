//! Reading a live session's context facts for its panel, off the session's task: its work item and pull requests (the
//! work relations, with their kept state, which a live read of the tracker and forge refreshes), what its checkout
//! changes (Git), and its account's rate limits. A read follows an event, never a timer: the session asks
//! (`context_wanted`) when a watcher comes and when a run settles; a write through the project's tracker or forge MCP
//! server reports itself (`context_changed`); a relation a session's workflow tools record does
//! (`Daemon::relations_changed`); and while the session is watched, a change to the checkout's Git state does
//! (`ContextWatch`). Reads are debounced per session, run in the background, and handed back as `ContextFacts` and
//! `ContextLimits`.
//!
//! The tracker and forge are read only while some app watches the session. What a read finds is kept in the relations
//! (`Source::Read`); the panel shows what's kept. A session's last read is reused for a minute while it covered every
//! pull request listed; a write through the tracker's or forge's servers drops it. A role whose read failed writes
//! nothing, so the kept values stay, with its problem. Nothing here runs for a session nobody watches.

use std::{
    collections::BTreeMap,
    sync::Arc,
    time::{Duration, Instant},
};

use super::{Daemon, lock};
use crate::{
    relations::{TrackerItem, WorkRecord},
    session::{
        ContextWanted, SessionCmd, SessionKey,
        context::{BranchInfo, Facts, LimitsBox, Problem, PullRequest, Work, WorkItem},
    },
};

/// How long a session's reads wait for more asks before they run.
const DEBOUNCE: Duration = Duration::from_secs(2);
/// How long a session's last live read is reused.
const LIVE_FOR: Duration = Duration::from_secs(60);

/// Per session: whether a read is scheduled, the provider its limits follow, and its last live read.
#[derive(Default)]
pub struct Reads {
    sessions: BTreeMap<SessionKey, SessionReads>,
}

#[derive(Default)]
struct SessionReads {
    scheduled: bool,
    watched: bool,
    provider: Option<String>,
    live: Option<(Instant, LastRead)>,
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

    /// The live read to reuse for `pulls`: one younger than [`LIVE_FOR`] that read every one of them.
    fn reusable(&self, pulls: &[u64]) -> Option<LastRead> {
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

/// A session's last live read of the tracker and forge: what it found is in the relations; this is what it covered,
/// what failed, and when.
#[derive(Clone, Default, Debug, PartialEq)]
struct LastRead {
    /// The pull requests it asked about: a list with one it didn't is read again.
    pulls_read: Vec<u64>,
    problems: Vec<Problem>,
    /// Unix ms.
    at: u64,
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

    /// Starts watching the files a session's facts come from: its checkout's Git state. A watch that can't start leaves
    /// the session to its other events.
    fn watch_context_files(self: &Arc<Self>, key: SessionKey) {
        let Some(record) = self.records.get(key) else { return };
        let Some(workspace) = record.workspace() else { return };
        let daemon = Arc::downgrade(self);
        // notify calls back on its own thread, outside the runtime: the read is scheduled through the runtime's handle.
        let runtime = tokio::runtime::Handle::current();
        let watch = ContextWatch::start(&workspace, move || {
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
            let servers = {
                let config = daemon.config();
                let reads = daemon.tracker_reads();
                let context = daemon.tracker_context(&config, &reads);
                crate::tracker::role_servers(&context, &workspace)
                    .map_err(|e| crate::debug!("context of {}: servers: {e}", workspace.display()))
                    .unwrap_or_default()
            };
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

    /// A relation was recorded in `source`: every watched session there reads its facts again.
    pub(super) fn context_relations_changed(self: &Arc<Self>, source: &std::path::Path) {
        let watched: Vec<SessionKey> = lock(&self.context_reads)
            .sessions
            .iter()
            .filter(|(_, r)| r.watched)
            .map(|(k, _)| *k)
            .collect();
        for key in watched {
            if self.records.get(key).is_some_and(|record| record.project == source) {
                self.context_files_changed(key);
            }
        }
    }

    /// A watched file changed, or a relation was recorded: the session's facts are read again.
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
        // The relations, Git, and the tracker's names off the async runtime: short reads and processes.
        let local = {
            let daemon = self.clone();
            let (workspace, source, item) = (workspace.clone(), source.clone(), item.clone());
            tokio::task::spawn_blocking(move || {
                let base = daemon.worker_base(&workspace, &source);
                let work = item.as_ref().and_then(|item| daemon.work(&source, &item.id));
                let branch = crate::project::diff::branch(&workspace);
                let diff = base.as_deref().and_then(|base| {
                    crate::project::diff::read(&workspace, base)
                        .map_err(|e| crate::debug!("context of {}: diff: {e}", workspace.display()))
                        .ok()
                });
                let config = daemon.config();
                let reads = daemon.tracker_reads();
                let names = crate::tracker::live::names(&daemon.tracker_context(&config, &reads), &workspace);
                (work, branch, base, diff, names)
            })
            .await
        };
        let Ok((work_record, branch, base, diff, names)) = local else {
            return;
        };
        let pulls: Vec<u64> = work_record
            .as_ref()
            .map(|w| w.pull_requests.iter().map(|p| p.number).collect())
            .unwrap_or_default();
        // The last read when it covered every listed PR; otherwise a new one, kept only when no write came during it.
        let (cached, writes) = {
            let reads = lock(&self.context_reads);
            let entry = reads.sessions.get(&key);
            (entry.and_then(|e| e.reusable(&pulls)), entry.map_or(0, |e| e.writes))
        };
        let last = match cached {
            Some(last) => last,
            None => {
                let read = self.read_live(&workspace, item.as_ref(), &pulls).await;
                let current = lock(&self.context_reads)
                    .sessions
                    .get(&key)
                    .is_some_and(|e| e.writes == writes);
                // A write through the tracker or forge landed while it ran: its answer may be older than the write.
                if current {
                    self.keep_read(item.as_ref(), read.live, read.last.at);
                }
                let mut reads = lock(&self.context_reads);
                if let Some(entry) = reads.sessions.get_mut(&key).filter(|e| e.writes == writes) {
                    entry.live = Some((Instant::now(), read.last.clone()));
                }
                read.last
            }
        };
        // What's kept now, the read's answer included.
        let work_record = match &item {
            Some(item) => {
                let daemon = self.clone();
                let (source, id) = (source.clone(), item.id.clone());
                tokio::task::spawn_blocking(move || daemon.work(&source, &id))
                    .await
                    .unwrap_or(work_record)
            }
            None => work_record,
        };
        let kept = match &item {
            Some(item) => {
                let daemon = self.clone();
                let id = item.id.clone();
                tokio::task::spawn_blocking(move || daemon.kept_item(&id))
                    .await
                    .ok()
                    .flatten()
            }
            None => None,
        };
        let work = item.map(|item| work_box(&item, kept, work_record, names.as_ref(), branch_info(branch, base)));
        let facts = Facts {
            work,
            // Nothing would ship: no box.
            diff: diff.filter(|d| d.files > 0),
            checked_at: (last.at > 0).then_some(last.at),
            problems: last.problems.clone(),
        };
        if let Some(handle) = self.session(key) {
            let _ = handle.tx.send(SessionCmd::ContextFacts(Box::new(facts)));
        }
    }

    /// Reads the tracker and forge for `item` and `pulls`, as the session's workspace reaches them.
    async fn read_live(&self, workspace: &std::path::Path, item: Option<&TrackerItem>, pulls: &[u64]) -> LiveRead {
        let at = crate::session::now_ms();
        if item.is_none() && pulls.is_empty() {
            return LiveRead::default();
        }
        let config = self.config();
        let reads = self.tracker_reads();
        let context = self.tracker_context(&config, &reads);
        let id = item.map(|item| item.id.to_string());
        let read = crate::tracker::live::read(&context, workspace, id.as_deref(), pulls).await;
        for (role, message) in &read.problems {
            crate::log!("context of {}: {role:?}: {message}", workspace.display());
        }
        LiveRead {
            last: LastRead {
                pulls_read: pulls.to_vec(),
                problems: read
                    .problems
                    .iter()
                    .map(|(role, message)| Problem {
                        role: *role,
                        message: message.clone(),
                    })
                    .collect(),
                at,
            },
            live: read,
        }
    }

    /// Keeps what a live read found: the item's facts, Status, and Phase, and each recorded pull request's state and
    /// checks. A role that failed found nothing, so what's kept stays.
    fn keep_read(&self, item: Option<&TrackerItem>, live: crate::tracker::live::Live, at: u64) {
        if let (Some(item), Some(state)) = (item, live.item) {
            let facts = TrackerItem {
                url: state.url.or_else(|| item.url.clone()),
                ..item.clone()
            };
            self.item_read(&facts, state.status, state.phase, at);
        }
        if let Some((repository, pulls)) = live.pulls {
            self.pulls_read(
                &repository,
                pulls.into_iter().map(|p| (p.number, p.state, p.checks)),
                at,
            );
        }
    }

    /// A checkout's base: a worker's recorded base, else the source's default branch.
    fn worker_base(&self, workspace: &std::path::Path, source: &std::path::Path) -> Option<String> {
        match self.worker_info(workspace) {
            Ok(info) => Some(info.base.branch().to_string()),
            Err(_) => crate::project::diff::default_branch(source),
        }
    }
}

/// A live read: what the tracker and forge answered, and what it covered.
#[derive(Default)]
struct LiveRead {
    live: crate::tracker::live::Live,
    last: LastRead,
}

/// The Work box for `item`: its kept Status and Phase as the tracker names them, its plan, and its pull requests with
/// their kept state and checks.
fn work_box(
    item: &TrackerItem,
    kept: Option<crate::relations::ItemView>,
    record: Option<WorkRecord>,
    names: Option<&crate::tracker::live::Names>,
    branch: Option<BranchInfo>,
) -> Work {
    let (url, status, phase) = match kept {
        Some(view) => (view.item.url, view.status, view.phase),
        None => (item.url.clone(), None, None),
    };
    let record = record.unwrap_or_default();
    Work {
        item: WorkItem {
            reference: item.reference.clone(),
            title: item.title.clone(),
            url,
            status: names.and_then(|names| status.map(|kept| names.status(&item.id, &kept.value))),
            phase: names.and_then(|names| phase.and_then(|kept| kept.value).and_then(|phase| names.phase(phase))),
        },
        plan: record.plan,
        pull_requests: record
            .pull_requests
            .into_iter()
            .map(|p| PullRequest {
                number: p.number,
                url: p.url,
                child: p.child,
                state: p.state.map(|kept| kept.value),
                checks: p.checks.and_then(|kept| kept.value),
            })
            .collect(),
        branch,
    }
}

/// The files a watched session's facts come from, watched while some app watches it: the checkout's Git state (`HEAD`
/// and `index` in its Git directory, `refs/` and `packed-refs` in the common one, from `git rev-parse`, so a linked
/// worktree is watched where its files are). Git's lock files are left out, so the daemon's own Git reads never set it
/// off; its objects and logs aren't watched. The work relations aren't files: recording one reads again
/// (`Daemon::relations_changed`). Dropping it stops the watch.
struct ContextWatch {
    _watcher: notify::RecommendedWatcher,
}

impl ContextWatch {
    fn start(checkout: &std::path::Path, changed: impl Fn() + Send + 'static) -> Result<Self, String> {
        use notify::{RecursiveMode, Watcher};
        let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            if let Ok(event) = event
                && event.paths.iter().any(|path| relevant(path))
            {
                changed();
            }
        })
        .map_err(|e| e.to_string())?;
        let (git_dir, common_dir) = crate::project::diff::git_dirs(checkout).ok_or("no Git directory to watch")?;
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
        Ok(Self { _watcher: watcher })
    }
}

/// Whether a changed path is one a session's facts follow: Git's `HEAD`, `index`, refs, and `packed-refs`. Lock files
/// (Git's `index.lock`, a ref's `.lock`) never count.
fn relevant(path: &std::path::Path) -> bool {
    if path.extension().is_some_and(|ext| ext == "lock") {
        return false;
    }
    match path.file_name().and_then(|name| name.to_str()) {
        Some("HEAD" | "index" | "packed-refs") => true,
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        relations::{ItemStatus, ItemView, Kept, Lifecycle, Phase, RecordedPull, Repository, Source},
        session::context::{Checks, PullState},
    };

    fn answered() -> LastRead {
        LastRead {
            pulls_read: vec![563],
            problems: vec![],
            at: 1,
        }
    }

    fn kept<T>(value: T) -> Kept<T> {
        Kept {
            value,
            source: Source::Read,
            at: 1,
        }
    }

    /// The Work box shows what's kept: the Status and Phase as the tracker names them (an unmapped Status as found),
    /// the item's URL as last seen, and each PR's state and checks. Nothing kept yet shows none.
    #[test]
    fn the_work_box_shows_the_kept_state_by_the_trackers_names() {
        let item = TrackerItem {
            id: "github:me/app#514".parse().unwrap(),
            reference: Some("#514".into()),
            title: "Fix".into(),
            url: None,
        };
        let names = crate::tracker::live::tests::names();
        let names = Some(&names);
        let view = ItemView {
            item: TrackerItem {
                url: Some("https://github.com/me/app/issues/514".into()),
                ..item.clone()
            },
            status: Some(kept(ItemStatus::Lifecycle {
                lifecycle: Lifecycle::InProgress,
            })),
            phase: Some(kept(Some(Phase::SelfReview))),
        };
        let record = WorkRecord {
            plan: Some("https://plan".into()),
            pull_requests: vec![RecordedPull {
                repository: Repository::try_from("me/app".to_string()).unwrap(),
                number: 563,
                url: "https://github.com/me/app/pull/563".into(),
                child: None,
                state: Some(kept(PullState::Open)),
                checks: Some(kept(Some(Checks::Passing))),
            }],
        };
        let work = work_box(&item, Some(view.clone()), Some(record), names, None);
        assert_eq!(work.item.status.as_deref(), Some("In Progress"));
        assert_eq!(work.item.phase.as_deref(), Some("Self-Review"));
        assert_eq!(work.item.url.as_deref(), Some("https://github.com/me/app/issues/514"));
        assert_eq!(work.plan.as_deref(), Some("https://plan"));
        assert_eq!(
            (work.pull_requests[0].state, work.pull_requests[0].checks),
            (Some(PullState::Open), Some(Checks::Passing))
        );

        let unmapped = ItemView {
            status: Some(kept(ItemStatus::Unmapped { name: "Blocked".into() })),
            phase: Some(kept(None)),
            ..view
        };
        let work = work_box(&item, Some(unmapped), None, names, None);
        assert_eq!(work.item.status.as_deref(), Some("Blocked"));
        assert_eq!(work.item.phase, None);
        assert!(work.pull_requests.is_empty());

        let nothing = work_box(&item, None, None, names, None);
        assert_eq!(
            (nothing.item.status, nothing.item.phase, nothing.item.url),
            (None, None, None)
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

    /// The watch follows Git's HEAD, index, and refs, never Git's lock files or its objects, and never the workflow's
    /// files: the relations are recorded through the daemon, which reads again then.
    #[test]
    fn only_the_files_the_facts_come_from_count() {
        use std::path::Path;
        let records = format!("/p/{}/tasks/571", crate::project::SHARED_PATH);
        assert!(!relevant(Path::new(&format!("{records}/metadata.json"))));
        assert!(!relevant(Path::new(&format!("{records}/resource-ids.json"))));
        assert!(!relevant(Path::new(&format!("{records}/notes.md"))));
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
