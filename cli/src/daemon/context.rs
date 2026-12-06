//! Reading a live session's context facts for its panel, off the session's task: its work item and pull requests (the
//! workflow's records, then the tracker and forge), what its checkout changes (Git), and its account's rate limits. The
//! session asks (`context_wanted`) when a watcher comes and when a run settles; the reads here are debounced per
//! session, run in the background, and handed back as `ContextFacts` and `ContextLimits`.
//!
//! The tracker and forge are read only while some app watches the session, at most once a minute per session; between
//! those reads the last answer (or its problem) stays. Nothing here runs for a session nobody watches.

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
    /// The resend scheduled for the earliest reset of the limits sent, so a window past it reads as reset: its
    /// generation, a newer one replacing it.
    reset_timer: u64,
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
                self.reset_timer += 1;
                false
            }
            true => !std::mem::replace(&mut self.scheduled, true),
        }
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
        let schedule = lock(&self.context_reads)
            .sessions
            .entry(key)
            .or_default()
            .wanted(wanted);
        self.send_limits(key);
        if schedule {
            let daemon = self.clone();
            tokio::spawn(async move {
                tokio::time::sleep(DEBOUNCE).await;
                daemon.read_context(key).await;
            });
        }
    }

    /// A session ended: its reads go.
    pub(super) fn context_ended(&self, key: SessionKey) {
        lock(&self.context_reads).sessions.remove(&key);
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
        let (watched, cached) = {
            let mut reads = lock(&self.context_reads);
            let Some(entry) = reads.sessions.get_mut(&key) else {
                return;
            };
            entry.scheduled = false;
            let cached = entry
                .live
                .as_ref()
                .filter(|(at, _)| at.elapsed() < LIVE_FOR)
                .map(|(_, live)| live.clone());
            (entry.watched, cached)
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
                let branch = crate::project::changes::branch(&workspace);
                let changes = base.as_deref().and_then(|base| {
                    crate::project::changes::read(&workspace, base)
                        .map_err(|e| crate::debug!("context of {}: changes: {e}", workspace.display()))
                        .ok()
                });
                (work, branch, changes)
            })
            .await
            .unwrap_or_default()
        };
        let (work_record, branch, changes) = local;
        let pulls: Vec<u64> = work_record
            .as_ref()
            .map(|w| w.pull_requests.iter().map(|p| p.number).collect())
            .unwrap_or_default();
        let live = match cached {
            Some(live) => live,
            None => {
                let read = self
                    .read_live(&workspace, item.as_ref().map(|i| i.id.as_str()), &pulls)
                    .await;
                let mut reads = lock(&self.context_reads);
                let entry = reads.sessions.get_mut(&key);
                let live = read.over(entry.as_ref().and_then(|e| e.live.as_ref()).map(|(_, l)| l));
                if let Some(entry) = entry {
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
            branch: branch
                .zip(base.clone())
                .map(|(name, target)| BranchInfo { name, target }),
        });
        let facts = Facts {
            work,
            changes,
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
            problems: read
                .problems
                .into_iter()
                .map(|(role, message)| Problem { role, message })
                .collect(),
            at: crate::session::now_ms(),
        }
    }
}

/// The branch a checkout's work is measured against: a worker's recorded base, else the source's default branch.
fn worker_base(workspace: &std::path::Path, source: &std::path::Path) -> Option<String> {
    match crate::project::worker_info(workspace) {
        Ok(info) => Some(info.base.branch().to_string()),
        Err(_) => crate::project::changes::default_branch(source),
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
}
