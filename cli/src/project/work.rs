//! The records the pi package's workflows write in a source's shared `.piton/.local` that piton's core reads: the base
//! branch of the work a worker is for ([`base_for`]), what a session's context panel shows about its work item
//! ([`work_for`]: its published plan, its pull requests), and an incoming-PR review recorded for a checkout
//! ([`pr_review`]). All are contracts with the pi package; see "Workers" in docs/design.md. Reading is forgiving: a
//! missing, unreadable, or unknown record means "no record", never a refusal.

use std::path::{Path, PathBuf};

use serde::Deserialize;

use super::SHARED_PATH;

/// Where a worker's base came from in the workflow's records, with the branch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkBase {
    /// A started Task: the branch it starts from (`branch.start`).
    Task { branch: String },
    /// A planned Task not started yet: its parent's child base (the umbrella branch under `umbrella`, else the base).
    PlannedTask { branch: String },
    /// An Epic or a parent Task itself: its umbrella branch when it has one, else its base.
    Parent { branch: String },
}

/// A work item, parsed from the `agent.itemId` form clients send: `github:<owner>/<repo>#<n>`,
/// `linear:issue:<uuid>`, `linear:project:<uuid>`. Anything else (an incoming PR has a GitHub ID too, and finds no
/// entity) names no workflow record.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Item {
    GitHub { owner: String, repo: String, number: u64 },
    LinearIssue { id: String },
    LinearProject { id: String },
}

impl Item {
    /// The same item with GitHub's names lowercased: what equality compares.
    fn normalized(self) -> Self {
        match self {
            Item::GitHub { owner, repo, number } => Item::GitHub {
                owner: owner.to_lowercase(),
                repo: repo.to_lowercase(),
                number,
            },
            Item::LinearIssue { .. } | Item::LinearProject { .. } => self,
        }
    }

    fn parse(id: &str) -> Option<Self> {
        if let Some(rest) = id.strip_prefix("github:") {
            let (repository, number) = rest.rsplit_once('#')?;
            let (owner, repo) = repository.split_once('/')?;
            return Some(Item::GitHub {
                owner: owner.to_string(),
                repo: repo.to_string(),
                number: number.parse().ok()?,
            });
        }
        if let Some(id) = id.strip_prefix("linear:issue:") {
            return Some(Item::LinearIssue { id: id.to_string() });
        }
        id.strip_prefix("linear:project:")
            .map(|id| Item::LinearProject { id: id.to_string() })
    }
}

/// The base branch of the work `item_id` names, from the entities' `metadata.json` under `source`'s `.piton/.local/`
/// (`epics/*`, `tasks/*`, their `tasks/*`, and one subtask level below those). `None` when the item is unknown or
/// its record has no usable base. A started Task or a parent wins over a parent's list, since its own record is what
/// its PR targets. Mirrors `childBase` in `pi/workflows/extensions/__lib/parent.ts`.
pub fn base_for(source: &Path, item_id: &str) -> Option<WorkBase> {
    let item = Item::parse(item_id)?;
    let records: Vec<Metadata> = entity_dirs(&source.join(SHARED_PATH))
        .iter()
        .filter_map(|dir| read_metadata(dir))
        .collect();
    let own = records.iter().find_map(|record| match record {
        Metadata::Task { tracker, branch } if tracker.is(&item) => Some(WorkBase::Task {
            branch: branch.start.clone(),
        }),
        Metadata::Epic(parent) | Metadata::ParentTask(parent) if parent.tracker.is(&item) => Some(WorkBase::Parent {
            branch: parent.own_branch().to_string(),
        }),
        Metadata::Task { .. } | Metadata::Epic(_) | Metadata::ParentTask(_) => None,
    });
    own.or_else(|| {
        records.iter().find_map(|record| match record {
            Metadata::Epic(parent) | Metadata::ParentTask(parent) if parent.lists(&item) => {
                parent.child_base().map(|branch| WorkBase::PlannedTask {
                    branch: branch.to_string(),
                })
            }
            Metadata::Task { .. } | Metadata::Epic(_) | Metadata::ParentTask(_) => None,
        })
    })
}

