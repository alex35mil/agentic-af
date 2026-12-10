//! Work relations: how sessions, tracker items, workflow entities, branches, pull requests, and workers link, and
//! the last-known state of tracker items and pull requests. The model lives here; `state/relations.rs` keeps it in the state
//! database, `daemon/relations.rs` runs the operations every caller shares, and `agent/relations.rs` answers a
//! session's workflow tools over `agent.sock`. Each link is a named, typed relation, never a generic graph.
//!
//! - [`tracker_item`]: a tracker item's stable ID and its facts as last seen.
//! - [`workflow_entity`]: Epics, Tasks, and parent Tasks: planned or started, their branch contracts, their pull
//!   requests.
//! - [`state`]: last-known Status, Phase, PR state, and checks, with their source and time, and when a new value
//!   replaces what's kept.
//! - [`refusal`]: why a request was refused.
//! - [`work`]: what the daemon's readers take from them: a work item's base, its plan, pull requests, and children,
//!   the items a session took up, the parents.

mod refusal;
mod state;
mod tracker_item;
mod work;
pub mod workflow_entity;

pub use self::{
    refusal::{RelationError, RelationRefusal},
    state::{Change, Keeping, Kept, Lifecycle, Phase, PhaseRead, Source, TrackerItemStatus, keep},
    tracker_item::{TrackerItem, TrackerItemId, TrackerItemView},
    work::{ChildRecord, ParentKind, ParentRecord, RecordedPullRequest, SessionTrackerItem, WorkBase, WorkRecord},
    workflow_entity::{
        ChildView, FoundPart, OwnerView, ParentView, Part, PartsRead, PullRequestFacts, PullRequestView, Repository,
        WorkflowEntityFacts, WorkflowEntityKind, WorkflowEntityOwner, WorkflowEntityRef, WorkflowEntityShape,
        WorkflowEntityState, WorkflowEntitySummary, WorkflowEntityView, WorkflowState,
    },
};

#[cfg(test)]
pub use self::state::INTENT_HOLDS_MS;

/// A worker as the relations keep it: its folder, its source, the item it's for, and its base branch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkerRow {
    pub path: std::path::PathBuf,
    pub source: std::path::PathBuf,
    /// The stable ID of what it's for (an incoming pull request's too), as its creation was given it.
    pub item: Option<String>,
    pub base: String,
    pub created_at: u64,
}
