//! Drafts: the unsent text of a prompt box, kept by the daemon so every client shows it and it survives restarts. One
//! model for every prompt box: a session not created yet, a live session's composer, a failed first run's kept prompt.
//! A draft exists only while it has text. See "Drafts" in docs/design.md.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use super::SessionKey;
use crate::{launch::LaunchMode, pi::models::ModelChoice, relations::TrackerItem};

/// A draft's identity: a UUID the client makes when its prompt box opens, so saves racing the first one never make two.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(transparent)]
pub struct DraftKey(String);

impl<'de> Deserialize<'de> for DraftKey {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = String::deserialize(deserializer)?;
        DraftKey::parse(&value).ok_or_else(|| serde::de::Error::custom(format!("invalid draft key {value:?}")))
    }
}

impl DraftKey {
    /// A client's id, checked at the boundary: 1 to 64 characters of letters, digits, and `-`.
    pub fn parse(value: &str) -> Option<Self> {
        let valid =
            !value.is_empty() && value.len() <= 64 && value.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
        valid.then(|| DraftKey(value.to_string()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Where a new session runs: the project's source checkout, a new worker, or an existing one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum NewCheckout {
    Source,
    NewWorker,
    Worker { name: String },
}

/// What a draft is for.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum DraftTarget {
    /// A session that doesn't exist yet: what the new-session prompt box chose. `project` is the source checkout.
    NewSession {
        project: PathBuf,
        checkout: NewCheckout,
        mode: LaunchMode,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        item: Option<TrackerItem>,
        /// The model and thinking level it launches with; unchosen ones are pi's defaults.
        #[serde(default, skip_serializing_if = "ModelChoice::is_empty")]
        choice: ModelChoice,
    },
    /// An existing session's prompt box: a live session's composer, or a failed first run's prompt to retry.
    Session { session: SessionKey },
}

/// A prompt box's unsent text and images.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Draft {
    pub key: DraftKey,
    pub text: String,
    /// The images attached, in order (`session::attachments`): sent with the text.
    #[serde(default)]
    pub images: Vec<super::attachments::Attachment>,
    pub target: DraftTarget,
    /// Unix milliseconds of when the text was typed, on the device that typed it: the newer save wins.
    pub updated_at: u64,
}

impl Draft {
    /// A draft exists while it has text or images.
    pub fn is_empty(&self) -> bool {
        self.text.is_empty() && self.images.is_empty()
    }
}

impl DraftTarget {
    /// The session it belongs to, when it's one's.
    pub fn session(&self) -> Option<SessionKey> {
        match self {
            DraftTarget::Session { session } => Some(*session),
            DraftTarget::NewSession { .. } => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_are_checked() {
        assert!(DraftKey::parse("3f2a-9b").is_some());
        assert!(DraftKey::parse("").is_none());
        assert!(DraftKey::parse("a/b").is_none());
        assert!(DraftKey::parse(&"a".repeat(65)).is_none());
    }

    #[test]
    fn targets_round_trip() {
        let target = DraftTarget::NewSession {
            project: "/p/app".into(),
            checkout: NewCheckout::Worker { name: "fix".into() },
            mode: LaunchMode::Sandbox,
            item: None,
            choice: ModelChoice::default(),
        };
        let json = serde_json::to_value(&target).unwrap();
        assert_eq!(json["checkout"], serde_json::json!({"kind": "worker", "name": "fix"}));
        assert!(json.get("choice").is_none(), "nothing chosen is left out");
        assert_eq!(serde_json::from_value::<DraftTarget>(json).unwrap(), target);
        let chosen = DraftTarget::NewSession {
            project: "/p/app".into(),
            checkout: NewCheckout::NewWorker,
            mode: LaunchMode::Host,
            item: None,
            choice: ModelChoice::new(
                Some(crate::pi::models::ModelRef::new("anthropic", "claude-sonnet-4")),
                Some(crate::pi::models::ThinkingLevel::High),
            ),
        };
        let json = serde_json::to_value(&chosen).unwrap();
        assert_eq!(
            json["choice"],
            serde_json::json!({"model": {"provider": "anthropic", "id": "claude-sonnet-4"}, "thinking": "high"})
        );
        assert_eq!(serde_json::from_value::<DraftTarget>(json).unwrap(), chosen);
        assert_eq!(DraftTarget::Session { session: 7 }.session(), Some(7));
    }
}
