//! A session's work item and pull requests as they are now, for its context panel: the item's tracker Status (and
//! Phase, on a GitHub Project that has the field), and each pull request's state and checks on the forge. One round
//! trip per role, read with the role's MCP credential as the lists are; a role that's off is skipped, and one that
//! fails is a problem next to the other's facts. A Status or Phase name is mapped to the workflow's lifecycle and Phase
//! by the tracker's configuration, which the daemon keeps ([`Names`] maps them back for display).

use serde_json::{Value, json};

use super::{
    Context, ListedRole, Target, TrackerError,
    http::{Authorization, Client},
};
use crate::{
    config::tables::tracker::{PhaseValues, StatusValues, TrackerProvider},
    relations::{ItemId, ItemStatus, Lifecycle, Phase, PhaseRead, Repository},
    session::context::{Checks, PullState},
};

/// What the tracker says about the item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ItemState {
    pub url: Option<String>,
    /// None when the item has no Status there (not on the board).
    pub status: Option<ItemStatus>,
    pub phase: PhaseRead,
}

/// What the forge says about one pull request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PullStateNow {
    pub number: u64,
    pub state: PullState,
    pub checks: Option<Checks>,
}

/// Both roles' answers, each read on its own. `item` is none when the tracker wasn't read, or doesn't know the item;
/// `pulls` names the forge's repository when it was read.
#[derive(Debug, Default)]
pub struct Live {
    pub item: Option<ItemState>,
    pub pulls: Option<(Repository, Vec<PullStateNow>)>,
    pub problems: Vec<(ListedRole, String)>,
}

/// The names a workspace's tracker shows for each lifecycle and Phase, to show a kept value as the tracker names it.
#[derive(Debug, Clone, PartialEq)]
pub struct Names {
    issues: StatusValues,
    /// A Linear Project's Status names; GitHub's are the issues'.
    projects: StatusValues,
    phase: Option<PhaseValues>,
}

impl Names {
    /// A kept Status as the tracker names it, for `item`'s kind.
    pub fn status(&self, item: &ItemId, status: &ItemStatus) -> String {
        let values = match item {
            ItemId::GitHub { .. } | ItemId::LinearIssue { .. } => &self.issues,
            ItemId::LinearProject { .. } => &self.projects,
        };
        match status {
            ItemStatus::Lifecycle { lifecycle } => lifecycle_name(values, *lifecycle).to_string(),
            ItemStatus::Unmapped { name } => name.clone(),
        }
    }

    /// A kept Phase as the tracker names it; none when the tracker has no Phase field.
    pub fn phase(&self, phase: Phase) -> Option<String> {
        self.phase.as_ref().map(|values| phase_name(values, phase).to_string())
    }
}

/// `workspace`'s tracker's names; none when it has no tracker.
pub fn names(context: &Context<'_>, workspace: &std::path::Path) -> Option<Names> {
    let workspace = crate::launch::resolve_workspace(workspace).ok()?;
    let trust = (context.trust)(&workspace).ok()?;
    let resolved = crate::config::resolve(
        &workspace,
        &context.config.paths,
        crate::config::Runtime::Host,
        &trust.filter(),
    )
    .ok()?;
    match resolved.tracker.ok()? {
        crate::config::Role::On { config, .. } => Some(match config {
            TrackerProvider::GitHub(github) => Names {
                issues: github.fields.status.values.clone(),
                projects: github.fields.status.values.clone(),
                phase: github.fields.phase.as_ref().map(|p| p.values.clone()),
            },
            TrackerProvider::Linear(linear) => Names {
                issues: linear.statuses.issues.clone(),
                projects: linear.statuses.projects.clone(),
                phase: None,
            },
        }),
        crate::config::Role::Off(_) => None,
    }
}

fn lifecycle_name(values: &StatusValues, lifecycle: Lifecycle) -> &str {
    match lifecycle {
        Lifecycle::Backlog => values.backlog.as_str(),
        Lifecycle::Todo => values.todo.as_str(),
        Lifecycle::InProgress => values.in_progress.as_str(),
        Lifecycle::InReview => values.in_review.as_str(),
        Lifecycle::Done => values.done.as_str(),
        Lifecycle::Canceled => values.canceled.as_str(),
    }
}

fn phase_name(values: &PhaseValues, phase: Phase) -> &str {
    match phase {
        Phase::Planning => values.planning.as_str(),
        Phase::Execution => values.execution.as_str(),
        Phase::SelfReview => values.self_review.as_str(),
    }
}

