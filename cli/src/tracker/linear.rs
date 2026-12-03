//! A Linear team as the tracker: its open issues (Tasks, with their Project as parent) and Projects (Epics). Each
//! request is one round trip in which the server filters, sorts, and limits Projects and issues together, leaving out
//! the project's worker items (`id: {nin}`):
//!
//! - open: the state's (issue) or status's (Project) type isn't `completed` or `canceled`, which also leaves out a team's
//!   other closed states (Linear's default Duplicate), and its name isn't the configured Done or Canceled;
//! - by Priority: `sort: priority` descending with no priority last (Linear numbers Urgent 1 to Low 4 and sorts them
//!   from most to least urgent that way; checked live), issues tie-broken by `prioritySortOrder`, Projects by manual
//!   order; Projects come first within a Priority when the two are merged here;
//! - recent: both sorted by `createdAt`, merged here by creation time;
//! - search: Projects whose name contains the text, then `searchIssues` (relevance order), or the issue a reference
//!   names.
//!
//! The team is configured by name, key, or ID; the filter matches it directly (a UUID by ID, anything else by key or
//! name), so no team lookup goes first. The credential goes in the header as is (an API key), and a 400 or 401 retries
//! the same request with `Bearer` (an OAuth token), as the pi package tries them.

use serde_json::{Value, json};

use super::{
    Item, ItemKind, LIST_LIMIT, Lifecycle, List, Parent, SEARCH_LIMIT, TrackerError,
    http::{Authorization, Client, HttpError, Posted, at},
};
use crate::config::tables::tracker::{LinearTracker, StatusValues};

pub const HOST: &str = "api.linear.app";

const ISSUE_FIELDS: &str = "id identifier title url priority priorityLabel createdAt state { name type } \
                            project { id name } team { id }";
const PROJECT_FIELDS: &str = "id name url priority priorityLabel createdAt status { name type }";

/// Projects and issues, each one page, filtered and sorted by the server, in one request.
fn lists_query() -> String {
    format!(
        "query($first: Int!, $projects: ProjectFilter!, $projectSort: [ProjectSortInput!], $issues: IssueFilter!, \
         $issueSort: [IssueSortInput!]) {{ \
         projects(first: $first, filter: $projects, sort: $projectSort) {{ nodes {{ {PROJECT_FIELDS} }} }} \
         issues(first: $first, filter: $issues, sort: $issueSort) {{ nodes {{ {ISSUE_FIELDS} }} }} }}"
    )
}

/// Projects whose name contains the text, and Linear's issue search, in one request.
fn search_query() -> String {
    format!(
        "query($first: Int!, $text: String!, $projects: ProjectFilter!, $issues: IssueFilter!) {{ \
         projects(first: $first, filter: $projects) {{ nodes {{ {PROJECT_FIELDS} }} }} \
         searchIssues(term: $text, first: $first, filter: $issues) {{ nodes {{ {ISSUE_FIELDS} }} }} }}"
    )
}

fn issue_query() -> String {
    format!("query($id: String!) {{ issue(id: $id) {{ {ISSUE_FIELDS} team {{ id key name }} }} }}")
}

/// A Project by its UUID or slug ID (a link's), with its teams to check it's the configured team's.
fn project_query() -> String {
    format!("query($id: String!) {{ project(id: $id) {{ {PROJECT_FIELDS} teams {{ nodes {{ id key name }} }} }} }}")
}

/// Whether `team` is a Linear ID (a UUID) rather than a key or name.
fn is_uuid(team: &str) -> bool {
    let groups: Vec<&str> = team.split('-').collect();
    groups.iter().map(|g| g.len()).eq([8, 4, 4, 4, 12])
        && groups.iter().all(|g| g.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// The configured team as a `TeamFilter`: by ID for a UUID, else by key or name.
pub fn team_filter(team: &str) -> Value {
    match is_uuid(team) {
        true => json!({"id": {"eq": team}}),
        false => json!({"or": [{"key": {"eq": team}}, {"name": {"eq": team}}]}),
    }
}

/// An open-state filter: a type that isn't closed, and a name that isn't the configured Done or Canceled.
fn open_filter(values: &StatusValues) -> Value {
    json!({
        "type": {"nin": ["completed", "canceled"]},
        "name": {"nin": [values.done.as_str(), values.canceled.as_str()]},
    })
}

/// The worker item IDs of Linear issues and Projects: `linear:issue:<uuid>`, `linear:project:<uuid>`.
fn active_ids<'a>(active: &'a [String], prefix: &str) -> Vec<&'a str> {
    active.iter().filter_map(|id| id.strip_prefix(prefix)).collect()
}