/// What the workflow's records say about a work item, for its session's context panel.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct WorkRecord {
    /// The published plan's page (a GitHub issue comment, a Linear document).
    pub plan: Option<String>,
    /// Its pull requests, oldest first: a Task's PR (`resource-ids.json`), or each finished part's then the current
    /// part's, for a Task in parts; for an Epic or a parent Task, its own (an umbrella branch's) and then each child's
    /// (its Tasks', and their subtasks'), each naming its child.
    pub pull_requests: Vec<RecordedPull>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecordedPull {
    pub number: u64,
    pub url: String,
    /// The child whose PR it is (`#531`), for a parent's list; none for the entity's own.
    pub child: Option<String>,
}

/// The work record of the entity `item_id` names, from its `metadata.json` and `resource-ids.json` under `source`'s
/// `.piton/.local/`. `None` when no entity is that item.
pub fn work_for(source: &Path, item_id: &str) -> Option<WorkRecord> {
    let item = Item::parse(item_id)?;
    entity_dirs(&source.join(SHARED_PATH)).iter().find_map(|dir| {
        let record: Record = serde_json::from_slice(&std::fs::read(dir.join("metadata.json")).ok()?).ok()?;
        if !record.tracker.is(&item) {
            return None;
        }
        let mut pull_requests = own_pulls(dir, &record, None);
        // A parent's children: its Tasks (and their subtasks), each folder under its `tasks/`, each PR once.
        for child in child_dirs(dir) {
            let Some(child_record) = std::fs::read(child.join("metadata.json"))
                .ok()
                .and_then(|bytes| serde_json::from_slice::<Record>(&bytes).ok())
            else {
                continue;
            };
            let reference = child_record.tracker.reference();
            for pull in own_pulls(&child, &child_record, reference) {
                if !pull_requests.iter().any(|p| p.number == pull.number) {
                    pull_requests.push(pull);
                }
            }
        }
        Some(WorkRecord {
            plan: record.plan(),
            pull_requests,
        })
    })
}

/// An entity's own PRs: its finished parts', then those its `resource-ids.json` records, each once.
fn own_pulls(dir: &Path, record: &Record, child: Option<String>) -> Vec<RecordedPull> {
    let mut pulls: Vec<RecordedPull> = record
        .parts
        .iter()
        .flat_map(|parts| parts.shipped.iter())
        .map(|part| RecordedPull {
            number: part.pull_request.number,
            url: part.pull_request.url.clone(),
            child: child.clone(),
        })
        .collect();
    for pull in recorded_pulls(dir) {
        if !pulls.iter().any(|p| p.number == pull.number) {
            pulls.push(RecordedPull {
                child: child.clone(),
                ..pull
            });
        }
    }
    pulls
}

/// The entity folders under `dir`'s `tasks/`, and one level below them (a parent Task's subtasks under an Epic), each
/// child followed by its own children.
fn child_dirs(dir: &Path) -> Vec<PathBuf> {
    subfolders(&dir.join("tasks"))
        .into_iter()
        .flat_map(|child| {
            let grandchildren = subfolders(&child.join("tasks"));
            std::iter::once(child).chain(grandchildren)
        })
        .collect()
}

/// The folders in `dir`, in the order their issues were made: by the number an entity folder starts with
/// (`<number>-<slug>`, or a dated `<YYYYMMDD>-<slug>`), then by name. The one listing every walk over the records uses.
fn subfolders(dir: &Path) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = std::fs::read_dir(dir)
        .map(|entries| entries.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect())
        .unwrap_or_default();
    let number = |path: &PathBuf| -> u64 {
        path.file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.split('-').next())
            .and_then(|n| n.parse().ok())
            .unwrap_or(u64::MAX)
    };
    dirs.sort_by(|a, b| number(a).cmp(&number(b)).then_with(|| a.cmp(b)));
    dirs
}

