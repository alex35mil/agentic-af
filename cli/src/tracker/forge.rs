//! The forge's incoming pull requests, for the creation route's tracker step: open pull requests of the `[forge]`
//! repository not authored by the user the credential belongs to, newest first, or those a search finds. Read with the
//! forge's own MCP credential, as Neovim's queue reads them (a Linear tracker with a GitHub forge lists them too).

use serde_json::{Value, json};

use super::{
    Item, ItemKind, LIST_LIMIT, SEARCH_LIMIT, Status, TrackerError,
    http::{Authorization, Client},
};
use crate::config::tables::{forge::GitHubForge, tracker::GitHubProject};

const PULL_REQUESTS: &str = r#"
query($q: String!, $first: Int!) {
  viewer { login }
  search(query: $q, type: ISSUE, first: $first) {
    nodes { ... on PullRequest { number title url createdAt author { login }
      projectItems(first: 20) { nodes { databaseId project { number owner { ... on User { login } ... on Organization { login } } } } } } }
  }
}"#;

pub(super) fn repository(config: &GitHubForge) -> String {
    format!(
        "{}/{}",
        config.repository.owner.as_str(),
        config.repository.repo.as_str()
    )
}

/// The open pull requests the search `extra` (empty for all) finds, newest first, not authored by the viewer.
async fn search_pulls(
    client: &Client,
    config: &GitHubForge,
    board: Option<&GitHubProject>,
    extra: &str,
    limit: usize,
) -> Result<Vec<Item>, TrackerError> {
    let url = client.endpoints().github.as_str();
    let repository = repository(config);
    let q = format!("repo:{repository} is:pr is:open sort:created-desc {extra}");
    // A few more than asked: the viewer's own are left out afterwards.
    let data = client
        .data(
            url,
            Authorization::Bearer,
            PULL_REQUESTS,
            json!({"q": q.trim(), "first": (limit * 2).min(100)}),
        )
        .await?;
    let viewer = data.pointer("/viewer/login").and_then(Value::as_str).unwrap_or("");
    let nodes = data
        .pointer("/search/nodes")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    Ok(items_of(&repository, viewer, board, &nodes)
        .into_iter()
        .take(limit)
        .collect())
}

/// The pull request's item on `board`, by its numeric ID, when it's there.
fn board_item(node: &Value, board: &GitHubProject) -> Option<u64> {
    node.pointer("/projectItems/nodes")?
        .as_array()?
        .iter()
        .find_map(|item| {
            let on_board = item.pointer("/project/number").and_then(Value::as_u64) == Some(board.number.get())
                && item
                    .pointer("/project/owner/login")
                    .and_then(Value::as_str)
                    .is_some_and(|login| login.eq_ignore_ascii_case(board.owner.as_str()));
            on_board.then(|| item.get("databaseId")?.as_u64()).flatten()
        })
}

/// Pull requests among `nodes`, without the viewer's own; one on `board` gets its board page.
pub fn items_of(repository: &str, viewer: &str, board: Option<&GitHubProject>, nodes: &[Value]) -> Vec<Item> {
    nodes
        .iter()
        .filter_map(|node| {
            let author = node.pointer("/author/login").and_then(Value::as_str);
            if author == Some(viewer) {
                return None;
            }
            let number = node.get("number")?.as_u64()?;
            let reference = format!("#{number}");
            let title = node.get("title")?.as_str()?.to_string();
            Some(Item {
                id: format!("github:{repository}#{number}"),
                prompt: super::prompt_for(&ItemKind::PullRequest, Some(&reference), &title),
                reference: Some(reference),
                title,
                url: node.get("url")?.as_str()?.to_string(),
                kind: ItemKind::PullRequest,
                status: Status::Unset,
                priority: None,
                created_at: node.get("createdAt")?.as_str()?.to_string(),
                worker: None,
                board_url: board.and_then(|board| Some(super::board_url(board, board_item(node, board)?))),
            })
        })
        .collect()
}

/// The newest incoming pull requests.
pub async fn recent(
    client: &Client,
    config: &GitHubForge,
    board: Option<&GitHubProject>,
) -> Result<Vec<Item>, TrackerError> {
    search_pulls(client, config, board, "", LIST_LIMIT).await
}

/// The incoming pull requests `query` finds: the one a reference (`#12`) names, or a text search.
pub async fn search(
    client: &Client,
    config: &GitHubForge,
    board: Option<&GitHubProject>,
    query: &str,
) -> Result<Vec<Item>, TrackerError> {
    if query.is_empty() {
        return Ok(Vec::new());
    }
    match super::github::reference(query) {
        // The number alone matches it (and maybe others mentioning it): keep the one it names.
        Some(number) => Ok(search_pulls(client, config, board, &number.to_string(), SEARCH_LIMIT)
            .await?
            .into_iter()
            .filter(|item| item.reference.as_deref() == Some(&format!("#{number}")))
            .collect()),
        None => search_pulls(client, config, board, &format!("{query} in:title"), SEARCH_LIMIT).await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incoming_leaves_out_the_viewers_own() {
        let nodes = vec![
            json!({"number": 9, "title": "Add x", "url": "u9", "createdAt": "2026-11-30T00:00:00Z", "author": {"login": "them"}}),
            json!({"number": 8, "title": "Mine", "url": "u8", "createdAt": "2026-11-29T00:00:00Z", "author": {"login": "me"}}),
        ];
        let items = items_of("o/r", "me", None, &nodes);
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].kind, ItemKind::PullRequest);
        assert_eq!(items[0].prompt, "/pr #9 Add x ");
        assert_eq!(items[0].id, "github:o/r#9");
        assert_eq!(items[0].board_url, None);
    }

    /// A pull request on the tracker's board gets its board page; one on another board, or none, doesn't.
    #[test]
    fn a_pull_request_on_the_board_gets_its_page() {
        let board: GitHubProject = toml::from_str("owner = \"O\"\nowner_type = \"org\"\nnumber = 2\n").unwrap();
        let on = |owner: &str, number: u64, id: u64| json!({"databaseId": id, "project": {"number": number, "owner": {"login": owner}}});
        let pr = |n: u64, items: Vec<Value>| {
            json!({"number": n, "title": "T", "url": "u", "createdAt": "2026-11-30T00:00:00Z",
                   "author": {"login": "them"}, "projectItems": {"nodes": items}})
        };
        let nodes = vec![
            pr(1, vec![on("x", 2, 5), on("o", 2, 77)]),
            pr(2, vec![on("o", 3, 6)]),
            pr(3, vec![]),
        ];
        let items = items_of("o/r", "me", Some(&board), &nodes);
        assert_eq!(
            items[0].board_url.as_deref(),
            Some("https://github.com/orgs/O/projects/2?pane=issue&itemId=77"),
            "the board's own item, its owner compared ignoring case"
        );
        assert_eq!(items[1].board_url, None);
        assert_eq!(items[2].board_url, None);
    }
}
