//! Worker operations, one function each, for every caller: the control socket (`piton worker`, so nvim) and a
//! session's channel (`agent/workers.rs`, after the user approves). Operations on one source run one at a time,
//! whoever asks: each create or delete holds its source's lock from its first check to its last change.

use std::{path::PathBuf, sync::Arc};

use serde::{Deserialize, Serialize};

use super::{Daemon, protocol::WorkerEntry};
use crate::{
    project::{
        CreateRequest, Relation, WorkerInfo, WorkerRefusal, Workspace,
        update::{DeleteUpdate, SourceGit},
    },
    session::{Lifecycle, Placement, SessionKey, StopReason, WorkerPlacement, lock},
};

/// A deleted worker: the sessions that were running in it and got stopped, and a warning when the worker's base branch
/// in the source wasn't brought up to date afterwards.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deleted {
    pub stopped: usize,
    pub warning: Option<String>,
}

/// How a worker deletion was agreed to.
#[derive(Debug, Clone)]
pub enum DeleteConsent {
    /// The control socket and an agent's `delete_worker`: leftovers refuse unless `force`.
    Leftovers { force: bool },
    /// The apps: the user saw `seen` (from [`Daemon::worker_delete_check`]) and confirmed it, with whether to delete the
    /// worker's sessions too.
    Confirmed {
        seen: DeleteSeen,
        sessions: crate::daemon::WorkerSessions,
    },
}

/// What a deletion's confirmation showed: every session in the worker and the leftovers. A deletion whose worker
/// differs from it is refused, so the user never deletes what they didn't see.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeleteSeen {
    pub sessions: Vec<SessionKey>,
    pub leftovers: Vec<String>,
}

/// What deleting a worker would do, for the apps' confirmation.
#[derive(Debug, Clone, Serialize)]
pub struct DeleteCheck {
    pub worker: DeleteCheckWorker,
    /// Every session in the worker, with what the deletion does to it.
    pub sessions: Vec<DeleteCheckSession>,
    /// Uncommitted changes and unpushed commits, as lines.
    pub leftovers: Vec<String>,
    /// What the confirmation sends back.
    pub seen: DeleteSeen,
}

#[derive(Debug, Clone, Serialize)]
pub struct DeleteCheckWorker {
    pub name: String,
    pub path: PathBuf,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

/// A session in a worker being deleted.
#[derive(Debug, Clone, Serialize)]
pub struct DeleteCheckSession {
    pub key: SessionKey,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub fate: SessionFate,
}

/// What deleting the worker does to one of its sessions (without "delete all worker sessions").
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionFate {
    /// Its pi or steps run: they stop first, then it's archived.
    Stops,
    /// Its conversation is kept in the project's History.
    Archived,
    /// It has no conversation (a draft, a first run that never saved one): removed.
    Removed,
}

type Result<T> = std::result::Result<T, WorkerRefusal>;

/// Runs blocking work off the runtime; a panic is a failed operation.
async fn blocking<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    tokio::task::spawn_blocking(work)
        .await
        .unwrap_or_else(|e| Err(WorkerRefusal::Failed { message: e.to_string() }))
}

/// One lock per source checkout (canonical), made on first use.
#[derive(Debug, Default)]
pub struct SourceLocks(std::sync::Mutex<std::collections::HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>);

impl SourceLocks {
    /// Waits for `source`'s lock: held for a whole create or delete there.
    pub async fn hold(&self, source: &std::path::Path) -> tokio::sync::OwnedMutexGuard<()> {
        let slot = lock(&self.0)
            .entry(source.to_path_buf())
            .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
            .clone();
        slot.lock_owned().await
    }
}

impl Daemon {
    /// The worker at `path`, its item and base from the recorded rows. Blocking: Git config and the layout.
    pub fn worker_info(&self, path: &std::path::Path) -> Result<WorkerInfo> {
        crate::project::worker_info(path, &|source| self.worker_rows(source))
    }

    /// The workers of `from`'s source, their items and bases from the recorded rows. Blocking.
    pub fn source_workers(&self, from: &std::path::Path) -> Result<Vec<WorkerInfo>> {
        crate::project::list_workers(from, &|source| self.worker_rows(source))
    }

    async fn source_lock(&self, source: &std::path::Path) -> tokio::sync::OwnedMutexGuard<()> {
        self.worker_locks.hold(source).await
    }

