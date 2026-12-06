//! A session's work item and pull requests as they are now, for its context panel: the item's tracker Status (and
//! Phase, on a GitHub Project that has the field), and each pull request's state and checks on the forge. One round
//! trip per role, read with the role's MCP credential as the lists are; a role that's off is skipped, and one that
//! fails is a problem next to the other's facts.

use serde_json::{Value, json};

use super::{
    Context, ListedRole, Target, TrackerError,
    http::{Authorization, Client},
};
use crate::{
    config::tables::tracker::TrackerProvider,
    session::context::{Checks, PullState},
};

/// What the tracker says about the item.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ItemState {
    pub url: Option<String>,
    pub status: Option<String>,
    pub phase: Option<String>,
}

/// What the forge says about one pull request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PullStateNow {
    pub number: u64,
    pub state: PullState,
    pub checks: Option<Checks>,
}

/// Both roles' answers, each read on its own.
#[derive(Debug, Default)]
pub struct Live {
    pub item: Option<ItemState>,
    pub pulls: Vec<PullStateNow>,
    pub problems: Vec<(ListedRole, String)>,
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
                Ok(states) => live.pulls = states,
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
        TrackerProvider::Linear(_) => {
            let Some(id) = item_id
                .strip_prefix("linear:issue:")
                .or_else(|| item_id.strip_prefix("linear:project:"))
            else {
                return Ok(None);
            };
            let query = match item_id.starts_with("linear:issue:") {
                true => "query($id: String!) { node: issue(id: $id) { url state { name } } }",
                false => "query($id: String!) { node: project(id: $id) { url status { name } } }",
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
                    .map(str::to_string),
                phase: None,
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
        status: name("status"),
        phase: config.fields.phase.as_ref().and_then(|_| name("phase")),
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
mod tests {
    use super::*;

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
