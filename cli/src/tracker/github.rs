//! A GitHub Project as the tracker: the configured repository's open issues on the board. Each request is one round
//! trip whose pages the server filters, sorts, and limits:
//!
//! - by Priority: one Project items page per configured Priority value, then `no:"<field>"`, each in Project
//!   position, requested in parallel;
//! - recent: the issue search, `sort:created-desc`, limited to the board, each issue with its board Status and
//!   Priority (`projectItems`); its open issues whose board Status is Done or Canceled are dropped here, since the issue
//!   search can't filter by it;
//! - search: the Project items filter with the text, or `#N` for a reference.
//!
//! GitHub can't exclude given issues from a search (`-#N`, `-number:`, `-issue:`, `-id:` match nothing; `NOT` is
//! ignored), so a page asks for as many more as the project has worker items and drops them here. Kinds: a sub-issue is a Task of its parent, a top-level issue an Epic when
//! it carries the configured Epic Kind label, else a standalone Task, and unclassified when no Epic label is configured.

use serde_json::{Value, json};

use super::{
    Item, ItemKind, LIST_LIMIT, Lifecycle, List, Parent, SEARCH_LIMIT, TrackerError,
    http::{Authorization, Client, at},
};
use crate::config::tables::tracker::{GitHubTracker, OwnerType};

pub const HOST: &str = "api.github.com";

/// The issue fields every request reads, on an `Issue`.
const ISSUE: &str = "number title url state createdAt repository { nameWithOwner } labels(first: 50) { nodes { name } } \
                     parent { number title labels(first: 50) { nodes { name } } }";

/// The Project item fields every request reads: Status, Priority (the Project's own field, or an issue field shown
/// on the Project), and the issue.
fn item_fields() -> String {
    format!(
        "databaseId \
         status: fieldValueByName(name: $status) {{ ... on ProjectV2ItemFieldSingleSelectValue {{ name }} }} \
         priority: fieldValueByName(name: $priority) {{ \
           ... on ProjectV2ItemFieldSingleSelectValue {{ name }} \
           ... on ProjectV2ItemIssueFieldValue {{ issueFieldValue {{ ... on IssueFieldSingleSelectValue {{ name }} }} }} \
         }} \
         content {{ __typename ... on Issue {{ {ISSUE} }} }}"
    )
}

fn owner(owner_type: OwnerType) -> &'static str {
    match owner_type {
        OwnerType::User => "user",
        OwnerType::Org => "organization",
    }
}

/// One Project items page for `$filter`, in Project position.
fn project_query(owner_type: OwnerType) -> String {
    format!(
        "query($owner: String!, $number: Int!, $status: String!, $priority: String!, $first: Int!, $filter: String!) {{ \
         owner: {}(login: $owner) {{ projectV2(number: $number) {{ \
         items(first: $first, query: $filter, orderBy: {{field: POSITION, direction: ASC}}) {{ nodes {{ {} }} }} }} }} }}",
        owner(owner_type),
        item_fields()
    )
}

/// The issue search, newest first, each issue with its items on every Project (this board's is picked here).
const RECENT: &str = "query($q: String!, $first: Int!, $after: String, $status: String!, $priority: String!) { \
  search(type: ISSUE, query: $q, first: $first, after: $after) { pageInfo { hasNextPage endCursor } nodes { \
    ... on Issue { NUMBER_FIELDS projectItems(first: 20) { nodes { databaseId \
      project { number owner { ... on User { login } ... on Organization { login } } } \
      status: fieldValueByName(name: $status) { ... on ProjectV2ItemFieldSingleSelectValue { name } } \
      priority: fieldValueByName(name: $priority) { \
        ... on ProjectV2ItemFieldSingleSelectValue { name } \
        ... on ProjectV2ItemIssueFieldValue { issueFieldValue { ... on IssueFieldSingleSelectValue { name } } } } \
    } } } } } }";

/// How many pages the recent list reads at most when dropped items leave it short.
const RECENT_PAGES: usize = 3;

fn quoted(s: &str) -> String {
    format!("\"{}\"", s.replace('"', ""))
}

pub(super) fn repository(config: &GitHubTracker) -> String {
    format!(
        "{}/{}",
        config.repository.owner.as_str(),
        config.repository.repo.as_str()
    )
}