/// A parent of work in the workflow's records: an Epic or a parent Task, with the items of its Tasks or subtasks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParentRecord {
    /// Its own item, in the stable form sessions record (`github:<owner>/<repo>#<n>`, `linear:issue:<uuid>`,
    /// `linear:project:<uuid>`).
    pub item_id: String,
    /// `#12`, `ENG-12`; none for a Linear Project.
    pub reference: Option<String>,
    pub title: String,
    pub kind: ParentKind,
    /// Its children's items: its planned Tasks' issues (`taskIssues`) and the Tasks started under it.
    pub children: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ParentKind {
    Epic,
    Task,
}

/// Every Epic and parent Task under `source`'s `.piton/.local/`, each with its children's items. Unreadable records and
/// local entities (no tracker item) are skipped.
pub fn parents(source: &Path) -> Vec<ParentRecord> {
    let local = source.join(SHARED_PATH);
    let children_dirs = |dir: &Path| subfolders(&dir.join("tasks"));
    let mut out = Vec::new();
    let mut visit = |dir: &Path| {
        let Some(entity) = read_entity(dir) else { return };
        let kind = match entity.entity.as_str() {
            "epic" => ParentKind::Epic,
            "parentTask" => ParentKind::Task,
            _ => return,
        };
        let mut children: Vec<String> = entity
            .task_issues
            .iter()
            .filter_map(|task| entity.tracker.child_id(&task.item))
            .collect();
        for child in children_dirs(dir) {
            if let Some(id) = read_entity(&child).map(|c| c.tracker.item_id())
                && !children.contains(&id)
            {
                children.push(id);
            }
        }
        out.push(ParentRecord {
            item_id: entity.tracker.item_id(),
            reference: entity.tracker.reference(),
            title: entity.title,
            kind,
            children,
        });
    };
    for top in [local.join("epics"), local.join("tasks")]
        .iter()
        .flat_map(|root| {
            std::fs::read_dir(root)
                .into_iter()
                .flatten()
                .flatten()
                .map(|e| e.path())
        })
        .filter(|p| p.is_dir())
    {
        visit(&top);
        for child in children_dirs(&top) {
            visit(&child);
        }
    }
    out
}

/// Whether two item IDs name the same item: GitHub's owner and repository compare case-insensitively.
pub fn same_item(a: &str, b: &str) -> bool {
    match (Item::parse(a), Item::parse(b)) {
        (Some(a), Some(b)) => a.normalized() == b.normalized(),
        (None, _) | (_, None) => false,
    }
}

/// An entity's `metadata.json` as the parent list reads it.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entity {
    entity: String,
    title: String,
    tracker: Tracker,
    #[serde(default)]
    task_issues: Vec<TaskIssue>,
}

fn read_entity(dir: &Path) -> Option<Entity> {
    serde_json::from_slice(&std::fs::read(dir.join("metadata.json")).ok()?).ok()
}

