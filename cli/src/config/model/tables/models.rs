//! `[models]`: which model Piton's own model runs use, one key per purpose. Each value is a pi `--model` pattern
//! (`provider/id`, a bare pattern, an optional `:<thinking>` suffix), passed to pi unchanged: pi resolves it, Piton
//! never splits it. Unset: pi's default model. Merged per key, so the global tier sets defaults and a project overrides
//! one purpose.

use serde::{Deserialize, Serialize};

use super::{Merge, TableValue, nearer};
use crate::config::model::key::{Issue, Key};

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ModelsTable {
    /// A session's title, from its first prompt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub titles: Option<ModelPattern>,
}

/// A pi model pattern, as `pi --model` takes it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(transparent)]
pub struct ModelPattern(String);

impl ModelPattern {
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// Why `text` can't be a pattern: empty, padded, or more than one line (pi takes it as one argument).
    fn problem(text: &str) -> Option<&'static str> {
        match () {
            () if text.is_empty() => Some("must not be empty"),
            () if text.trim() != text => Some("must not start or end with spaces"),
            () if text.contains(['\n', '\r']) => Some("must be one line"),
            () if text.starts_with('-') => Some("must not start with `-`"),
            () => None,
        }
    }
}

impl TableValue for ModelsTable {
    fn check(&self) -> Result<(), Issue> {
        let ModelsTable { titles } = self;
        match titles.as_ref().and_then(|p| ModelPattern::problem(p.as_str())) {
            Some(problem) => Err(Issue::new(
                Key::of(&["models", "titles"]),
                format!("a pi model pattern {problem}"),
            )),
            None => Ok(()),
        }
    }
}

impl Merge for ModelsTable {
    fn merge(&mut self, n: Self) {
        nearer(&mut self.titles, n.titles);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn patterns_are_kept_as_written() {
        let table: ModelsTable = toml::from_str("titles = \"claude-code/haiku:low\"\n").unwrap();
        assert_eq!(table.titles.unwrap().as_str(), "claude-code/haiku:low");
        assert!(toml::from_str::<ModelsTable>("reviews = \"x\"\n").is_err());
        assert!(toml::from_str::<ModelsTable>("titles = 1\n").is_err());
    }

    #[test]
    fn unusable_patterns_fail_the_check() {
        for bad in ["", " haiku", "a\nb", "--help"] {
            let table = ModelsTable {
                titles: Some(ModelPattern(bad.into())),
            };
            assert!(table.check().is_err(), "{bad:?}");
        }
        let good = ModelsTable {
            titles: Some(ModelPattern("haiku".into())),
        };
        assert!(good.check().is_ok());
    }

    #[test]
    fn nearer_level_wins_per_key() {
        let mut base = ModelsTable {
            titles: Some(ModelPattern("a/far".into())),
        };
        base.merge(ModelsTable::default());
        assert_eq!(base.titles.as_ref().unwrap().as_str(), "a/far");
        base.merge(ModelsTable {
            titles: Some(ModelPattern("b/near".into())),
        });
        assert_eq!(base.titles.unwrap().as_str(), "b/near");
    }
}
