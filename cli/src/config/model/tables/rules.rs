//! `[rules]`: which of the pi package's base rules apply. Each key is a base rule's name (its file name without `.md`)
//! and its value turns it on or off; an absent key leaves it on. Only the pi package knows its rules, so names aren't
//! checked here: the rules extension reports a name that matches none.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::{Merge, TableValue};

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(transparent)]
pub struct RulesTable {
    pub switches: BTreeMap<String, bool>,
}

impl TableValue for RulesTable {}

impl Merge for RulesTable {
    /// Per rule: a nearer level's switch replaces a farther one's.
    fn merge(&mut self, nearer: Self) {
        self.switches.extend(nearer.switches);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_rule_names_to_switches() {
        let table: RulesTable = toml::from_str("code-structure = false\nclaims = true\n").unwrap();
        assert_eq!(table.switches.get("code-structure"), Some(&false));
        assert_eq!(table.switches.get("claims"), Some(&true));
        assert!(toml::from_str::<RulesTable>("claims = \"off\"\n").is_err());
        assert!(toml::from_str::<RulesTable>("claims = { on = true }\n").is_err());
    }

    #[test]
    fn nearer_switches_win_per_rule() {
        let mut merged: RulesTable = toml::from_str("code-structure = false\nclaims = false\n").unwrap();
        merged.merge(toml::from_str("code-structure = true\n").unwrap());
        assert_eq!(merged.switches.get("code-structure"), Some(&true));
        assert_eq!(merged.switches.get("claims"), Some(&false));
    }
}