/// A Status name as the workflow's lifecycle, by the configured names; a name the configuration doesn't list is kept
/// as it is.
fn status_of(values: &StatusValues, name: String) -> ItemStatus {
    let lifecycle = [
        Lifecycle::Backlog,
        Lifecycle::Todo,
        Lifecycle::InProgress,
        Lifecycle::InReview,
        Lifecycle::Done,
        Lifecycle::Canceled,
    ]
    .into_iter()
    .find(|lifecycle| lifecycle_name(values, *lifecycle) == name);
    match lifecycle {
        Some(lifecycle) => ItemStatus::Lifecycle { lifecycle },
        None => ItemStatus::Unmapped { name },
    }
}

/// A Phase name as the workflow's Phase, by the configured names; a name the configuration doesn't list is none.
fn phase_of(values: &PhaseValues, name: Option<&str>) -> Option<Phase> {
    let name = name?;
    [Phase::Planning, Phase::Execution, Phase::SelfReview]
        .into_iter()
        .find(|phase| phase_name(values, *phase) == name)
}

/// The item `item_id` names and the pull requests `pulls` (numbers in the forge's repository), as `workspace`'s tracker
/// and forge say now.
pub async fn read(context: &Context<'_>, workspace: &std::path::Path, item_id: Option<&str>, pulls: &[u64]) -> Live {
    let mut timings = super::Timings::default();
    let mut live = Live::default();
    let roles = match super::target(context, workspace, &mut timings).await {
        Ok(Target::Roles(roles)) => *roles,
        Ok(Target::WorkflowsOff(_) | Target::NoTracker(_)) => return live,
        Err(e) => {
            live.problems.push((ListedRole::Tracker, e.to_string()));
            return live;
        }
    };
    if let (Some(tracker), Some(item_id)) = (roles.tracker, item_id) {
        match tracker {
            Ok(connection) => match item_state(&connection.client, &connection.tracker, item_id).await {
                Ok(state) => live.item = state,
                Err(e) => live.problems.push((ListedRole::Tracker, e.to_string())),
            },
            Err(e) => live.problems.push((ListedRole::Tracker, e.to_string())),
        }
    }
    if let (Some(forge), false) = (roles.forge, pulls.is_empty()) {
        match forge {
            Ok(connection) => match pull_states(&connection.client, &connection.forge, pulls).await {
                Ok(states) => {
                    let name = format!(
                        "{}/{}",
                        connection.forge.repository.owner.as_str(),
                        connection.forge.repository.repo.as_str()
                    );
                    match Repository::try_from(name) {
                        Ok(repository) => live.pulls = Some((repository, states)),
                        Err(e) => live.problems.push((ListedRole::Forge, e)),
                    }
                }
                Err(e) => live.problems.push((ListedRole::Forge, e.to_string())),
            },
            Err(e) => live.problems.push((ListedRole::Forge, e.to_string())),
        }
    }
    live
}

/// The item's Status (and Phase) from the tracker. `None` when the tracker doesn't know it (another repository's issue).
async fn item_state(
    client: &Client,
    tracker: &TrackerProvider,
    item_id: &str,
) -> Result<Option<ItemState>, TrackerError> {
    match tracker {
        TrackerProvider::GitHub(config) => {
            let Some((repository, number)) = item_id
                .strip_prefix("github:")
                .and_then(|rest| rest.rsplit_once('#'))
                .and_then(|(repo, n)| Some((repo, n.parse::<u64>().ok()?)))
            else {
                return Ok(None);
            };
            if !repository.eq_ignore_ascii_case(&super::github::repository(config)) {
                return Ok(None);
            }
            let phase = config
                .fields
                .phase
                .as_ref()
                .map_or("", |p| p.field.as_str())
                .to_string();
            let query = "query($owner: String!, $repo: String!, $number: Int!, $status: String!, $phase: String!) { \
                repository(owner: $owner, name: $repo) { issue(number: $number) { url projectItems(first: 20) { nodes { \
                project { number owner { ... on User { login } ... on Organization { login } } } \
                status: fieldValueByName(name: $status) { ... on ProjectV2ItemFieldSingleSelectValue { name } } \
                phase: fieldValueByName(name: $phase) { ... on ProjectV2ItemFieldSingleSelectValue { name } } \
                } } } } }";
            let data = client
                .data(
                    client.endpoints().github.as_str(),
                    Authorization::Bearer,
                    query,
                    json!({
                        "owner": config.repository.owner.as_str(),
                        "repo": config.repository.repo.as_str(),
                        "number": number,
                        "status": config.fields.status.field.as_str(),
                        "phase": phase,
                    }),
                )
                .await?;
            Ok(github_item(&data, config))
        }
        TrackerProvider::Linear(linear) => {
            let (id, query, values) = match ItemId::parse(item_id) {
                Some(ItemId::LinearIssue { id }) => (
                    id,
                    "query($id: String!) { node: issue(id: $id) { url state { name } } }",
                    &linear.statuses.issues,
                ),
                Some(ItemId::LinearProject { id }) => (
                    id,
                    "query($id: String!) { node: project(id: $id) { url status { name } } }",
                    &linear.statuses.projects,
                ),
                Some(ItemId::GitHub { .. }) | None => return Ok(None),
            };
            let data = client
                .data(
                    client.endpoints().linear.as_str(),
                    Authorization::Key,
                    query,
                    json!({"id": id}),
                )
                .await?;
            let node = data.get("node").filter(|n| !n.is_null());
            Ok(node.map(|node| ItemState {
                url: node.get("url").and_then(Value::as_str).map(str::to_string),
                status: node
                    .pointer("/state/name")
                    .or_else(|| node.pointer("/status/name"))
                    .and_then(Value::as_str)
                    .map(|name| status_of(values, name.to_string())),
                phase: PhaseRead::Unread,
            }))
        }
    }
}

