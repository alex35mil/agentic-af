//! The forge's incoming pull requests, for the creation route's tracker step: open pull requests of the `[forge]`
//! repository not authored by the user the credential belongs to, newest first, or those a search finds. Read with the
//! forge's own MCP credential, as Neovim's queue reads them (a Linear tracker with a GitHub forge lists them too).

use serde_json::{Value, json};

use super::{
    Item, ItemKind, LIST_LIMIT, SEARCH_LIMIT, Status, TrackerError,
    http::{Authorization, Client},
};
use crate::config::tables::forge::GitHubForge;

const PULL_REQUESTS: &str = r#"
query($q: String!, $first: Int!) {
  viewer { login }
  search(query: $q, type: ISSUE, first: $first) {
    nodes { ... on PullRequest { number title url createdAt author { login } } }
  }
}"#;

fn repository(config: &GitHubForge) -> String {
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
    Ok(items_of(&repository, viewer, &nodes).into_iter().take(limit).collect())
}

/// Pull requests among `nodes`, without the viewer's own.
pub fn items_of(repository: &str, viewer: &str, nodes: &[Value]) -> Vec<Item> {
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
            })
        })
        .collect()
}

/// The newest incoming pull requests.
pub async fn recent(client: &Client, config: &GitHubForge) -> Result<Vec<Item>, TrackerError> {
    search_pulls(client, config, "", LIST_LIMIT).await
}

/// The incoming pull requests `query` finds: the one a reference (`#12`) names, or a text search.
pub async fn search(client: &Client, config: &GitHubForge, query: &str) -> Result<Vec<Item>, TrackerError> {
    if query.is_empty() {
        return Ok(Vec::new());
    }
    match super::github::reference(query) {
        // The number alone matches it (and maybe others mentioning it): keep the one it names.
        Some(number) => Ok(search_pulls(client, config, &number.to_string(), SEARCH_LIMIT)
            .await?
            .into_iter()
            .filter(|item| item.reference.as_deref() == Some(&format!("#{number}")))
            .collect()),
        None => search_pulls(client, config, &format!("{query} in:title"), SEARCH_LIMIT).await,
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
        let items = items_of("o/r", "me", &nodes);
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].kind, ItemKind::PullRequest);
        assert_eq!(items[0].prompt, "/pr #9 Add x ");
        assert_eq!(items[0].id, "github:o/r#9");
    }
}
