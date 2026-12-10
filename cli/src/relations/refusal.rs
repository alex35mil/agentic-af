//! Why a relation request was refused ([`RelationRefusal`]), with what the caller needs to tell the user, and the one
//! error the relations' operations return ([`RelationError`]).

use std::path::PathBuf;

use serde::Serialize;

use super::{Repository, TrackerItemId};

/// A relation request that breaks the relations' rules. Nothing changed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, thiserror::Error)]
#[serde(tag = "why", rename_all = "snake_case")]
pub enum RelationRefusal {
    /// The directory isn't a workflow entity's: under the session's source's `.piton/.local/epics/` or `tasks/`.
    #[error("{} isn't a workflow entity directory under .piton/.local/epics or .piton/.local/tasks", directory.display())]
    OutsideShared { directory: PathBuf },
    /// The directory and the tracker item name two different workflow entities.
    #[error("{} and {item} are two different workflow entities", directory.display())]
    WorkflowEntityConflict { directory: PathBuf, item: TrackerItemId },
    #[error("no workflow entity is recorded for that directory or tracker item")]
    UnknownWorkflowEntity,
    #[error("{item} isn't a recorded tracker item")]
    UnknownTrackerItem { item: TrackerItemId },
    #[error("{repository}#{number} isn't a recorded pull request", repository = repository.as_str())]
    UnknownPullRequest { repository: Repository, number: u64 },
    #[error("no workflow entity is recorded for the parent {item}")]
    UnknownParent { item: TrackerItemId },
    /// A parent is a started Epic or parent Task.
    #[error("{item} isn't an Epic or a parent Task")]
    ParentIsNotAParent { item: TrackerItemId },
    /// Only a Task can be kept off the tracker.
    #[error("only a Task can be local; an Epic or a parent Task needs a tracker item")]
    LocalNotTask,
    /// The tracker item is already another parent's child, or another workflow entity's here.
    #[error("{item} already belongs elsewhere")]
    TrackerItemElsewhere { item: TrackerItemId },
    /// A parent's planned children keep every child they had: a canceled Task stays in the plan.
    #[error("{item} is a child of this parent and is missing from its children")]
    ChildMissing { item: TrackerItemId },
    /// Parts belong to a Task.
    #[error("only a Task ships in parts")]
    NotAPartTask,
    /// The pull request is another workflow entity's.
    #[error("{repository}#{number} is another workflow entity's pull request", repository = repository.as_str())]
    PullRequestElsewhere { repository: Repository, number: u64 },
    /// The entity's workflow state changed since the tool read it (`revision` is the current one; none: the entity
    /// isn't started, so the write must name no revision).
    #[error("{}", match revision {
        Some(revision) => format!("the entity changed since it was read: it's at revision {revision}; read it again"),
        None => "the entity isn't started yet, so the write names no revision".to_string(),
    })]
    StaleState { revision: Option<u64> },
}

#[derive(Debug, thiserror::Error)]
pub enum RelationError {
    #[error(transparent)]
    Refused(#[from] RelationRefusal),
    #[error(transparent)]
    State(#[from] crate::state::StateError),
}