/// The issue's URL and its item on the configured Project board: its Status and Phase there.
fn github_item(data: &Value, config: &crate::config::tables::tracker::GitHubTracker) -> Option<ItemState> {
    let issue = data.pointer("/repository/issue").filter(|i| !i.is_null())?;
    let item = issue
        .pointer("/projectItems/nodes")
        .and_then(Value::as_array)
        .and_then(|nodes| {
            nodes.iter().find(|node| {
                node.pointer("/project/number").and_then(Value::as_u64) == Some(config.project.number.get())
                    && node
                        .pointer("/project/owner/login")
                        .and_then(Value::as_str)
                        .is_some_and(|login| login.eq_ignore_ascii_case(config.project.owner.as_str()))
            })
        });
    let name = |field: &str| {
        item.and_then(|item| item.pointer(&format!("/{field}/name")))
            .and_then(Value::as_str)
            .map(str::to_string)
    };
    Some(ItemState {
        url: issue.get("url").and_then(Value::as_str).map(str::to_string),
        status: name("status").map(|name| status_of(&config.fields.status.values, name)),
        phase: match &config.fields.phase {
            // An item that isn't on the board shows no Phase there.
            Some(field) => PhaseRead::Read(phase_of(&field.values, name("phase").as_deref())),
            None => PhaseRead::Unread,
        },
    })
}

/// Each pull request's state and its head commit's checks, in one query.
async fn pull_states(
    client: &Client,
    forge: &crate::config::tables::forge::GitHubForge,
    pulls: &[u64],
) -> Result<Vec<PullStateNow>, TrackerError> {
    let fields: Vec<String> = pulls
        .iter()
        .map(|n| {
            format!(
                "p{n}: pullRequest(number: {n}) {{ number state isDraft \
                 commits(last: 1) {{ nodes {{ commit {{ statusCheckRollup {{ state }} }} }} }} }}"
            )
        })
        .collect();
    let query = format!(
        "query($owner: String!, $repo: String!) {{ repository(owner: $owner, name: $repo) {{ {} }} }}",
        fields.join(" ")
    );
    let data = client
        .data(
            client.endpoints().github.as_str(),
            Authorization::Bearer,
            &query,
            json!({"owner": forge.repository.owner.as_str(), "repo": forge.repository.repo.as_str()}),
        )
        .await?;
    Ok(parse_pulls(&data))
}

