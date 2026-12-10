//! A tracker item's identity ([`TrackerItemId`]) and its facts as last seen ([`TrackerItem`]): what sessions, drafts, workers,
//! and the relations name an item by.

use serde::{Deserialize, Serialize};

/// A tracker item's stable ID: `github:<owner>/<repo>#<n>` (an issue, or an incoming pull request, which shares the
/// repository's numbers), `linear:issue:<uuid>`, or `linear:project:<uuid>`. GitHub's owner and repository names are
/// case-insensitive, so they're kept lowercased: two IDs for one item are equal. Serialized as its stable form.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub enum TrackerItemId {
    GitHub { owner: String, repo: String, number: u64 },
    LinearIssue { id: String },
    LinearProject { id: String },
}

/// A string that isn't an item's stable ID.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{0:?} isn't a tracker item ID (github:<owner>/<repo>#<n>, linear:issue:<id>, linear:project:<id>)")]
pub struct InvalidTrackerItemId(pub String);

impl TrackerItemId {
    /// The item `id` names, in its canonical form; `None` for anything else.
    pub fn parse(id: &str) -> Option<Self> {
        let name = |part: &str| {
            (!part.is_empty() && !part.contains(['/', '#']) && !part.contains(char::is_whitespace))
                .then(|| part.to_lowercase())
        };
        if let Some(rest) = id.strip_prefix("github:") {
            let (repository, number) = rest.rsplit_once('#')?;
            let (owner, repo) = repository.split_once('/')?;
            let number: u64 = number.parse().ok().filter(|n| *n > 0)?;
            return Some(TrackerItemId::GitHub {
                owner: name(owner)?,
                repo: name(repo)?,
                number,
            });
        }
        let linear = |id: &str| (!id.is_empty() && !id.contains(char::is_whitespace)).then(|| id.to_string());
        if let Some(id) = id.strip_prefix("linear:issue:") {
            return Some(TrackerItemId::LinearIssue { id: linear(id)? });
        }
        let id = id.strip_prefix("linear:project:")?;
        Some(TrackerItemId::LinearProject { id: linear(id)? })
    }
}

impl std::fmt::Display for TrackerItemId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TrackerItemId::GitHub { owner, repo, number } => write!(f, "github:{owner}/{repo}#{number}"),
            TrackerItemId::LinearIssue { id } => write!(f, "linear:issue:{id}"),
            TrackerItemId::LinearProject { id } => write!(f, "linear:project:{id}"),
        }
    }
}

impl std::str::FromStr for TrackerItemId {
    type Err = InvalidTrackerItemId;

    fn from_str(id: &str) -> Result<Self, Self::Err> {
        TrackerItemId::parse(id).ok_or_else(|| InvalidTrackerItemId(id.to_string()))
    }
}

impl TryFrom<String> for TrackerItemId {
    type Error = InvalidTrackerItemId;

    fn try_from(id: String) -> Result<Self, Self::Error> {
        id.parse()
    }
}

impl From<TrackerItemId> for String {
    fn from(id: TrackerItemId) -> Self {
        id.to_string()
    }
}

/// A tracker item's facts as last seen: what a session was created for, what a worker is named from, and what the
/// relations show. Reference, title, and URL are whatever its last mention carried.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrackerItem {
    pub id: TrackerItemId,
    /// `#12` or `ENG-12`; none for a Linear Project.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    pub title: String,
    /// Its page on the tracker, when the mention knew it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

/// An item with its last-known Status and Phase.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TrackerItemView {
    #[serde(flatten)]
    pub item: TrackerItem,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<super::Kept<super::TrackerItemStatus>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<super::Kept<Option<super::Phase>>>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_parse_to_one_canonical_form() {
        let id = TrackerItemId::parse("github:ACME/App#12").unwrap();
        assert_eq!(
            id,
            TrackerItemId::GitHub {
                owner: "acme".into(),
                repo: "app".into(),
                number: 12
            }
        );
        assert_eq!(id.to_string(), "github:acme/app#12");
        assert_eq!(TrackerItemId::parse("github:acme/app#12"), Some(id));
        assert_eq!(
            TrackerItemId::parse("linear:issue:9f1c-uuid").unwrap().to_string(),
            "linear:issue:9f1c-uuid"
        );
        assert_eq!(
            TrackerItemId::parse("linear:project:Ab-1"),
            Some(TrackerItemId::LinearProject { id: "Ab-1".into() }),
            "Linear IDs keep their case"
        );
        for bad in [
            "",
            "pr:whatever",
            "github:acme#12",
            "github:acme/app#0",
            "github:acme/app#x",
            "github:/app#1",
            "github:a/b/c#1",
            "linear:issue:",
            "linear:project:a b",
            "linear:team:x",
        ] {
            assert_eq!(TrackerItemId::parse(bad), None, "{bad}");
        }
    }

    /// The JSON form is the one sessions and drafts already stored: an ID string, a reference, a title.
    #[test]
    fn tracker_items_keep_their_json_form() {
        let stored = r##"{"id":"github:o/r#1","reference":"#1","title":"Fix login"}"##;
        let item: TrackerItem = serde_json::from_str(stored).unwrap();
        assert_eq!(item.id.to_string(), "github:o/r#1");
        assert_eq!(item.url, None);
        assert_eq!(serde_json::to_string(&item).unwrap(), stored);
        let refused = serde_json::from_str::<TrackerItem>(r#"{"id":"nope","title":"x"}"#).unwrap_err();
        assert!(refused.to_string().contains("isn't a tracker item ID"), "{refused}");
    }
}