/// The filters for the team's open Projects and issues, without the project's worker items.
pub fn filters(config: &LinearTracker, active: &[String]) -> (Value, Value) {
    let team = team_filter(config.team.as_str());
    let mut projects = json!({
        "accessibleTeams": {"some": team.clone()},
        "status": open_filter(&config.statuses.projects),
    });
    let mut issues = json!({
        "team": team,
        "state": open_filter(&config.statuses.issues),
    });
    let project_ids = active_ids(active, "linear:project:");
    if !project_ids.is_empty() {
        projects["id"] = json!({"nin": project_ids});
    }
    let issue_ids = active_ids(active, "linear:issue:");
    if !issue_ids.is_empty() {
        issues["id"] = json!({"nin": issue_ids});
    }
    (projects, issues)
}

/// Sends `query`, as a key first and with `Bearer` after a 400 or 401.
async fn data(client: &Client, query: &str, variables: Value) -> Result<Value, TrackerError> {
    let url = client.endpoints().linear.as_str();
    let mut refused = Vec::new();
    for authorization in [Authorization::Key, Authorization::Bearer] {
        match client.post(url, authorization, query, variables.clone()).await? {
            Posted::Ok(data) => return Ok(data),
            Posted::Unauthorized { status, message } => refused.push(format!("HTTP {status}: {message}")),
        }
    }
    Err(HttpError::Status {
        url: url.into(),
        status: 401,
        message: format!(
            "Linear rejected the credential as a key and as a Bearer token ({})",
            refused.join("; ")
        ),
    }
    .into())
}

/// One list, from one round trip.
pub async fn list(
    client: &Client,
    config: &LinearTracker,
    list: List,
    active: &[String],
) -> Result<Vec<Item>, TrackerError> {
    let (projects, issues) = filters(config, active);
    let (project_sort, issue_sort) = match list {
        List::Priority => (
            json!([{"priority": {"order": "Descending", "noPriorityFirst": false}}, {"manual": {"order": "Ascending"}}]),
            json!([{"priority": {"order": "Descending", "noPriorityFirst": false, "usePrioritySortOrderTiebreaker": true}}]),
        ),
        List::Recent => (
            json!([{"createdAt": {"order": "Descending"}}]),
            json!([{"createdAt": {"order": "Descending"}}]),
        ),
    };
    let url = client.endpoints().linear.as_str();
    let data = data(
        client,
        &lists_query(),
        json!({
            "first": LIST_LIMIT,
            "projects": projects,
            "projectSort": project_sort,
            "issues": issues,
            "issueSort": issue_sort,
        }),
    )
    .await?;
    let projects = projects_of(config, nodes(url, &data, "projects")?);
    let issues = issues_of(config, nodes(url, &data, "issues")?);
    Ok(match list {
        List::Priority => super::rank::by_priority(projects, issues, LIST_LIMIT),
        List::Recent => super::rank::recent(projects, issues, LIST_LIMIT),
    })
}

fn nodes<'a>(url: &str, data: &'a Value, field: &str) -> Result<&'a [Value], HttpError> {
    Ok(at(url, data, &[field, "nodes"])?
        .as_array()
        .map_or(&[][..], Vec::as_slice))
}

/// Open if the tracker's own state type says so and the configuration doesn't name it Done or Canceled. Every Linear
/// issue and Project has a named state; one without is left out as unreadable.
fn status(node: &Value, field: &str, values: &StatusValues) -> Option<super::Status> {
    let state = node.get(field)?;
    let name = state.get("name").and_then(Value::as_str)?;
    match state.get("type").and_then(Value::as_str) {
        Some("completed" | "canceled") => None,
        Some(_) | None => Lifecycle::status(name, values),
    }
}