    /// Creates a worker of `request.source`'s source: clones its working tree as it is, then brings the clone to its
    /// base branch (the work item's, else the default branch) with Git in the worker's own sandbox. The source isn't
    /// changed.
    pub async fn create_worker(&self, request: CreateRequest) -> Result<WorkerInfo> {
        let source = blocking({
            let from = request.source.clone();
            move || crate::project::source_of(&from)
        })
        .await?;
        let _held = self.source_lock(&source).await;
        let mise = self.worker_mise()?;
        let paths = self.config().paths.clone();
        let filter = self.source_filter(&source);
        let found = request
            .item_id
            .as_deref()
            .and_then(crate::relations::TrackerItemId::parse)
            .and_then(|item| self.work_base(&source, &item));
        let cloned =
            blocking(move || crate::project::clone_worker(&request, found, mise.as_ref(), &paths, &filter)).await?;
        // As a launch in the worker resolves it, so the reset's sandbox is that launch's.
        let workspace = crate::project::resolve(&cloned.worker().path).map_err(WorkerRefusal::from);
        let git = match workspace {
            Ok(workspace) => self.checkout_git(&workspace).await,
            Err(refusal) => Err(refusal),
        };
        let git = match git {
            Ok(git) => git,
            Err(refusal) => {
                blocking(move || {
                    cloned.discard();
                    Ok(())
                })
                .await?;
                return Err(refusal);
            }
        };
        let worker = blocking(move || cloned.reset(&git)).await?;
        self.worker_created(&worker);
        Ok(worker)
    }

    /// The live sessions in `worker` or a folder inside it.
    pub fn sessions_in(&self, worker: &std::path::Path) -> Vec<crate::session::SessionKey> {
        lock(&self.sessions)
            .values()
            .filter(|s| s.snapshot().workspace.starts_with(worker))
            .map(|s| s.key)
            .collect()
    }

    /// The workers of `from`'s source, each with its live sessions.
    pub async fn list_workers(self: &Arc<Self>, from: PathBuf) -> Result<Vec<WorkerEntry>> {
        let daemon = self.clone();
        let workers = blocking(move || daemon.source_workers(&from)).await?;
        let sessions: Vec<_> = lock(&self.sessions).values().map(|s| s.snapshot().info()).collect();
        Ok(workers
            .into_iter()
            .map(|worker| WorkerEntry {
                sessions: sessions
                    .iter()
                    .filter(|s| s.workspace.starts_with(&worker.path))
                    .cloned()
                    .collect(),
                worker,
            })
            .collect())
    }

    /// What deleting the worker at `path` would do: its sessions and the work it would lose.
    pub async fn worker_delete_check(self: &Arc<Self>, path: PathBuf) -> Result<DeleteCheck> {
        let daemon = self.clone();
        let worker = blocking(move || daemon.worker_info(&path)).await?;
        let name = worker_name(&worker)?;
        let live: std::collections::BTreeSet<SessionKey> = lock(&self.sessions).keys().copied().collect();
        let sessions: Vec<DeleteCheckSession> = self
            .records
            .in_worker(&worker.source, &name)
            .into_iter()
            .filter_map(|record| {
                let fate = match &record.placement {
                    Placement::Worker {
                        worker: WorkerPlacement::Archived { .. },
                    } => return None,
                    Placement::Source { .. } | Placement::Worker { .. } => {
                        match (record.placement.lifecycle(), live.contains(&record.key)) {
                            (_, true) | (Some(Lifecycle::Creating { .. } | Lifecycle::Live { .. }), false) => {
                                SessionFate::Stops
                            }
                            (Some(_), false) if record.placement.file().is_some() => SessionFate::Archived,
                            (Some(_) | None, false) => SessionFate::Removed,
                        }
                    }
                };
                Some(DeleteCheckSession {
                    key: record.key,
                    title: record.title,
                    fate,
                })
            })
            .collect();
        let path = worker.path.clone();
        let leftovers = blocking(move || Ok(crate::project::worker_leftovers(&path))).await?;
        let seen = DeleteSeen {
            sessions: sessions.iter().map(|s| s.key).collect(),
            leftovers: leftovers.clone(),
        };
        Ok(DeleteCheck {
            worker: DeleteCheckWorker {
                name,
                path: worker.path,
                label: Some(worker.label).filter(|l| !l.is_empty()),
            },
            sessions,
            leftovers,
            seen,
        })
    }

