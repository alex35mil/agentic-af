//! What the daemon's readers take from the relations: a work item's base branch, for a new worker ([`WorkBase`]); its
//! published plan, pull requests, and children, for its session's context panel ([`WorkRecord`]); the items a session
//! took up, for its panel's History and the session list ([`SessionTrackerItem`]); and each parent's children, for the session
//! list's groups ([`ParentRecord`]). `state/relations.rs` answers them.

use serde::Serialize;

use super::{Kept, TrackerItemId, TrackerItemView};
use crate::session::context::{Checks, PullState};

/// Where a work item's base came from in the relations, with the branch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkBase {
    /// A started Task: the branch it starts from.
    Task { branch: String },
    /// A planned Task not started yet: its parent's child base (the umbrella branch under `umbrella`, else the base).
    PlannedTask { branch: String },
    /// An Epic or a parent Task itself: its umbrella branch when it has one, else its base.
    Parent { branch: String },
}

/// What the relations say about a work item, for its session's context panel.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct WorkRecord {
    /// The published plan's page (a GitHub issue comment, a Linear document).
    pub plan: Option<String>,
    /// Its own pull requests, in the order they were recorded.
    pub pull_requests: Vec<RecordedPullRequest>,
    /// An Epic's or a parent Task's children, planned and started, in plan order; none for a Task.
    pub children: Vec<ChildRecord>,
}

/// One of a parent's children, for its Work: its item with its kept state, and its latest pull request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChildRecord {
    pub item: TrackerItemView,
    pub pull_request: Option<RecordedPullRequest>,
}

/// An item a session took up, in the order it did: its item with its kept state, its pull requests in the order they
/// were recorded, and when what it shows last changed (its latest PR's state, else the item's Status; Unix ms), from
/// the change log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionTrackerItem {
    pub item: TrackerItemView,
    pub pull_requests: Vec<RecordedPullRequest>,
    pub changed_at: Option<u64>,
}

/// A pull request the relations record, with its last-known state and checks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordedPullRequest {
    pub repository: super::Repository,
    pub number: u64,
    pub url: String,
    pub state: Option<Kept<PullState>>,
    pub checks: Option<Kept<Option<Checks>>>,
}

/// A parent of work: an Epic or a parent Task, with its children's items.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParentRecord {
    pub item: TrackerItemId,
    /// `#12`, `ENG-12`; none for a Linear Project.
    pub reference: Option<String>,
    pub title: String,
    pub kind: ParentKind,
    /// Its children's items, planned and started, in plan order.
    pub children: Vec<TrackerItemId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ParentKind {
    Epic,
    Task,
}