/// Linear's priority: 0 is "No priority"; 1 (Urgent) to 4 (Low) are ranks already.
fn priority(node: &Value) -> Option<(usize, String)> {
    match node.get("priority").and_then(Value::as_u64) {
        Some(rank @ 1..) => Some((
            rank as usize,
            node.get("priorityLabel").and_then(Value::as_str)?.to_string(),
        )),
        Some(0) | None => None,
    }
}

/// Items with their Priority rank (none when unset), in the server's order.
pub fn issues_of(config: &LinearTracker, nodes: &[Value]) -> Vec<(Item, Option<usize>)> {
    nodes
        .iter()
        .filter_map(|node| {
            let status = status(node, "state", &config.statuses.issues)?;
            let priority = priority(node);
            let parent = match node.get("project").filter(|p| p.is_object()) {
                Some(project) => Parent::Epic {
                    reference: None,
                    title: project.get("name").and_then(Value::as_str).unwrap_or("").to_string(),
                },
                None => Parent::None,
            };
            let reference = node.get("identifier")?.as_str()?.to_string();
            let title = node.get("title")?.as_str()?.to_string();
            let kind = ItemKind::Task { parent };
            Some((
                Item {
                    id: format!("linear:issue:{}", node.get("id")?.as_str()?),
                    prompt: super::prompt_for(&kind, Some(&reference), &title),
                    reference: Some(reference),
                    title,
                    url: node.get("url")?.as_str()?.to_string(),
                    kind,
                    status,
                    priority: priority.as_ref().map(|(_, name)| name.clone()),
                    created_at: node.get("createdAt")?.as_str()?.to_string(),
                    worker: None,
                    board_url: None,
                },
                priority.map(|(rank, _)| rank),
            ))
        })
        .collect()
}

pub fn projects_of(config: &LinearTracker, nodes: &[Value]) -> Vec<(Item, Option<usize>)> {
    nodes
        .iter()
        .filter_map(|node| {
            let status = status(node, "status", &config.statuses.projects)?;
            let priority = priority(node);
            let title = node.get("name")?.as_str()?.to_string();
            Some((
                Item {
                    id: format!("linear:project:{}", node.get("id")?.as_str()?),
                    prompt: super::prompt_for(&ItemKind::Epic, None, &title),
                    reference: None,
                    title,
                    url: node.get("url")?.as_str()?.to_string(),
                    kind: ItemKind::Epic,
                    status,
                    priority: priority.as_ref().map(|(_, name)| name.clone()),
                    created_at: node.get("createdAt")?.as_str()?.to_string(),
                    worker: None,
                    board_url: None,
                },
                priority.map(|(rank, _)| rank),
            ))
        })
        .collect()
}

/// `ENG-12` (any case): an identifier in Linear's form, whatever the team; the read checks it's the configured team's.
pub fn reference(query: &str) -> Option<String> {
    let (prefix, number) = query.split_once('-')?;
    (!prefix.is_empty()
        && prefix.bytes().all(|b| b.is_ascii_alphanumeric())
        && prefix.bytes().next().is_some_and(|b| b.is_ascii_alphabetic())
        && !number.is_empty()
        && number.bytes().all(|b| b.is_ascii_digit()))
    .then(|| format!("{}-{number}", prefix.to_ascii_uppercase()))
}

/// Whether the issue's team is the configured one, by ID, key, or name.
fn ours(issue: &Value, team: &str) -> bool {
    is_team(issue.get("team"), team)
}

fn is_team(node: Option<&Value>, team: &str) -> bool {
    node.is_some_and(|node| {
        ["id", "key", "name"]
            .iter()
            .any(|field| node.get(*field).and_then(Value::as_str) == Some(team))
    })
}

/// A team's name for a message: its key, else its name.
fn team_label(team: &Value) -> String {
    team.get("key")
        .or_else(|| team.get("name"))
        .and_then(Value::as_str)
        .unwrap_or("another team")
        .to_string()
}