/// The Project items filter for the repository's open issues.
fn open_filter(config: &GitHubTracker) -> String {
    let status = &config.fields.status;
    format!(
        "is:issue is:open repo:{} -{}:{},{}",
        repository(config),
        quoted(status.field.as_str()),
        quoted(status.values.done.as_str()),
        quoted(status.values.canceled.as_str()),
    )
}

/// The Project items filter for the repository's open issues with the user's text (a reference or search words) after
/// it. GitHub's filter syntax has no escape for a double quote: one in a configured name or in the text is dropped.
pub fn filter(config: &GitHubTracker, text: Option<&str>) -> String {
    let mut filter = open_filter(config);
    if let Some(text) = text.map(|e| e.replace('"', "")).filter(|e| !e.trim().is_empty()) {
        filter.push(' ');
        filter.push_str(text.trim());
    }
    filter
}

/// The by-Priority groups' filters, in order: each configured Priority value, then no Priority. Names are quoted, so
/// a value with a space matches as a whole.
pub fn priority_filters(config: &GitHubTracker) -> Vec<String> {
    let open = open_filter(config);
    let field = quoted(config.fields.priority.field.as_str());
    config
        .fields
        .priority
        .values
        .iter()
        .map(|value| format!("{open} {field}:{}", quoted(value.as_str())))
        .chain([format!("{open} no:{field}")])
        .collect()
}

/// The issue search query for the recent list: the repository's open issues on the configured Project, newest first.
pub fn recent_query(config: &GitHubTracker) -> String {
    format!(
        "repo:{} is:issue is:open project:{}/{} sort:created-desc",
        repository(config),
        config.project.owner.as_str(),
        config.project.number
    )
}

/// How many of the project's worker items are this repository's issues: each page asks for that many more.
fn active_here(config: &GitHubTracker, active: &[String]) -> usize {
    let prefix = format!("github:{}#", repository(config));
    active
        .iter()
        .filter(|id| id.len() > prefix.len() && id[..prefix.len()].eq_ignore_ascii_case(&prefix))
        .count()
}

/// Whether `item` has a worker: compared case-insensitively, as GitHub names repositories.
fn is_active(item: &Item, active: &[String]) -> bool {
    active.iter().any(|id| id.eq_ignore_ascii_case(&item.id))
}

/// One list, from one round trip (the recent list reads another page only when dropped items leave it short).
pub async fn list(
    client: &Client,
    config: &GitHubTracker,
    list: List,
    active: &[String],
) -> Result<Vec<Item>, TrackerError> {
    match list {
        List::Priority => by_priority(client, config, active).await,
        List::Recent => recent(client, config, active).await,
    }
}

/// One request per Priority group, sent at once: GitHub answers five small queries in parallel faster than one query
/// that aliases all five (about 1.2 s against 1.5–1.9 s for this repository's Project, measured).
async fn by_priority(client: &Client, config: &GitHubTracker, active: &[String]) -> Result<Vec<Item>, TrackerError> {
    let first = LIST_LIMIT + active_here(config, active);
    let filters = priority_filters(config);
    let groups = futures_util::future::try_join_all(
        filters
            .iter()
            .map(|filter| project_items(client, config, filter, first)),
    )
    .await?;
    Ok(groups
        .into_iter()
        .flatten()
        .filter(|item| !is_active(item, active))
        .take(LIST_LIMIT)
        .collect())
}

/// One page of `filter`'s Project items, as items.
async fn project_items(
    client: &Client,
    config: &GitHubTracker,
    filter: &str,
    first: usize,
) -> Result<Vec<Item>, TrackerError> {
    let url = client.endpoints().github.as_str();
    let data = client
        .data(
            url,
            Authorization::Bearer,
            &project_query(config.project.owner_type),
            json!({
                "owner": config.project.owner.as_str(),
                "number": config.project.number.get(),
                "status": config.fields.status.field.as_str(),
                "priority": config.fields.priority.field.as_str(),
                "first": first.min(100),
                "filter": filter,
            }),
        )
        .await?;
    let Some(project) = data
        .get("owner")
        .and_then(|o| o.get("projectV2"))
        .filter(|p| !p.is_null())
    else {
        return Err(TrackerError::NotFound(format!(
            "GitHub Project {}/{} not found, or the credential can't read it",
            config.project.owner.as_str(),
            config.project.number
        )));
    };
    let nodes = at(url, project, &["items", "nodes"])?;
    Ok(items_of(config, nodes.as_array().map_or(&[][..], Vec::as_slice)))
}

