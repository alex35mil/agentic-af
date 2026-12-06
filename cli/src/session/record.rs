//! A Piton session's record: what the daemon keeps about a session from its draft on, in the state database, whatever
//! its pi does. The live pi (the session task) is only its `live` part. See "Sessions" in docs/design.md.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::{
    SessionKey,
    lifecycle::{Lifecycle, PendingWorkerStatus, Placement, Run, Step, StepError, WorkerPlacement},
};
use crate::launch::LaunchMode;

/// The tracker item a session was created for: it names the new worker and becomes its item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrackerItem {
    /// Its stable ID (`github:<owner>/<repo>#<n>`, `linear:issue:<uuid>`, `linear:project:<uuid>`).
    pub id: String,
    /// `#12` or `ENG-12`; none for a Linear Project.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    pub title: String,
}

/// A session as the daemon keeps it.
#[derive(Debug, Clone, PartialEq)]
pub struct Record {
    pub key: SessionKey,
    /// The project: its source checkout, canonical.
    pub project: PathBuf,
    pub mode: LaunchMode,
    pub title: Option<String>,
    pub item: Option<TrackerItem>,
    /// Where it runs and its state there.
    pub placement: Placement,
    /// Unix milliseconds.
    pub created_at: u64,
    pub updated_at: u64,
    /// Unix milliseconds of its conversation's newest message, as its live pi last reported it; `None` until it has one.
    /// Kept here so a restart or a stop doesn't lose when the conversation last moved.
    pub message_at: Option<u64>,
}

impl Record {
    /// The folder pi runs in: the project, or its worker. `None` while a new worker isn't created, and once it's deleted.
    pub fn workspace(&self) -> Option<PathBuf> {
        match &self.placement {
            Placement::Source { .. } => Some(self.project.clone()),
            Placement::Worker {
                worker: WorkerPlacement::Active { name, .. },
            } => crate::project::workers_dir(&self.project).map(|dir| dir.join(name)),
            Placement::Worker {
                worker: WorkerPlacement::Pending { .. } | WorkerPlacement::Archived { .. },
            } => None,
        }
    }

    /// Whether a first run needs `step`: a title it doesn't have yet, a worker it's waiting for.
    pub fn needs(&self, step: Step) -> bool {
        match step {
            Step::Title => self.title.is_none(),
            Step::Worker => matches!(
                self.placement,
                Placement::Worker {
                    worker: WorkerPlacement::Pending { .. }
                }
            ),
            Step::Launch | Step::Prompt => true,
        }
    }
}

/// How the session list shows where a session runs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ListedCheckout {
    Source,
    /// A new worker the session waits for.
    NewWorker,
    Worker {
        name: String,
    },
}

/// A session's state as the list shows it: what each state's view needs.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum ListedState {
    Creating {
        run: ListedRun,
        step: Step,
    },
    Live {
        #[serde(flatten)]
        live: super::LiveState,
    },
    Failed {
        run: ListedRun,
        step: Step,
        error: StepError,
        /// The error, said for the user.
        message: String,
    },
    /// Resumes any time.
    Stopped,
}

/// Which run a creating or failed session is in, as the apps show it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ListedRun {
    First,
    Resume,
}

impl From<&Run> for ListedRun {
    fn from(run: &Run) -> Self {
        match run {
            Run::First { .. } => ListedRun::First,
            Run::Resume { .. } => ListedRun::Resume,
        }
    }
}

/// One entry of the session list: a Piton session in any state but archived.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionEntry {
    pub key: SessionKey,
    /// The project: its source checkout.
    pub project: PathBuf,
    pub checkout: ListedCheckout,
    /// The folder pi runs in; absent until a new worker is created.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<PathBuf>,
    pub mode: LaunchMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item: Option<TrackerItem>,
    #[serde(flatten)]
    pub state: ListedState,
    /// The model and thinking level a first run launches with, until it launched (a live session's are its view's);
    /// absent when nothing was chosen (pi's defaults).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub choice: Option<crate::pi::models::ModelChoice>,
    /// Its prompt box's draft: a live session's composer, or a failed first run's kept prompt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub draft: Option<ListedDraft>,
    /// Unix milliseconds of its last change.
    pub updated_at: u64,
    /// Unix milliseconds of its conversation's newest message; absent until it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message_at: Option<u64>,
}

/// A draft as the list carries it: its key (the client saves under it) and text, and when it was typed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ListedDraft {
    pub key: super::DraftKey,
    pub text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<super::attachments::Attachment>,
    pub updated_at: u64,
}

impl From<&super::Draft> for ListedDraft {
    fn from(draft: &super::Draft) -> Self {
        ListedDraft {
            key: draft.key.clone(),
            text: draft.text.clone(),
            images: draft.images.clone(),
            updated_at: draft.updated_at,
        }
    }
}

