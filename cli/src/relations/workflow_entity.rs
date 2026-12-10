//! A workflow entity (an Epic, a Task, a parent Task) as the relations keep it: what it's for
//! ([`WorkflowEntityOwner`]), where it is in its life ([`WorkflowEntityState`]: planned by a parent, or started in a
//! directory), its branch contract ([`WorkflowEntityShape`], each kind with only what it has), and its pull requests.
//! Directories are relative to the source's `.piton/.local/`.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use super::{Kept, TrackerItem, TrackerItemId, TrackerItemView};
use crate::session::{
    SessionKey,
    context::{Checks, PullState},
};

/// An entity's kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkflowEntityKind {
    Epic,
    Task,
    ParentTask,
}

/// How a parent's children branch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BranchRelation {
    /// Each child starts from and targets the parent's base.
    None,
    /// The children start from and target the parent's umbrella branch.
    Umbrella,
}

/// A Task's branch contract: its branch, where it started, and where it merges.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Branch {
    pub name: String,
    pub start: String,
    pub target: String,
}

/// A parent's branches: its base, its umbrella branch once one was made, and the relation its children follow.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ParentBranches {
    pub base: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub umbrella: Option<String>,
    pub relation: BranchRelation,
}

/// A started entity's kind with its branch contract.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum WorkflowEntityShape {
    Epic { branches: ParentBranches },
    Task { branch: Branch },
    ParentTask { branches: ParentBranches },
}

impl WorkflowEntityShape {
    pub fn kind(&self) -> WorkflowEntityKind {
        match self {
            WorkflowEntityShape::Epic { .. } => WorkflowEntityKind::Epic,
            WorkflowEntityShape::Task { .. } => WorkflowEntityKind::Task,
            WorkflowEntityShape::ParentTask { .. } => WorkflowEntityKind::ParentTask,
        }
    }
}

/// What an entity is for: a tracker item, or nothing (a local Task, with its own title).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum WorkflowEntityOwner {
    Tracked { item: TrackerItem },
    Local { title: String },
}

/// Where an entity is in its life: planned by its parent (an issue, no directory or branch yet), or started in a
/// directory.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum WorkflowEntityState {
    Planned,
    Started {
        directory: PathBuf,
        shape: WorkflowEntityShape,
        workflow: WorkflowState,
        revision: u64,
    },
}

/// A started entity's workflow state: what the workflow tools keep about it beyond its relations (its Kind, accepted
/// Task list, PR intent, plan publication state, …). The pi package's schema defines and checks it; the daemon stores
/// it whole and never reads inside it, so its shape is written once. Always a JSON object.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct WorkflowState(pub serde_json::Map<String, serde_json::Value>);

/// A started entity's facts, as a workflow tool reports them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowEntityFacts {
    pub directory: PathBuf,
    pub owner: WorkflowEntityOwner,
    pub shape: WorkflowEntityShape,
    /// Its parent's item: an Epic or a parent Task in the same source.
    pub parent: Option<TrackerItemId>,
    pub workflow: WorkflowState,
    /// The workflow state's revision the tool read: required for an entity already started, and none for a new one
    /// (a planned child included), so a write applies only over what was read.
    pub revision: Option<u64>,
    /// A change's entity by its current directory, when the change moves it and replaces its item (a Linear Task
    /// converted to an Epic on a new Project): neither its new directory nor its new item names it yet.
    pub from: Option<PathBuf>,
}

/// A started entity, as the source's list shows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct WorkflowEntitySummary {
    pub directory: PathBuf,
    pub shape: WorkflowEntityShape,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item: Option<TrackerItemId>,
    /// Its item's reference (`#12`, `ENG-12`), as last seen.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
}

/// How a request names a workflow entity: by its directory, or by its tracker item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum WorkflowEntityRef {
    Directory { directory: PathBuf },
    TrackerItem { item: TrackerItemId },
}

/// A forge repository, `<owner>/<repo>`, lowercased (GitHub's names are case-insensitive).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Repository(String);

impl Repository {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for Repository {
    type Error = String;

    fn try_from(name: String) -> Result<Self, Self::Error> {
        let part = |p: &str| !p.is_empty() && !p.contains(['/', '#']) && !p.contains(char::is_whitespace);
        match name.split_once('/') {
            Some((owner, repo)) if part(owner) && part(repo) => Ok(Repository(name.to_lowercase())),
            Some(_) | None => Err(format!("{name:?} isn't a forge repository (<owner>/<repo>)")),
        }
    }
}

impl From<Repository> for String {
    fn from(repository: Repository) -> Self {
        repository.0
    }
}

/// A pull request an entity opened, as a workflow tool records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PullRequestFacts {
    pub repository: Repository,
    pub number: u64,
    pub url: String,
    pub head: String,
    pub target: String,
    /// A Task in parts: the part's title (its order is the next one).
    pub part: Option<String>,
}

/// A part PR a live read found on the forge: a pull request whose body says it's `Part of` an item's issue, with its
/// state and checks as read. Its title is the part's title.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoundPart {
    pub repository: Repository,
    pub number: u64,
    pub url: String,
    pub title: String,
    pub head: String,
    pub target: String,
    pub state: PullState,
    pub checks: Option<Checks>,
}

/// What keeping a live read's part PRs did: the PRs another entity records (left as they are), and when the latest hold
/// it met ends (a tool's report it differed from, too young to correct; Unix ms).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PartsRead {
    pub elsewhere: Vec<u64>,
    pub held: Option<u64>,
}

/// A part of a Task in parts: its order, from 1, and its title.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Part {
    pub order: u64,
    pub title: String,
}

/// A pull request as stored, with its last-known state and checks.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PullRequestView {
    pub repository: Repository,
    pub number: u64,
    pub url: String,
    pub head: String,
    pub target: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub part: Option<Part>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state: Option<Kept<PullState>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checks: Option<Kept<Option<Checks>>>,
}

/// What an entity is for, with its item's last-known state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum OwnerView {
    Tracked { item: TrackerItemView },
    Local { title: String },
}

/// An entity's parent: its item, and its directory.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ParentView {
    pub item: TrackerItemId,
    /// An Epic or a parent Task.
    pub kind: WorkflowEntityKind,
    /// Its item's reference (`#12`, `ENG-12`), as last seen.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub directory: Option<PathBuf>,
}

/// One of a parent's children: its item, and its directory once it started.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ChildView {
    #[serde(flatten)]
    pub item: TrackerItemView,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub directory: Option<PathBuf>,
}

/// An entity and its relations, as stored.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct WorkflowEntityView {
    #[serde(flatten)]
    pub state: WorkflowEntityState,
    pub owner: OwnerView,
    /// The published plan's page.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent: Option<ParentView>,
    /// Its planned and started children, in plan order.
    pub children: Vec<ChildView>,
    /// Its pull requests, in the order they were recorded.
    pub pull_requests: Vec<PullRequestView>,
    /// The sessions that took its item up, in the order they first did.
    pub sessions: Vec<SessionKey>,
}