async fn recent(client: &Client, config: &GitHubTracker, active: &[String]) -> Result<Vec<Item>, TrackerError> {
    let url = client.endpoints().github.as_str();
    let query = RECENT.replace("NUMBER_FIELDS", ISSUE);
    let first = (LIST_LIMIT + active_here(config, active)).min(100);
    let mut out: Vec<Item> = Vec::new();
    let mut after = Value::Null;
    for _ in 0..RECENT_PAGES {
        let data = client
            .data(
                url,
                Authorization::Bearer,
                &query,
                json!({
                    "q": recent_query(config),
                    "first": first,
                    "after": after,
                    "status": config.fields.status.field.as_str(),
                    "priority": config.fields.priority.field.as_str(),
                }),
            )
            .await?;
        let search = at(url, &data, &["search"])?;
        let nodes = at(url, search, &["nodes"])?.as_array().cloned().unwrap_or_default();
        let board: Vec<Value> = nodes.iter().map(|issue| as_project_item(config, issue)).collect();
        out.extend(
            items_of(config, &board)
                .into_iter()
                .filter(|item| !is_active(item, active)),
        );
        let more = search.pointer("/pageInfo/hasNextPage").and_then(Value::as_bool) == Some(true);
        if out.len() >= LIST_LIMIT || !more {
            break;
        }
        after = at(url, search, &["pageInfo", "endCursor"])?.clone();
    }
    out.truncate(LIST_LIMIT);
    Ok(out)
}

/// An issue from the issue search in the shape of a Project item: this board's Status and Priority, and the issue as
/// its content. An issue whose board item is missing has no Status (the search's `project:` qualifier keeps only
/// issues on the board).
pub fn as_project_item(config: &GitHubTracker, issue: &Value) -> Value {
    let owner = config.project.owner.as_str();
    let board = issue
        .pointer("/projectItems/nodes")
        .and_then(Value::as_array)
        .and_then(|items| {
            items.iter().find(|item| {
                item.pointer("/project/number").and_then(Value::as_u64) == Some(config.project.number.get())
                    && item
                        .pointer("/project/owner/login")
                        .and_then(Value::as_str)
                        .is_some_and(|login| login.eq_ignore_ascii_case(owner))
            })
        });
    let mut content = issue.clone();
    if let Some(content) = content.as_object_mut() {
        content.remove("projectItems");
        content.insert("__typename".into(), json!("Issue"));
    }
    json!({
        "databaseId": board.and_then(|b| b.get("databaseId")).cloned().unwrap_or(Value::Null),
        "status": board.and_then(|b| b.get("status")).cloned().unwrap_or(Value::Null),
        "priority": board.and_then(|b| b.get("priority")).cloned().unwrap_or(Value::Null),
        "content": content,
    })
}

/// The open issues of the configured repository among `nodes` (Project items), in their order.
pub fn items_of(config: &GitHubTracker, nodes: &[Value]) -> Vec<Item> {
    let repository = repository(config);
    let epic_label = config
        .labels
        .as_ref()
        .and_then(|labels| labels.groups.as_ref())
        .and_then(|groups| groups.iter().find(|(key, _)| key.as_str() == "kind"))
        .and_then(|(_, group)| group.values.iter().find(|(key, _)| key.as_str() == "epic"))
        .map(|(_, value)| value.name.as_str().to_string());
    nodes
        .iter()
        .filter_map(|node| {
            let content = node.get("content")?;
            if content.get("__typename")?.as_str()? != "Issue" || content.get("state")?.as_str()? != "OPEN" {
                return None;
            }
            let owner_repo = content.pointer("/repository/nameWithOwner")?.as_str()?;
            if !owner_repo.eq_ignore_ascii_case(&repository) {
                return None;
            }
            // The filter keeps items with no Status: open, with nothing to show.
            let status = match node.pointer("/status/name").and_then(Value::as_str) {
                Some(name) => Lifecycle::status(name, &config.fields.status.values)?,
                None => super::Status::Unset,
            };
            let number = content.get("number")?.as_u64()?;
            let priority = node
                .pointer("/priority/name")
                .or_else(|| node.pointer("/priority/issueFieldValue/name"))
                .and_then(Value::as_str)
                .filter(|name| config.fields.priority.values.iter().any(|v| v.as_str() == *name))
                .map(str::to_string);
            let reference = format!("#{number}");
            let title = content.get("title")?.as_str()?.to_string();
            let kind = kind(content, epic_label.as_deref());
            Some(Item {
                id: format!("github:{owner_repo}#{number}"),
                prompt: super::prompt_for(&kind, Some(&reference), &title),
                reference: Some(reference),
                title,
                url: content.get("url")?.as_str()?.to_string(),
                kind,
                status,
                priority,
                created_at: content.get("createdAt")?.as_str()?.to_string(),
                worker: None,
                // The board item's ID, read with it: its pane on the board.
                board_url: node
                    .get("databaseId")
                    .and_then(Value::as_u64)
                    .map(|id| super::board_url(&config.project, id)),
            })
        })
        .collect()
}

