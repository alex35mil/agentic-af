//! What the daemon's readers take from the relations: a work item's base branch, for a new worker ([`WorkBase`]); its
//! published plan and pull requests, for its session's context panel ([`WorkRecord`]); and each parent's children, for
//! the session list's groups ([`ParentRecord`]). `state/relations.rs` answers them.

use serde::Serialize;

use super::{ItemId, Kept};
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
    /// Its pull requests: its own in the order they were recorded; for an Epic or a parent Task, then each child's in
    /// plan order (a child followed by its own children's), each naming its child. Each once.
    pub pull_requests: Vec<RecordedPull>,
}

/// A pull request the relations record, with its last-known state and checks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordedPull {
    pub repository: super::Repository,
    pub number: u64,
    pub url: String,
    /// The child whose PR it is (`#531`), for a parent's list; none for the entity's own.
    pub child: Option<String>,
    pub state: Option<Kept<PullState>>,
    pub checks: Option<Kept<Option<Checks>>>,
}

/// A parent of work: an Epic or a parent Task, with its children's items.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParentRecord {
    pub item: ItemId,
    /// `#12`, `ENG-12`; none for a Linear Project.
    pub reference: Option<String>,
    pub title: String,
    pub kind: ParentKind,
    /// Its children's items, planned and started, in plan order.
    pub children: Vec<ItemId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ParentKind {
    Epic,
    Task,
}