    /// Checks a deletion and plans the source's update, so every question comes before anything changes; then stops
    /// the worker's sessions, deletes its files, and archives or deletes its sessions.
    pub async fn delete_worker(
        self: &Arc<Self>,
        path: PathBuf,
        consent: DeleteConsent,
        update: DeleteUpdate,
    ) -> Result<Deleted> {
        let daemon = self.clone();
        let worker = blocking(move || daemon.worker_info(&path)).await?;
        let name = worker_name(&worker)?;
        let _held = self.source_lock(&worker.source).await;
        // Every session in the worker, held until it's archived: a running step ends first, and none starts meanwhile
        // (a launch would put a pi in the folder being deleted). Steps never wait for a source lock while holding a
        // session in this worker: only a pending worker's worker step does, and it isn't in this worker.
        let held = self.hold_worker_sessions(&worker.source, &name).await;
        // The confirmation is compared while the sessions are held, so nothing can change after it; stopping pis can't
        // add or remove sessions.
        let (force, sessions) = match &consent {
            DeleteConsent::Leftovers { force } => (*force, crate::daemon::WorkerSessions::Archive),
            DeleteConsent::Confirmed { seen, sessions } => {
                self.check_seen(&worker, &name, seen).await?;
                (true, *sessions)
            }
        };
        // Deletion doesn't depend on the source's sandbox: without it, the source is only left as it is.
        let workspace = Workspace {
            path: worker.source.clone(),
            checkout: worker.source.clone(),
            relation: Relation::Source,
        };
        let git: Arc<std::result::Result<crate::launch::git::CheckoutGit, String>> = Arc::new(
            self.checkout_git(&workspace)
                .await
                .map_err(|refusal| refusal.to_string()),
        );
        let paths = self.config().paths.clone();
        let filter = self.source_filter(&worker.source);
        let removal = blocking({
            let git = git.clone();
            move || crate::project::plan_removal(worker, force, &update, source_git(&git), &paths, &filter)
        })
        .await?;
        // Before any session stops: mise, for the worker's trust, enabled but not installed refuses the deletion.
        let mise = self.worker_mise()?;
        let worker = removal.worker.clone();
        let handles: Vec<_> = lock(&self.sessions)
            .values()
            // Sessions in the worker or in a folder inside it.
            .filter(|s| s.snapshot().workspace.starts_with(&worker.path))
            .cloned()
            .collect();
        let stopped = handles.len();
        let mut stops = tokio::task::JoinSet::new();
        for handle in handles {
            crate::log!("session {}: stopping for worker delete", handle.key);
            stops.spawn(async move { handle.stop(StopReason::Requested).await });
        }
        while stops.join_next().await.is_some() {}
        // Leftovers were checked above (or forced); the sessions just stopped can't have added commits worth keeping
        // without the user seeing them, but check again unless forced.
        let warning =
            blocking(move || crate::project::remove_worker(&removal, mise.as_ref(), source_git(&git))).await?;
        self.worker_deleted(&worker.path);
        self.archive_worker_sessions(&name, held, sessions);
        Ok(Deleted { stopped, warning })
    }

    /// Refuses a confirmed deletion when the worker changed since the user saw it.
    async fn check_seen(&self, worker: &WorkerInfo, name: &str, seen: &DeleteSeen) -> Result<()> {
        let mut now: Vec<SessionKey> = self
            .records
            .in_worker(&worker.source, name)
            .into_iter()
            .filter(|r| {
                !matches!(
                    r.placement,
                    Placement::Worker {
                        worker: WorkerPlacement::Archived { .. }
                    }
                )
            })
            .map(|r| r.key)
            .collect();
        let mut shown = seen.sessions.clone();
        now.sort_unstable();
        shown.sort_unstable();
        let path = worker.path.clone();
        let leftovers = blocking(move || Ok(crate::project::worker_leftovers(&path))).await?;
        match now == shown && leftovers == seen.leftovers {
            true => Ok(()),
            false => Err(WorkerRefusal::Changed {
                path: worker.path.clone(),
            }),
        }
    }

    /// Which of a source checkout's committed grants apply to work the daemon does there (worker Git, the update rule,
    /// `[workers.permissions]`), from the user's decision; none when it can't be read.
    pub(crate) fn source_filter(&self, source: &std::path::Path) -> crate::config::GrantFilter {
        crate::launch::resolve_workspace(source)
            .ok()
            .and_then(|ws| self.trust_state(&ws).ok())
            .map_or(crate::config::GrantFilter::None, |state| state.filter())
    }

    /// Git for a checkout (a new worker, or a source after a deletion), run in the sandbox a launch there gets, with
    /// the source's trust decision. Creation needs it; deletion goes on without it.
    async fn checkout_git(&self, workspace: &Workspace) -> Result<crate::launch::git::CheckoutGit> {
        let filter = self.source_filter(workspace.source());
        crate::launch::git::CheckoutGit::for_workspace(
            &self.config(),
            &self.integrations,
            &self.base_env,
            workspace,
            &filter,
        )
        .await
        .map_err(|e| WorkerRefusal::InvalidConfiguration {
            message: format!("can't sandbox Git for {}: {e}", workspace.checkout.display()),
        })
    }
}

/// A worker's folder name: its name in its sessions.
fn worker_name(worker: &WorkerInfo) -> Result<String> {
    worker
        .path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .ok_or_else(|| WorkerRefusal::NotAWorker {
            path: worker.path.clone(),
        })
}

/// The sandboxed Git a deletion uses, or why there's none.
fn source_git(git: &std::result::Result<crate::launch::git::CheckoutGit, String>) -> SourceGit<'_> {
    match git {
        Ok(git) => SourceGit::Ready(git),
        Err(why) => SourceGit::Unavailable(why.clone()),
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    /// Two operations on one source run one after another; on two sources, at once.
    #[tokio::test]
    async fn one_operation_at_a_time_per_source() {
        let locks = SourceLocks::default();
        let (a, b) = (PathBuf::from("/p/a"), PathBuf::from("/p/b"));
        let held = locks.hold(&a).await;
        let same = tokio::time::timeout(Duration::from_millis(50), locks.hold(&a)).await;
        assert!(same.is_err(), "the same source waits");
        let other = tokio::time::timeout(Duration::from_millis(50), locks.hold(&b)).await;
        assert!(other.is_ok(), "another source doesn't");
        drop(held);
        let after = tokio::time::timeout(Duration::from_millis(50), locks.hold(&a)).await;
        assert!(after.is_ok(), "free once released");
    }
}