impl SessionEntry {
    /// `record`'s entry, or `None` for an archived session (History lists it): `live` is its running pi's, `draft` its
    /// prompt box's draft.
    pub fn of(record: &Record, live: Option<super::LiveInfo>, draft: Option<ListedDraft>) -> Option<Self> {
        let failed = |run: ListedRun, step: Step, error: &StepError| ListedState::Failed {
            run,
            step,
            error: error.clone(),
            message: error.to_string(),
        };
        let lifecycle_state = |lifecycle: &Lifecycle| match (lifecycle, live.clone()) {
            (Lifecycle::Creating { run, step }, _) => ListedState::Creating {
                run: run.into(),
                step: *step,
            },
            (Lifecycle::Live { .. }, Some(live)) => ListedState::Live { live: live.state() },
            // The pi ended and its hook hasn't moved the record yet: show what it comes to.
            (Lifecycle::Live { .. }, None) | (Lifecycle::Stopped { .. }, _) => ListedState::Stopped,
            (Lifecycle::Failed { run, step, error }, _) => failed(run.into(), *step, error),
        };
        let (checkout, state) = match &record.placement {
            Placement::Source { lifecycle } => (ListedCheckout::Source, lifecycle_state(lifecycle)),
            Placement::Worker {
                worker: WorkerPlacement::Active { name, lifecycle },
            } => (
                ListedCheckout::Worker { name: name.clone() },
                lifecycle_state(lifecycle),
            ),
            Placement::Worker {
                worker: WorkerPlacement::Pending { status, .. },
            } => (
                ListedCheckout::NewWorker,
                match status {
                    PendingWorkerStatus::Creating { step } => ListedState::Creating {
                        run: ListedRun::First,
                        step: *step,
                    },
                    PendingWorkerStatus::Failed { step, error } => failed(ListedRun::First, *step, error),
                },
            ),
            Placement::Worker {
                worker: WorkerPlacement::Archived { .. },
            } => return None,
        };
        Some(SessionEntry {
            key: record.key,
            project: record.project.clone(),
            checkout,
            workspace: record.workspace(),
            mode: record.mode,
            title: record.title.clone(),
            item: record.item.clone(),
            state,
            choice: record.placement.choice().filter(|c| !c.is_empty()).cloned(),
            draft,
            updated_at: record.updated_at,
            message_at: record.message_at,
        })
    }
}

/// Unix milliseconds now.
pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

/// Where `workspace` is in `project`: its source checkout, or the worker with that name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CheckoutOf {
    Source,
    Worker { name: String },
}

/// The checkout `workspace` is of `project`, if it's one of its checkouts.
pub fn checkout_of(project: &Path, workspace: &Path) -> Option<CheckoutOf> {
    if workspace == project {
        return Some(CheckoutOf::Source);
    }
    crate::project::worker_name(workspace, project).map(|name| CheckoutOf::Worker { name })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(placement: Placement) -> Record {
        Record {
            key: 1,
            project: "/p/app".into(),
            mode: LaunchMode::Sandbox,
            title: None,
            item: None,
            placement,
            created_at: 0,
            updated_at: 0,
            message_at: None,
        }
    }

    fn pending() -> Placement {
        Placement::Worker {
            worker: WorkerPlacement::Pending {
                status: PendingWorkerStatus::Creating { step: Step::Title },
                choice: Default::default(),
            },
        }
    }

    fn first() -> Lifecycle {
        Lifecycle::Creating {
            run: Run::first(Default::default()),
            step: Step::Title,
        }
    }

    #[test]
    fn workspaces_and_steps() {
        let source = record(Placement::Source { lifecycle: first() });
        assert_eq!(source.workspace(), Some("/p/app".into()));
        assert_eq!(record(pending()).workspace(), None);
        let active = record(Placement::Worker {
            worker: WorkerPlacement::Active {
                name: "fix".into(),
                lifecycle: first(),
            },
        });
        assert_eq!(active.workspace(), Some("/p/app.workers/fix".into()));
        let mut new = record(pending());
        assert!(new.needs(Step::Title) && new.needs(Step::Worker));
        new.title = Some("t".into());
        assert!(!new.needs(Step::Title));
        assert!(!source.needs(Step::Worker) && !active.needs(Step::Worker));
        assert_eq!(
            checkout_of(Path::new("/p/app"), Path::new("/p/app.workers/x")),
            Some(CheckoutOf::Worker { name: "x".into() })
        );
        assert_eq!(
            checkout_of(Path::new("/p/app"), Path::new("/p/app")),
            Some(CheckoutOf::Source)
        );
        assert_eq!(checkout_of(Path::new("/p/app"), Path::new("/q/other")), None);
    }

    #[test]
    fn archived_sessions_aren_t_listed() {
        let archived = record(Placement::Worker {
            worker: WorkerPlacement::Archived {
                name: "fix".into(),
                file: "/s.jsonl".into(),
            },
        });
        assert_eq!(SessionEntry::of(&archived, None, None), None);
        let draft = ListedDraft {
            key: crate::session::DraftKey::parse("d1").unwrap(),
            text: "hi".into(),
            images: Vec::new(),
            updated_at: 3,
        };
        let pending = SessionEntry::of(&record(pending()), None, Some(draft.clone())).unwrap();
        assert_eq!(pending.checkout, ListedCheckout::NewWorker);
        assert_eq!(
            pending.state,
            ListedState::Creating {
                run: ListedRun::First,
                step: Step::Title
            }
        );
        assert_eq!(pending.draft, Some(draft));
    }
}