fn has_label(issue: &Value, label: &str) -> bool {
    issue
        .pointer("/labels/nodes")
        .and_then(Value::as_array)
        .is_some_and(|nodes| {
            nodes
                .iter()
                .any(|n| n.get("name").and_then(Value::as_str) == Some(label))
        })
}

/// A sub-issue is a Task of its parent (when there's no Epic label to check, or the parent carries it); a top-level
/// issue is an Epic with the Epic label, else a standalone Task; unclassified without an Epic label.
fn kind(issue: &Value, epic_label: Option<&str>) -> ItemKind {
    let parent = issue.get("parent").filter(|p| p.is_object());
    if let Some(parent) = parent
        && epic_label.is_none_or(|label| has_label(parent, label))
    {
        return ItemKind::Task {
            parent: Parent::Epic {
                reference: parent.get("number").and_then(Value::as_u64).map(|n| format!("#{n}")),
                title: parent.get("title").and_then(Value::as_str).unwrap_or("").to_string(),
            },
        };
    }
    match epic_label {
        None => ItemKind::Unclassified,
        Some(label) if has_label(issue, label) => ItemKind::Epic,
        Some(_) => ItemKind::Task { parent: Parent::None },
    }
}

/// The issue or pull request a board item is, as a link to it: GitHub's REST read of the item (GraphQL can't look an item
/// up by its numeric ID). None when the board has no such item, or it's a draft (no issue behind it).
pub async fn board_item(
    client: &Client,
    item: &super::query::BoardItem,
) -> Result<Option<super::query::Link>, TrackerError> {
    let owners = match item.owner_type {
        OwnerType::User => "users",
        OwnerType::Org => "orgs",
    };
    let path = format!(
        "/{owners}/{}/projectsV2/{}/items/{}",
        item.owner, item.project, item.item_id
    );
    let Some(read) = client.github_get(&path).await? else {
        return Ok(None);
    };
    let url = read.pointer("/content/html_url").and_then(Value::as_str).unwrap_or("");
    Ok(match super::query::parse(url) {
        super::query::Query::Link(link @ super::query::Link::GitHub { .. }) => Some(link),
        super::query::Query::Link(
            super::query::Link::GitHubBoardItem(_)
            | super::query::Link::LinearIssue(_)
            | super::query::Link::LinearProject(_),
        )
        | super::query::Query::Text(_) => None,
    })
}

/// `#473`: the issue number a reference names.
pub fn reference(query: &str) -> Option<u64> {
    let number = query.strip_prefix('#')?;
    (!number.is_empty() && number.bytes().all(|b| b.is_ascii_digit()))
        .then(|| number.parse().ok())
        .flatten()
}

/// The open items `query` finds, without the project's worker items: the issue a reference names, or one page of the
/// filter's text match, in Project position.
pub async fn search(
    client: &Client,
    config: &GitHubTracker,
    query: &str,
    active: &[String],
) -> Result<Vec<Item>, TrackerError> {
    if query.is_empty() {
        return Ok(Vec::new());
    }
    let (extra, first) = match reference(query) {
        // The filter's `#N` matches the issue number only.
        Some(number) => (format!("#{number}"), 1),
        None => (query.to_string(), SEARCH_LIMIT + active_here(config, active)),
    };
    let found = project_items(client, config, &filter(config, Some(&extra)), first).await?;
    let items = found.into_iter().filter(|item| !is_active(item, active));
    Ok(match reference(query) {
        Some(number) => {
            let wanted = format!("#{number}");
            items
                .filter(|item| item.reference.as_deref() == Some(&wanted))
                .collect()
        }
        None => items.take(SEARCH_LIMIT).collect(),
    })
}

#[cfg(test)]
pub fn query_for_tests(owner_type: OwnerType) -> String {
    project_query(owner_type)
}