fn parse_pulls(data: &Value) -> Vec<PullStateNow> {
    let Some(repository) = data.get("repository").and_then(Value::as_object) else {
        return Vec::new();
    };
    let mut pulls: Vec<PullStateNow> = repository
        .values()
        .filter_map(|pull| {
            let number = pull.get("number")?.as_u64()?;
            let state = match (
                pull.get("state")?.as_str()?,
                pull.get("isDraft").and_then(Value::as_bool),
            ) {
                ("MERGED", _) => PullState::Merged,
                ("CLOSED", _) => PullState::Closed,
                (_, Some(true)) => PullState::Draft,
                _ => PullState::Open,
            };
            let checks = pull
                .pointer("/commits/nodes/0/commit/statusCheckRollup/state")
                .and_then(Value::as_str)
                .and_then(|state| match state {
                    "SUCCESS" => Some(Checks::Passing),
                    "FAILURE" | "ERROR" => Some(Checks::Failing),
                    "PENDING" | "EXPECTED" => Some(Checks::Pending),
                    _ => None,
                });
            Some(PullStateNow { number, state, checks })
        })
        .collect();
    pulls.sort_by_key(|p| p.number);
    pulls
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    fn statuses() -> StatusValues {
        serde_json::from_value(json!({
            "backlog": "Backlog", "todo": "Todo", "in_progress": "In Progress",
            "in_review": "In Review", "done": "Done", "canceled": "Canceled"
        }))
        .unwrap()
    }

    fn phases() -> PhaseValues {
        serde_json::from_value(json!({"planning": "Planning", "execution": "Execution", "self_review": "Self-Review"}))
            .unwrap()
    }

    /// A GitHub tracker's names, with a Phase field.
    pub(crate) fn names() -> Names {
        Names {
            issues: statuses(),
            projects: statuses(),
            phase: Some(phases()),
        }
    }

    /// Status names map to the lifecycle by the configured names, both ways; a name the configuration doesn't list is
    /// kept as found. A Phase name maps to the workflow's Phase; one it doesn't list is none.
    #[test]
    fn status_and_phase_names_map_by_the_configuration() {
        let values = statuses();
        let progress = status_of(&values, "In Progress".into());
        assert_eq!(
            progress,
            ItemStatus::Lifecycle {
                lifecycle: Lifecycle::InProgress
            }
        );
        let blocked = status_of(&values, "Blocked".into());
        assert_eq!(blocked, ItemStatus::Unmapped { name: "Blocked".into() });
        let item: ItemId = "github:o/r#1".parse().unwrap();
        assert_eq!(names().status(&item, &progress), "In Progress");
        assert_eq!(names().status(&item, &blocked), "Blocked");

        assert_eq!(phase_of(&phases(), Some("Self-Review")), Some(Phase::SelfReview));
        assert_eq!(phase_of(&phases(), Some("Blocked")), None);
        assert_eq!(phase_of(&phases(), None), None);
        assert_eq!(names().phase(Phase::Execution).as_deref(), Some("Execution"));
        let no_phase = Names { phase: None, ..names() };
        assert_eq!(no_phase.phase(Phase::Execution), None);
    }

    /// A GitHub item's Status and Phase come from its item on the configured board; a board without a Phase field
    /// doesn't read Phase, and an issue that isn't on the board reads no Phase.
    #[test]
    fn a_github_items_board_values_are_read() {
        let config: crate::config::tables::tracker::GitHubTracker = serde_json::from_value(json!({
            "provider": "github", "mcp_server": "github",
            "repository": {"owner": "o", "repo": "r"},
            "project": {"owner": "o", "owner_type": "user", "number": 2},
            "fields": {
                "status": {"field": "Status", "values": {
                    "backlog": "Backlog", "todo": "Todo", "in_progress": "In Progress",
                    "in_review": "In Review", "done": "Done", "canceled": "Canceled"}},
                "phase": {"field": "Phase", "values": {
                    "planning": "Planning", "execution": "Execution", "self_review": "Self-Review"}},
                "priority": {"scope": "project", "field": "Priority", "values": ["High"]}
            }
        }))
        .unwrap();
        let on_board = json!({"repository": {"issue": {"url": "https://u", "projectItems": {"nodes": [
            {"project": {"number": 2, "owner": {"login": "O"}},
             "status": {"name": "In Review"}, "phase": {"name": "Execution"}}
        ]}}}});
        assert_eq!(
            github_item(&on_board, &config),
            Some(ItemState {
                url: Some("https://u".into()),
                status: Some(ItemStatus::Lifecycle {
                    lifecycle: Lifecycle::InReview
                }),
                phase: PhaseRead::Read(Some(Phase::Execution)),
            })
        );
        let off_board = json!({"repository": {"issue": {"url": "https://u", "projectItems": {"nodes": []}}}});
        assert_eq!(
            github_item(&off_board, &config).map(|s| (s.status, s.phase)),
            Some((None, PhaseRead::Read(None)))
        );
        let mut no_phase = config.clone();
        no_phase.fields.phase = None;
        assert_eq!(
            github_item(&on_board, &no_phase).map(|s| s.phase),
            Some(PhaseRead::Unread)
        );
    }

    #[test]
    fn reads_pull_states_and_checks() {
        let data = json!({"repository": {
            "p45": {"number": 45, "state": "OPEN", "isDraft": false,
                    "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE"}}}]}},
            "p40": {"number": 40, "state": "MERGED", "isDraft": false,
                    "commits": {"nodes": [{"commit": {"statusCheckRollup": null}}]}},
            "p46": {"number": 46, "state": "OPEN", "isDraft": true, "commits": {"nodes": []}},
            "p47": null
        }});
        assert_eq!(
            parse_pulls(&data),
            [
                PullStateNow {
                    number: 40,
                    state: PullState::Merged,
                    checks: None
                },
                PullStateNow {
                    number: 45,
                    state: PullState::Open,
                    checks: Some(Checks::Failing)
                },
                PullStateNow {
                    number: 46,
                    state: PullState::Draft,
                    checks: None
                },
            ]
        );
    }
}