/// The pull requests an entity's `resource-ids.json` records (`github-pull-request` entries), oldest first by number.
fn recorded_pulls(dir: &Path) -> Vec<RecordedPull> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct File {
        resource_ids: Vec<Entry>,
    }
    #[derive(Deserialize)]
    struct Entry {
        scope: Scope,
        value: serde_json::Value,
    }
    #[derive(Deserialize)]
    struct Scope {
        kind: String,
    }
    let Some(file) = std::fs::read(dir.join("resource-ids.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<File>(&bytes).ok())
    else {
        return Vec::new();
    };
    let mut pulls: Vec<RecordedPull> = file
        .resource_ids
        .into_iter()
        .filter(|entry| entry.scope.kind == "github-pull-request")
        .filter_map(|entry| {
            Some(RecordedPull {
                number: entry.value.get("number")?.as_u64()?,
                url: entry.value.get("url")?.as_str()?.to_string(),
                child: None,
            })
        })
        .collect();
    pulls.sort_by_key(|p| p.number);
    pulls
}

/// The fields of any entity's `metadata.json` the context panel reads.
#[derive(Deserialize)]
struct Record {
    tracker: Tracker,
    #[serde(default)]
    parts: Option<Parts>,
}

impl Record {
    fn plan(&self) -> Option<String> {
        let state = match &self.tracker {
            Tracker::Github { plan_comment, .. } => plan_comment.as_ref(),
            Tracker::Linear(LinearRecord::Issue { plan_document, .. })
            | Tracker::Linear(LinearRecord::Project { plan_document, .. }) => plan_document.as_ref(),
        }?;
        match state {
            Publication::Published { url } => Some(url.clone()),
            Publication::Unpublished | Publication::Pending => None,
        }
    }
}

/// A Task in parts: its finished parts' pull requests (`pi/workflows/extensions/__lib/parts.ts`).
#[derive(Deserialize)]
struct Parts {
    #[serde(default)]
    shipped: Vec<ShippedPart>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ShippedPart {
    pull_request: PartPull,
}

#[derive(Deserialize)]
struct PartPull {
    number: u64,
    url: String,
}

/// A plan's publication state (`planComment` on GitHub, `planDocument` on Linear).
#[derive(Deserialize)]
#[serde(tag = "state", rename_all = "camelCase")]
enum Publication {
    Unpublished,
    Pending,
    Published { url: String },
}

/// The fields of an entity's `metadata.json` read here (`pi/workflows/extensions/__lib/entity.ts`). A local Task
/// (tracker `local`) fails to parse: no item ID names it.
#[derive(Deserialize)]
#[serde(tag = "entity", rename_all = "camelCase")]
enum Metadata {
    Task { tracker: Tracker, branch: Branch },
    Epic(Parent),
    ParentTask(Parent),
}

#[derive(Deserialize)]
struct Branch {
    start: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Parent {
    tracker: Tracker,
    base: String,
    umbrella: Option<Umbrella>,
    accepted: Option<Accepted>,
    #[serde(default)]
    task_issues: Vec<TaskIssue>,
}

impl Parent {
    /// The branch the parent's own work lives on: its umbrella branch when it has one, else its base.
    fn own_branch(&self) -> &str {
        self.umbrella.as_ref().map_or(&self.base, |umbrella| &umbrella.name)
    }

    /// Where its children start: the umbrella branch under `umbrella` (none while it isn't recorded), else the base.
    fn child_base(&self) -> Option<&str> {
        match self.accepted.as_ref().map(|accepted| accepted.relation) {
            Some(Relation::Umbrella) => self.umbrella.as_ref().map(|umbrella| umbrella.name.as_str()),
            Some(Relation::None) | None => Some(&self.base),
        }
    }

    /// Whether one of its planned Tasks is `item`.
    fn lists(&self, item: &Item) -> bool {
        self.task_issues
            .iter()
            .any(|task| match (&task.item, item, &self.tracker) {
                (
                    TaskItem::Github { issue_number },
                    Item::GitHub { owner, repo, number },
                    Tracker::Github { repository, .. },
                ) => issue_number == number && repository.matches(owner, repo),
                (TaskItem::Linear { issue_id }, Item::LinearIssue { id }, Tracker::Linear(_)) => issue_id == id,
                (TaskItem::Github { .. } | TaskItem::Linear { .. }, _, _) => false,
            })
    }
}

#[derive(Deserialize)]
struct Umbrella {
    name: String,
}

#[derive(Deserialize)]
struct Accepted {
    relation: Relation,
}

#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "camelCase")]
enum Relation {
    None,
    Umbrella,
}

#[derive(Deserialize)]
struct TaskIssue {
    item: TaskItem,
}

#[derive(Deserialize)]
#[serde(tag = "provider", rename_all = "camelCase")]
enum TaskItem {
    #[serde(rename_all = "camelCase")]
    Github { issue_number: u64 },
    #[serde(rename_all = "camelCase")]
    Linear { issue_id: String },
}

/// An entity's tracker item.
#[derive(Deserialize)]
#[serde(tag = "provider", rename_all = "camelCase")]
enum Tracker {
    #[serde(rename_all = "camelCase")]
    Github {
        repository: Repository,
        external: GitHubIssue,
        #[serde(default)]
        plan_comment: Option<Publication>,
    },
    Linear(LinearRecord),
}

impl Tracker {
    /// Its item in the stable ID form sessions record.
    fn item_id(&self) -> String {
        match self {
            Tracker::Github {
                repository, external, ..
            } => format!(
                "github:{}/{}#{}",
                repository.owner, repository.repo, external.issue_number
            ),
            Tracker::Linear(LinearRecord::Issue { external, .. }) => format!("linear:issue:{}", external.issue_id),
            Tracker::Linear(LinearRecord::Project { external, .. }) => {
                format!("linear:project:{}", external.project_id)
            }
        }
    }

    /// How a list names it: `#12`, `ENG-12`; none for a Linear Project.
    fn reference(&self) -> Option<String> {
        match self {
            Tracker::Github { external, .. } => Some(format!("#{}", external.issue_number)),
            Tracker::Linear(LinearRecord::Issue { external, .. }) => external.identifier.clone(),
            Tracker::Linear(LinearRecord::Project { .. }) => None,
        }
    }

    /// A planned Task's item, in this parent's tracker.
    fn child_id(&self, task: &TaskItem) -> Option<String> {
        match (self, task) {
            (Tracker::Github { repository, .. }, TaskItem::Github { issue_number }) => Some(format!(
                "github:{}/{}#{issue_number}",
                repository.owner, repository.repo
            )),
            (Tracker::Linear(_), TaskItem::Linear { issue_id }) => Some(format!("linear:issue:{issue_id}")),
            (Tracker::Github { .. }, TaskItem::Linear { .. }) | (Tracker::Linear(_), TaskItem::Github { .. }) => None,
        }
    }

    fn is(&self, item: &Item) -> bool {
        match (self, item) {
            (
                Tracker::Github {
                    repository, external, ..
                },
                Item::GitHub { owner, repo, number },
            ) => external.issue_number == *number && repository.matches(owner, repo),
            (Tracker::Linear(LinearRecord::Issue { external, .. }), Item::LinearIssue { id }) => {
                &external.issue_id == id
            }
            (Tracker::Linear(LinearRecord::Project { external, .. }), Item::LinearProject { id }) => {
                &external.project_id == id
            }
            (Tracker::Github { .. } | Tracker::Linear(_), _) => false,
        }
    }
}

#[derive(Deserialize)]
struct Repository {
    owner: String,
    repo: String,
}

impl Repository {
    /// GitHub owner and repository names are case-insensitive.
    fn matches(&self, owner: &str, repo: &str) -> bool {
        self.owner.eq_ignore_ascii_case(owner) && self.repo.eq_ignore_ascii_case(repo)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GitHubIssue {
    issue_number: u64,
}

#[derive(Deserialize)]
#[serde(tag = "resource", rename_all = "camelCase")]
enum LinearRecord {
    #[serde(rename_all = "camelCase")]
    Issue {
        external: LinearIssue,
        #[serde(default)]
        plan_document: Option<Publication>,
    },
    #[serde(rename_all = "camelCase")]
    Project {
        external: LinearProject,
        #[serde(default)]
        plan_document: Option<Publication>,
    },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LinearIssue {
    issue_id: String,
    #[serde(default)]
    identifier: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LinearProject {
    project_id: String,
}

/// Every entity directory: Epics and standalone Tasks, their Tasks, and one subtask level below those.
fn entity_dirs(local: &Path) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    for top in [local.join("epics"), local.join("tasks")]
        .iter()
        .flat_map(|root| subfolders(root))
    {
        for child in subfolders(&top.join("tasks")) {
            dirs.extend(subfolders(&child.join("tasks")));
            dirs.push(child);
        }
        dirs.push(top);
    }
    dirs
}

fn read_metadata(dir: &Path) -> Option<Metadata> {
    serde_json::from_slice(&std::fs::read(dir.join("metadata.json")).ok()?).ok()
}

/// An incoming-PR review the pi package's `/pr` tools recorded for this checkout. The record is
/// `.piton/.local/pull-requests/<number>/checkout.json`; the fields read here are a contract with
/// `pi/workflows/extensions/pr/state.ts` (see "Workers" in docs/design.md).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PrReview {
    /// Review or fixes, with HEAD, index, and files on disk exactly as the tool left them and nothing untracked.
    Pristine { number: u64 },
    /// Review or fixes that the maintainer changed since; Git status reports the changes.
    Changed { number: u64 },
    /// A rebase in progress or unpublished, or a fix commit not yet published: commits or progress on no branch.
    Unpublished { number: u64, phase: &'static str },
}

/// The review recorded for this checkout, if any. Records for other checkouts, finished (`prepared`, `restored`)
/// reviews, and unreadable records don't count.
pub fn pr_review(checkout: &Path) -> Option<PrReview> {
    let records = checkout.join(SHARED_PATH).join("pull-requests");
    let canonical = std::fs::canonicalize(checkout).ok()?;
    std::fs::read_dir(&records).ok()?.flatten().find_map(|entry| {
        let number: u64 = entry.file_name().to_str()?.parse().ok()?;
        let record: ReviewRecord =
            serde_json::from_slice(&std::fs::read(entry.path().join("checkout.json")).ok()?).ok()?;
        if std::fs::canonicalize(&record.location.root).ok()? != canonical {
            return None;
        }
        match record.phase {
            ReviewPhase::Prepared | ReviewPhase::Restored => None,
            ReviewPhase::ContributorReview | ReviewPhase::Fixes => {
                let state = record.workspace?;
                Some(match matches_review(&canonical, &state) {
                    true => PrReview::Pristine { number },
                    false => PrReview::Changed { number },
                })
            }
            ReviewPhase::Rebasing => Some(PrReview::Unpublished {
                number,
                phase: "rebase",
            }),
            ReviewPhase::Rebased => Some(PrReview::Unpublished {
                number,
                phase: "rebase result",
            }),
            ReviewPhase::CommittingFixes | ReviewPhase::CommittedFixes => Some(PrReview::Unpublished {
                number,
                phase: "fix commit",
            }),
        }
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum ReviewPhase {
    Prepared,
    ContributorReview,
    Fixes,
    Rebasing,
    Rebased,
    CommittingFixes,
    CommittedFixes,
    Restored,
}

#[derive(Deserialize)]
struct ReviewRecord {
    phase: ReviewPhase,
    location: ReviewLocation,
    workspace: Option<ReviewWorkspace>,
}

#[derive(Deserialize)]
struct ReviewLocation {
    root: PathBuf,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReviewWorkspace {
    head_sha: String,
    index_tree: String,
    disk_commit: String,
}

fn matches_review(checkout: &Path, state: &ReviewWorkspace) -> bool {
    let sha = |s: &str| s.len() >= 40 && s.bytes().all(|b| b.is_ascii_hexdigit());
    if ![&state.head_sha, &state.index_tree, &state.disk_commit]
        .iter()
        .all(|s| sha(s))
    {
        return false;
    }
    let head = git_ok(checkout, &["rev-parse", "--verify", "HEAD"]);
    let detached = git_ok(checkout, &["symbolic-ref", "--quiet", "HEAD"]).is_err();
    let index = git_ok(checkout, &["write-tree"]);
    if head.as_deref() != Ok(state.head_sha.as_str()) || !detached || index.as_deref() != Ok(state.index_tree.as_str())
    {
        return false;
    }
    // The files on disk against the recorded disk commit, through a throwaway index so the real one is untouched.
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default();
    let scratch = std::env::temp_dir().join(format!("piton-pr-review-{}-{nanos}.index", std::process::id()));
    let with_index = |args: &[&str]| {
        super::git::command(checkout, args)
            .env("GIT_INDEX_FILE", &scratch)
            .output()
            .ok()
    };
    let ok = |out: Option<std::process::Output>| out.filter(|o| o.status.success());
    let clean = ok(with_index(&["read-tree", &state.disk_commit])).is_some()
        && ok(with_index(&["update-index", "-q", "--refresh"])).is_some()
        && ok(with_index(&["diff-files", "--quiet", "--ignore-submodules=all"])).is_some()
        && ok(with_index(&["ls-files", "--others", "--exclude-standard", "-z"])).is_some_and(|o| o.stdout.is_empty());
    let _ = std::fs::remove_file(&scratch);
    clean
}

use super::git::read as git_ok;

#[cfg(test)]
mod tests {
    use super::*;

    /// The records the pi package writes (validated against its schema by `pi/tests/workflow-worker-bases.test.ts`),
    /// laid out in a source's `.piton/.local`, and the base each work item gets.
    const FIXTURE: &str = include_str!("../../../pi/tests/fixtures/worker-bases.json");

    fn project() -> (tempfile::TempDir, serde_json::Value) {
        let fixture: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        let dir = tempfile::tempdir().unwrap();
        for (path, metadata) in fixture["entities"].as_object().unwrap() {
            let entity = dir.path().join(SHARED_PATH).join(path);
            std::fs::create_dir_all(&entity).unwrap();
            std::fs::write(entity.join("metadata.json"), metadata.to_string()).unwrap();
        }
        (dir, fixture)
    }

    fn expected(case: &serde_json::Value) -> Option<WorkBase> {
        let base = case.get("base").filter(|base| !base.is_null())?;
        let branch = base["branch"].as_str().unwrap().to_string();
        Some(match base["kind"].as_str().unwrap() {
            "task" => WorkBase::Task { branch },
            "plannedTask" => WorkBase::PlannedTask { branch },
            "parent" => WorkBase::Parent { branch },
            other => panic!("unknown base kind {other}"),
        })
    }

    /// A started Task's plan and pull requests: a published plan comment, and its PR from `resource-ids.json`; a Task in
    /// parts lists its finished parts' PRs first; an unpublished plan has no page; an unknown item has no record.
    #[test]
    fn a_work_items_plan_and_pull_requests_come_from_its_records() {
        let (dir, _) = project();
        let task = dir.path().join(SHARED_PATH).join("epics/10-rollout/tasks/12-cli");
        assert_eq!(
            work_for(dir.path(), "github:acme/app#12"),
            Some(WorkRecord::default()),
            "an unpublished plan, no PR yet"
        );
        let mut metadata: serde_json::Value =
            serde_json::from_slice(&std::fs::read(task.join("metadata.json")).unwrap()).unwrap();
        metadata["tracker"]["planComment"] = serde_json::json!({
            "state": "published", "token": "t", "id": 7, "url": "https://github.com/acme/app/issues/12#issuecomment-7"
        });
        metadata["parts"] = serde_json::json!({
            "shipped": [{"branch": "12-cli", "title": "First", "outcome": "merged",
                         "pullRequest": {"number": 40, "url": "https://github.com/acme/app/pull/40"}}],
            "current": {"state": "working", "branch": "12-two"}
        });
        std::fs::write(task.join("metadata.json"), metadata.to_string()).unwrap();
        std::fs::write(
            task.join("resource-ids.json"),
            serde_json::json!({"entity": "12-cli", "resourceIds": [
                {"scope": {"kind": "github-project-item"}, "value": {"itemId": 1}},
                {"scope": {"kind": "github-pull-request"}, "value": {"number": 45, "url": "https://github.com/acme/app/pull/45"}},
                {"scope": {"kind": "github-pull-request"}, "value": {"number": 40, "url": "https://github.com/acme/app/pull/40"}}
            ]})
            .to_string(),
        )
        .unwrap();
        let record = work_for(dir.path(), "github:ACME/app#12").unwrap();
        assert_eq!(
            record.plan.as_deref(),
            Some("https://github.com/acme/app/issues/12#issuecomment-7")
        );
        assert_eq!(
            record.pull_requests.iter().map(|p| p.number).collect::<Vec<_>>(),
            [40, 45],
            "each once, the finished part first"
        );
        assert_eq!(work_for(dir.path(), "github:acme/app#99"), None);
    }

    /// Entity folders in issue order: by their number, not their name (`100-x` after `99-y`).
    #[test]
    fn folders_are_in_issue_order() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["100-later", "99-first", "20261001-local", "notes"] {
            std::fs::create_dir_all(dir.path().join(name)).unwrap();
        }
        let names: Vec<String> = subfolders(dir.path())
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names, ["99-first", "100-later", "20261001-local", "notes"]);
    }

    /// A parent's Work lists its children's PRs, each naming its child, after its own (none here: no umbrella branch).
    #[test]
    fn a_parents_pull_requests_are_its_childrens() {
        let (dir, _) = project();
        let epic = dir.path().join(SHARED_PATH).join("epics/10-rollout");
        let pulls = |entity: &str, number: u64| {
            serde_json::json!({"entity": entity, "resourceIds": [
                {"scope": {"kind": "github-pull-request"},
                 "value": {"number": number, "url": format!("https://github.com/acme/app/pull/{number}")}}
            ]})
            .to_string()
        };
        std::fs::write(epic.join("tasks/12-cli/resource-ids.json"), pulls("12-cli", 41)).unwrap();
        std::fs::write(epic.join("tasks/13-docs/resource-ids.json"), pulls("13-docs", 42)).unwrap();
        let record = work_for(dir.path(), "github:acme/app#10").unwrap();
        assert_eq!(
            record
                .pull_requests
                .iter()
                .map(|p| (p.number, p.child.as_deref()))
                .collect::<Vec<_>>(),
            [(41, Some("#12")), (42, Some("#13"))]
        );
        assert_eq!(
            work_for(dir.path(), "github:acme/app#12").unwrap().pull_requests[0].child,
            None,
            "a Task's own PR names no child"
        );
    }

    /// The fixture's Epic lists its three planned Tasks and has two started under it; the started Task's own record is
    /// one of them, not a second child. A standalone Task is no parent.
    #[test]
    fn parents_list_their_childrens_items() {
        let (dir, _) = project();
        let parents = parents(dir.path());
        let rollout = parents.iter().find(|p| p.item_id == "github:acme/app#10").unwrap();
        assert_eq!(rollout.kind, ParentKind::Epic);
        assert_eq!(rollout.reference.as_deref(), Some("#10"));
        assert_eq!(rollout.title, "Rollout");
        assert_eq!(
            rollout.children,
            ["github:acme/app#11", "github:acme/app#12", "github:acme/app#13"],
            "each once"
        );
        assert!(
            !parents.iter().any(|p| p.item_id == "github:acme/app#30"),
            "a standalone Task"
        );
        assert!(same_item("github:ACME/App#12", "github:acme/app#12"));
        assert!(!same_item("github:acme/app#12", "github:acme/app#13"));
        assert!(!same_item("pr:whatever", "pr:whatever"), "not an item");
    }

    #[test]
    fn a_work_items_base_comes_from_the_workflows_records() {
        let (dir, fixture) = project();
        for case in fixture["cases"].as_array().unwrap() {
            let item = case["item"].as_str().unwrap();
            assert_eq!(base_for(dir.path(), item), expected(case), "{item}");
        }
    }

    /// A parent with no recorded Task issues (written before they were), an `umbrella` relation with no recorded
    /// branch, and unreadable metadata give no answer; the `none` relation gives the parent's base.
    #[test]
    fn incomplete_records_give_no_answer() {
        let (dir, _) = project();
        let epic = dir.path().join(SHARED_PATH).join("epics/10-rollout/metadata.json");
        let original: serde_json::Value = serde_json::from_slice(&std::fs::read(&epic).unwrap()).unwrap();
        let write = |change: &dyn Fn(&mut serde_json::Map<String, serde_json::Value>)| {
            let mut metadata = original.clone();
            change(metadata.as_object_mut().unwrap());
            std::fs::write(&epic, metadata.to_string()).unwrap();
        };
        let planned = || base_for(dir.path(), "github:acme/app#11");

        write(&|m| {
            m.remove("taskIssues");
        });
        assert_eq!(planned(), None);
        write(&|m| {
            m.remove("umbrella");
        });
        assert_eq!(planned(), None);
        write(&|m| {
            m["accepted"]["relation"] = "none".into();
        });
        assert_eq!(planned(), Some(WorkBase::PlannedTask { branch: "main".into() }));
        std::fs::write(&epic, "{").unwrap();
        assert_eq!(planned(), None);
        // A started Task's own record still answers.
        assert_eq!(
            base_for(dir.path(), "github:acme/app#12"),
            Some(WorkBase::Task {
                branch: "10-rollout".into()
            })
        );
    }

    #[test]
    fn no_shared_folder_means_no_record() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(base_for(dir.path(), "github:acme/app#1"), None);
    }
}
