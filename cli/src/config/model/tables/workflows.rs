//! `[workflows]`: whether a project uses the pi package's Epic and Task workflows. Set at any level and in either
//! file, so the global tier can hold the user's default and a project can override it; the nearer `enabled` wins.
//! Unset everywhere, workflows are on.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::TableValue;

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct WorkflowsTable {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

impl TableValue for WorkflowsTable {}

/// Whether a workspace uses workflows, as its chain decides. Serialized as `{"state": "on"}` or
/// `{"state": "off", "path"}`: the file whose `enabled = false` turned them off.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Workflows {
    On,
    Off { path: PathBuf },
}

impl Workflows {
    /// The decision from each file's `[workflows]`, in merge order (farthest first): the nearest `enabled` wins, and
    /// none means on.
    pub fn decide<'a>(parts: impl IntoIterator<Item = (WorkflowsTable, &'a Path)>) -> Self {
        let mut decision = Workflows::On;
        for (table, path) in parts {
            match table.enabled {
                None => {}
                Some(true) => decision = Workflows::On,
                Some(false) => {
                    decision = Workflows::Off {
                        path: path.to_path_buf(),
                    }
                }
            }
        }
        decision
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table(text: &str) -> WorkflowsTable {
        toml::from_str(text).unwrap()
    }

    #[test]
    fn reads_only_enabled() {
        assert_eq!(table("enabled = false\n").enabled, Some(false));
        assert_eq!(table("").enabled, None);
        assert!(toml::from_str::<WorkflowsTable>("enabled = \"no\"\n").is_err());
        assert!(toml::from_str::<WorkflowsTable>("tracker = true\n").is_err());
    }

    #[test]
    fn the_nearest_setting_wins() {
        let global = Path::new("/g/config.toml");
        let repo = Path::new("/r/.piton/config.local.toml");
        assert_eq!(Workflows::decide([]), Workflows::On);
        assert_eq!(
            Workflows::decide([(table("enabled = false\n"), global)]),
            Workflows::Off { path: global.into() }
        );
        assert_eq!(
            Workflows::decide([(table("enabled = false\n"), global), (table("enabled = true\n"), repo)]),
            Workflows::On
        );
        // A nearer file that doesn't set it leaves the farther decision.
        assert_eq!(
            Workflows::decide([(table("enabled = false\n"), global), (table(""), repo)]),
            Workflows::Off { path: global.into() }
        );
    }
}