/// The issue an identifier names, or `Null` when Linear has none (it answers an unknown identifier with an error).
async fn issue_node(client: &Client, identifier: &str) -> Result<Value, TrackerError> {
    match data(client, &issue_query(), json!({"id": identifier})).await {
        Ok(data) => Ok(data.get("issue").cloned().unwrap_or(Value::Null)),
        Err(TrackerError::Http(HttpError::GraphQl { .. })) => Ok(Value::Null),
        Err(e) => Err(e),
    }
}

/// The issue a pasted link names, with or without a worker. One of another team is refused, naming its team: the link
/// points somewhere this project's tracker isn't. An unknown or closed one is none.
pub async fn issue(client: &Client, config: &LinearTracker, identifier: &str) -> Result<Vec<Item>, TrackerError> {
    let issue = issue_node(client, identifier).await?;
    if issue.is_null() {
        return Ok(Vec::new());
    }
    if !ours(&issue, config.team.as_str()) {
        let team = issue.get("team").map_or_else(|| "another team".into(), team_label);
        return Err(TrackerError::NotFound(format!(
            "{identifier} is {team}'s, not this project's tracker team ({})",
            config.team.as_str()
        )));
    }
    Ok(issues_of(config, &[issue]).into_iter().map(|(item, _)| item).collect())
}

/// The Project a link names (by its slug ID), when it's open, with or without a worker. One not shared with the
/// configured team is refused, naming its teams. An unknown or closed one is none.
pub async fn project(client: &Client, config: &LinearTracker, id: &str) -> Result<Vec<Item>, TrackerError> {
    let project = match data(client, &project_query(), json!({"id": id})).await {
        Ok(data) => data.get("project").cloned().unwrap_or(Value::Null),
        // Linear answers an unknown ID with an error: nothing found.
        Err(TrackerError::Http(HttpError::GraphQl { .. })) => Value::Null,
        Err(e) => return Err(e),
    };
    if project.is_null() {
        return Ok(Vec::new());
    }
    let teams = project
        .pointer("/teams/nodes")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if !teams.iter().any(|t| is_team(Some(t), config.team.as_str())) {
        let named: Vec<String> = teams.iter().map(team_label).collect();
        let name = project.get("name").and_then(Value::as_str).unwrap_or(id);
        return Err(TrackerError::NotFound(format!(
            "the Linear Project {name} is {}'s, not this project's tracker team ({})",
            if named.is_empty() {
                "another team".into()
            } else {
                named.join(", ")
            },
            config.team.as_str()
        )));
    }
    Ok(projects_of(config, &[project])
        .into_iter()
        .map(|(item, _)| item)
        .collect())
}

/// The open items `query` finds, without the project's worker items: the issue a reference names, or Projects whose
/// name contains it then issues Linear's search finds, one page each.
pub async fn search(
    client: &Client,
    config: &LinearTracker,
    query: &str,
    active: &[String],
) -> Result<Vec<Item>, TrackerError> {
    if query.is_empty() {
        return Ok(Vec::new());
    }
    let url = client.endpoints().linear.as_str();
    if let Some(identifier) = reference(query) {
        // A typed reference that's another team's is just not found here (`UTF-8` looks like one too).
        let issue = issue_node(client, &identifier).await?;
        if !ours(&issue, config.team.as_str()) {
            return Ok(Vec::new());
        }
        return Ok(issues_of(config, &[issue])
            .into_iter()
            .map(|(item, _)| item)
            .filter(|item| !active.contains(&item.id))
            .collect());
    }
    let (mut projects, issues) = filters(config, active);
    projects["name"] = json!({"containsIgnoreCase": query});
    let data = data(
        client,
        &search_query(),
        json!({"first": SEARCH_LIMIT, "text": query, "projects": projects, "issues": issues}),
    )
    .await?;
    let projects = projects_of(config, nodes(url, &data, "projects")?);
    let issues = issues_of(config, nodes(url, &data, "searchIssues")?);
    Ok(projects
        .into_iter()
        .chain(issues)
        .map(|(item, _)| item)
        .take(SEARCH_LIMIT)
        .collect())
}
