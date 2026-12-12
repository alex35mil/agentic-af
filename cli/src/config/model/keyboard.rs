//! `[keyboard]` in `config.client.toml`: the apps' keymap. `[[keyboard.shortcuts]]` is a list of blocks, each saying
//! where its bindings apply (a context path, a device) and binding key sequences to app actions:
//!
//! ```toml
//! [[keyboard.shortcuts]]
//! context = ["session_list"]     # absent: anywhere in the window
//! device = "ipad"                # absent: every device
//! override = true                # takes keys from other actions on purpose
//! bindings = {
//!     j = "next_session",
//!     "command+j u" = "stop_session",
//!     "command+p" = false,
//! }
//! ```
//!
//! A sequence is chords separated by spaces; a chord is modifiers and one key joined by `+` (modifiers in any order,
//! written control, option, shift, command), the key named by its position on a US layout. A binding is an action's
//! name or `false` (off). In a picker context whose rows come in kinds (`ROW_KINDS`), it may instead be a table from
//! kind to a name or `false`, so one key runs each kind's own action:
//!
//! ```toml
//! [[keyboard.shortcuts]]
//! context = ["picker", "projects"]
//! bindings = { return = { project = "project_choose", folder = "folder_toggle" } }
//! ```
//!
//! The apps own the defaults, precedence, and every rule that needs them (an action outside its context or kind,
//! conflicts, overrides, reserved keys); this module checks the grammar and the names. PitonKit mirrors it
//! (`Keyboard/`), and the `fixtures` test writes the names below for PitonKit to check against its own.

use std::{fmt, str::FromStr};

use indexmap::IndexMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// The devices a block applies to, when it names them: a device section other than `default`, which is a block
/// without `device`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BlockDevice {
    Mac,
    /// iPhone and iPad.
    Mobile,
    Iphone,
    Ipad,
}

/// A modifier key, in the canonical order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Modifier {
    Control,
    Option,
    Shift,
    Command,
}

impl Modifier {
    pub const ALL: [Modifier; 4] = [Modifier::Control, Modifier::Option, Modifier::Shift, Modifier::Command];

    pub fn name(self) -> &'static str {
        match self {
            Modifier::Control => "control",
            Modifier::Option => "option",
            Modifier::Shift => "shift",
            Modifier::Command => "command",
        }
    }
}

/// Every key name: positions on a US layout.
pub const KEYS: &[&str] = &[
    "a",
    "b",
    "c",
    "d",
    "e",
    "f",
    "g",
    "h",
    "i",
    "j",
    "k",
    "l",
    "m",
    "n",
    "o",
    "p",
    "q",
    "r",
    "s",
    "t",
    "u",
    "v",
    "w",
    "x",
    "y",
    "z",
    "0",
    "1",
    "2",
    "3",
    "4",
    "5",
    "6",
    "7",
    "8",
    "9",
    "f1",
    "f2",
    "f3",
    "f4",
    "f5",
    "f6",
    "f7",
    "f8",
    "f9",
    "f10",
    "f11",
    "f12",
    "f13",
    "f14",
    "f15",
    "f16",
    "f17",
    "f18",
    "f19",
    "f20",
    "minus",
    "equal",
    "left_bracket",
    "right_bracket",
    "backslash",
    "semicolon",
    "quote",
    "comma",
    "period",
    "slash",
    "grave",
    "return",
    "tab",
    "space",
    "delete",
    "forward_delete",
    "escape",
    "up",
    "down",
    "left",
    "right",
    "home",
    "end",
    "page_up",
    "page_down",
];

/// The contexts a block may name: every one below the window (the window itself is a block without `context`).
pub const CONTEXTS: &[&str] = &[
    "session_list",
    "conversation",
    "picker",
    "prompt",
    "inspector",
    "projects",
    "tracker",
    "workers",
    "command_palette",
];

/// The picker contexts whose rows come in kinds, with their kinds: a block whose innermost context is one of these
/// may bind a key per kind.
pub const ROW_KINDS: &[(&str, &[&str])] = &[("projects", &["project", "folder"]), ("tracker", &["new", "started"])];

/// Every row kind's name, of any context.
const ROW_KIND_NAMES: &[&str] = &["project", "folder", "new", "started"];

/// The app actions a binding may run.
pub const ACTIONS: &[&str] = &[
    "new_session",
    "new_session_from_tracker",
    "new_session_in_current_project",
    "new_session_from_tracker_in_current_project",
    "change_project",
    "rename_session",
    "stop_session",
    "refresh_credentials",
    "command_palette",
    "switch_session",
    "next_session",
    "previous_session",
    "picker_show_actions",
    "picker_show_menu",
    "session_show",
    "project_choose",
    "project_prompt_in_new_worker",
    "project_prompt_in_source",
    "project_pick_tracker_issue",
    "project_prompt_in_existing_worker",
    "project_toggle_favorite",
    "project_select_parent_folder",
    "folder_toggle",
    "folder_open",
    "folder_close",
    "copy_absolute_path",
    "copy_home_relative_path",
    "copy_folder_name",
    "item_start_session",
    "item_edit_prompt",
    "item_switch_to_session",
    "item_prompt_in_its_worker",
    "item_open_page",
    "item_copy_link",
    "item_open_board_page",
    "item_copy_board_link",
    "tracker_prompt_in_new_worker",
    "tracker_next_tab",
    "tracker_previous_tab",
    "worker_prompt_here",
    "palette_run_command",
    "change_model",
    "change_thinking",
    "attach_images",
    "focus_images",
    "steer",
    "follow_up",
    "edit_queued",
    "cancel_edit",
    "scroll_line_up",
    "scroll_line_down",
    "scroll_lines_up",
    "scroll_lines_down",
    "scroll_to_bottom",
    "scroll_to_first_response",
    "scroll_to_last_response",
    "close_inspector",
    "toggle_inspector_view",
    "copy_inspected",
];

/// One chord: a set of modifiers and one key.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct KeyChord {
    /// Sorted, distinct.
    modifiers: Vec<Modifier>,
    key: &'static str,
}

/// Why a chord's or a sequence's text isn't one.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ChordError {
    #[error("an empty chord")]
    Empty,
    #[error("{0:?} isn't a modifier or key name")]
    UnknownName(String),
    #[error("{} is repeated", .0.name())]
    RepeatedModifier(Modifier),
    #[error("no key after the modifiers")]
    MissingKey,
    #[error("{0:?} must be the last part, after the modifiers")]
    KeyNotLast(String),
    #[error("an empty key sequence")]
    EmptySequence,
}

impl FromStr for KeyChord {
    type Err = ChordError;

    fn from_str(text: &str) -> Result<Self, ChordError> {
        if text.is_empty() {
            return Err(ChordError::Empty);
        }
        let lowered = text.to_lowercase();
        let mut modifiers: Vec<Modifier> = Vec::new();
        let mut key: Option<&'static str> = None;
        for part in lowered.split('+') {
            if let Some(found) = key {
                return Err(ChordError::KeyNotLast(found.to_string()));
            }
            match Modifier::ALL.iter().find(|m| m.name() == part) {
                Some(&modifier) => {
                    if modifiers.contains(&modifier) {
                        return Err(ChordError::RepeatedModifier(modifier));
                    }
                    modifiers.push(modifier);
                }
                None => match KEYS.iter().find(|k| **k == part) {
                    Some(name) => key = Some(name),
                    None => return Err(ChordError::UnknownName(part.to_string())),
                },
            }
        }
        let key = key.ok_or(ChordError::MissingKey)?;
        modifiers.sort_unstable();
        Ok(KeyChord { modifiers, key })
    }
}

impl fmt::Display for KeyChord {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for modifier in &self.modifiers {
            write!(f, "{}+", modifier.name())?;
        }
        f.write_str(self.key)
    }
}

/// Chords pressed one after another: `command+j u`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct KeySequence(Vec<KeyChord>);

impl FromStr for KeySequence {
    type Err = ChordError;

    fn from_str(text: &str) -> Result<Self, ChordError> {
        let chords = text
            .split_whitespace()
            .map(str::parse)
            .collect::<Result<Vec<KeyChord>, _>>()?;
        match chords.is_empty() {
            true => Err(ChordError::EmptySequence),
            false => Ok(KeySequence(chords)),
        }
    }
}

impl fmt::Display for KeySequence {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut first = true;
        for chord in &self.0 {
            if !first {
                f.write_str(" ")?;
            }
            first = false;
            chord.fmt(f)?;
        }
        Ok(())
    }
}

impl Serialize for KeySequence {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for KeySequence {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = String::deserialize(deserializer)?;
        text.parse()
            .map_err(|e: ChordError| serde::de::Error::custom(format!("{text:?}: {e}")))
    }
}

/// A name from one of the fixed lists above, checked when read.
macro_rules! named {
    ($name:ident, $list:expr, $what:literal) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
        pub struct $name(&'static str);

        impl $name {
            pub fn parse(text: &str) -> Result<Self, String> {
                $list
                    .iter()
                    .find(|name| **name == text)
                    .map(|name| $name(name))
                    .ok_or_else(|| {
                        format!(
                            concat!("unknown ", $what, " {:?}; one of {}"),
                            text,
                            $list.join(", ")
                        )
                    })
            }

            pub fn as_str(self) -> &'static str {
                self.0
            }
        }

        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.0)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let text = String::deserialize(deserializer)?;
                $name::parse(&text).map_err(serde::de::Error::custom)
            }
        }
    };
}

named!(ContextName, CONTEXTS, "context");
named!(ActionName, ACTIONS, "action");
named!(RowKind, ROW_KIND_NAMES, "row kind");

impl ContextName {
    /// The kinds its rows come in; empty for a context without kinds.
    pub fn row_kinds(self) -> &'static [&'static str] {
        ROW_KINDS
            .iter()
            .find(|(context, _)| *context == self.0)
            .map_or(&[], |(_, kinds)| kinds)
    }
}

/// What a key does for the rows it applies to: run an action, or nothing (`false`, turning off what another layer
/// binds).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAction {
    Action(ActionName),
    Off,
}

impl Serialize for KeyAction {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            KeyAction::Action(action) => action.serialize(serializer),
            KeyAction::Off => serializer.serialize_bool(false),
        }
    }
}

impl<'de> Deserialize<'de> for KeyAction {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Raw {
            Name(String),
            Flag(bool),
        }
        match Raw::deserialize(deserializer).map_err(|_| D::Error::custom("expected an action's name or false"))? {
            Raw::Name(name) => ActionName::parse(&name)
                .map(KeyAction::Action)
                .map_err(D::Error::custom),
            Raw::Flag(false) => Ok(KeyAction::Off),
            Raw::Flag(true) => Err(D::Error::custom(
                "true isn't a binding: name an action, or false to turn it off",
            )),
        }
    }
}

/// What a sequence does in a block: one action (or `false`) for every row, or, in a context whose rows come in kinds,
/// one per kind (a kind left out keeps what other layers give it).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Binding {
    Every(KeyAction),
    PerKind(IndexMap<RowKind, KeyAction>),
}

impl Serialize for Binding {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        match self {
            Binding::Every(action) => action.serialize(serializer),
            Binding::PerKind(kinds) => {
                let mut map = serializer.serialize_map(Some(kinds.len()))?;
                for (kind, action) in kinds {
                    map.serialize_entry(kind.as_str(), action)?;
                }
                map.end()
            }
        }
    }
}

impl<'de> Deserialize<'de> for Binding {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Raw {
            Kinds(IndexMap<String, toml::Value>),
            Every(toml::Value),
        }
        let action = |value: toml::Value| -> Result<KeyAction, D::Error> {
            match value {
                toml::Value::String(name) => ActionName::parse(&name)
                    .map(KeyAction::Action)
                    .map_err(D::Error::custom),
                toml::Value::Boolean(false) => Ok(KeyAction::Off),
                toml::Value::Boolean(true) => Err(D::Error::custom(
                    "true isn't a binding: name an action, or false to turn it off",
                )),
                toml::Value::Integer(_)
                | toml::Value::Float(_)
                | toml::Value::Datetime(_)
                | toml::Value::Array(_)
                | toml::Value::Table(_) => Err(D::Error::custom("expected an action's name or false")),
            }
        };
        match Raw::deserialize(deserializer)
            .map_err(|_| D::Error::custom("expected an action's name, false, or a table of row kinds"))?
        {
            Raw::Every(value) => action(value).map(Binding::Every),
            Raw::Kinds(raw) => {
                if raw.is_empty() {
                    return Err(D::Error::custom("an empty table of row kinds binds nothing"));
                }
                let mut kinds = IndexMap::new();
                for (kind, value) in raw {
                    kinds.insert(RowKind::parse(&kind).map_err(D::Error::custom)?, action(value)?);
                }
                Ok(Binding::PerKind(kinds))
            }
        }
    }
}

/// One `[[keyboard.shortcuts]]` block.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(try_from = "RawBlock")]
pub struct KeymapBlock {
    /// The context path its bindings apply in; empty: the window.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub context: Vec<ContextName>,
    /// The devices it applies to; `None`: every device.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device: Option<BlockDevice>,
    /// Its bindings take keys from other actions on purpose: no warning.
    #[serde(rename = "override", skip_serializing_if = "std::ops::Not::not")]
    pub overrides: bool,
    /// In file order, keys canonical.
    pub bindings: IndexMap<String, Binding>,
}

/// A block as written, before its bindings are checked against its context.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawBlock {
    #[serde(default)]
    context: Vec<ContextName>,
    #[serde(default)]
    device: Option<BlockDevice>,
    #[serde(default, rename = "override")]
    overrides: bool,
    #[serde(default)]
    bindings: IndexMap<String, Binding>,
}

impl TryFrom<RawBlock> for KeymapBlock {
    type Error = String;

    /// Each key parsed and written back canonically (a key written twice in two forms is refused), and a table of row
    /// kinds only where the block's innermost context has those kinds.
    fn try_from(raw: RawBlock) -> Result<Self, String> {
        let kinds = raw.context.last().map_or(&[][..], |context| context.row_kinds());
        let mut bindings = IndexMap::new();
        for (key, binding) in raw.bindings {
            let sequence: KeySequence = key.parse().map_err(|e: ChordError| format!("{key:?}: {e}"))?;
            let canonical = sequence.to_string();
            match &binding {
                Binding::Every(_) => {}
                Binding::PerKind(per_kind) => {
                    if kinds.is_empty() {
                        return Err(format!(
                            "{canonical:?}: a table of row kinds needs a context whose rows come in kinds ({})",
                            ROW_KINDS
                                .iter()
                                .map(|(context, _)| *context)
                                .collect::<Vec<_>>()
                                .join(", ")
                        ));
                    }
                    if let Some(kind) = per_kind.keys().find(|kind| !kinds.contains(&kind.as_str())) {
                        return Err(format!(
                            "{canonical:?}: {:?} isn't a row kind here; one of {}",
                            kind.as_str(),
                            kinds.join(", ")
                        ));
                    }
                }
            }
            if bindings.insert(canonical.clone(), binding).is_some() {
                return Err(format!("{canonical:?} is bound twice in one block"));
            }
        }
        Ok(KeymapBlock {
            context: raw.context,
            device: raw.device,
            overrides: raw.overrides,
            bindings,
        })
    }
}

/// `[keyboard]`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct KeyboardGroup {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shortcuts: Vec<KeymapBlock>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::model::client::ClientFile;

    fn chord(text: &str) -> Result<KeyChord, ChordError> {
        text.parse()
    }

    fn sequence(text: &str) -> Result<String, ChordError> {
        text.parse::<KeySequence>().map(|s| s.to_string())
    }

    #[test]
    fn chords_read_any_order_and_write_one() {
        for text in [
            "shift+command+k",
            "control+option+shift+command+page_down",
            "down",
            "f12",
            "command+left_bracket",
        ] {
            assert_eq!(chord(text).unwrap().to_string(), text);
        }
        assert_eq!(chord("command+shift+k").unwrap().to_string(), "shift+command+k");
        assert_eq!(chord("Command+Shift+K").unwrap().to_string(), "shift+command+k");
        assert_eq!(sequence("command+j   u").unwrap(), "command+j u");
    }

    #[test]
    fn bad_chords_and_sequences_say_why() {
        assert_eq!(chord(""), Err(ChordError::Empty));
        assert_eq!(chord("command+kk"), Err(ChordError::UnknownName("kk".into())));
        assert_eq!(chord("cmd+k"), Err(ChordError::UnknownName("cmd".into())));
        assert_eq!(chord("f21"), Err(ChordError::UnknownName("f21".into())));
        assert_eq!(
            chord("command+command+k"),
            Err(ChordError::RepeatedModifier(Modifier::Command))
        );
        assert_eq!(chord("shift+command"), Err(ChordError::MissingKey));
        assert_eq!(chord("k+command"), Err(ChordError::KeyNotLast("k".into())));
        assert_eq!(chord("command+a+b"), Err(ChordError::KeyNotLast("a".into())));
        assert_eq!(sequence("   "), Err(ChordError::EmptySequence));
        assert_eq!(sequence("command+j uu"), Err(ChordError::UnknownName("uu".into())));
    }

    fn parse(text: &str) -> Result<ClientFile, toml::de::Error> {
        toml::from_str(text)
    }

    #[test]
    fn blocks_parse_with_every_field() {
        let file = parse(
            "[[keyboard.shortcuts]]\nbindings = { \"command+k\" = \"command_palette\", \"command+p\" = false }\n\n\
             [[keyboard.shortcuts]]\ncontext = [\"conversation\"]\ndevice = \"ipad\"\noverride = true\n\
             bindings = { \"Command+J u\" = \"stop_session\" }\n",
        )
        .unwrap();
        let blocks = file.keyboard.shortcuts;
        assert_eq!(blocks.len(), 2);
        assert!(blocks[0].context.is_empty() && blocks[0].device.is_none() && !blocks[0].overrides);
        assert_eq!(
            blocks[0].bindings.get("command+p"),
            Some(&Binding::Every(KeyAction::Off))
        );
        assert_eq!(blocks[1].context[0].as_str(), "conversation");
        assert_eq!(blocks[1].device, Some(BlockDevice::Ipad));
        assert!(blocks[1].overrides);
        // The key reads back canonically.
        assert!(matches!(
            blocks[1].bindings.get("command+j u"),
            Some(Binding::Every(KeyAction::Action(_)))
        ));
        // Multi-line inline tables (TOML 1.1).
        let multiline =
            parse("[[keyboard.shortcuts]]\nbindings = {\n  j = \"next_session\",\n  k = \"previous_session\",\n}\n");
        assert!(multiline.is_ok(), "{multiline:?}");
    }

    #[test]
    fn a_picker_with_row_kinds_binds_a_key_per_kind() {
        let file = parse(
            "[[keyboard.shortcuts]]\ncontext = [\"picker\", \"projects\"]\n\
             bindings = { return = { project = \"project_choose\", folder = false }, \"command+c\" = \"copy_absolute_path\" }\n",
        )
        .unwrap();
        let block = &file.keyboard.shortcuts[0];
        let Some(Binding::PerKind(kinds)) = block.bindings.get("return") else {
            panic!("{block:?}");
        };
        let names: Vec<(&str, KeyAction)> = kinds.iter().map(|(k, a)| (k.as_str(), *a)).collect();
        assert_eq!(
            names,
            [
                (
                    "project",
                    KeyAction::Action(ActionName::parse("project_choose").unwrap())
                ),
                ("folder", KeyAction::Off)
            ]
        );
        assert!(matches!(block.bindings.get("command+c"), Some(Binding::Every(_))));
        // It's written back as a table.
        let json = serde_json::to_value(block).unwrap();
        assert_eq!(
            json["bindings"]["return"],
            serde_json::json!({"project": "project_choose", "folder": false})
        );
    }

    #[test]
    fn a_table_of_kinds_needs_a_context_with_those_kinds() {
        for (text, says) in [
            (
                "[[keyboard.shortcuts]]\ncontext = [\"picker\", \"workers\"]\nbindings = { return = { project = \"worker_prompt_here\" } }\n",
                "needs a context whose rows come in kinds",
            ),
            (
                "[[keyboard.shortcuts]]\nbindings = { return = { project = \"project_choose\" } }\n",
                "needs a context whose rows come in kinds",
            ),
            (
                "[[keyboard.shortcuts]]\ncontext = [\"projects\"]\nbindings = { return = { new = \"item_start_session\" } }\n",
                "\"new\" isn't a row kind here",
            ),
            (
                "[[keyboard.shortcuts]]\ncontext = [\"tracker\"]\nbindings = { return = { done = \"item_start_session\" } }\n",
                "done",
            ),
            (
                "[[keyboard.shortcuts]]\ncontext = [\"tracker\"]\nbindings = { return = { new = \"fly\" } }\n",
                "fly",
            ),
            (
                "[[keyboard.shortcuts]]\ncontext = [\"tracker\"]\nbindings = { return = {} }\n",
                "empty",
            ),
        ] {
            let error = parse(text).unwrap_err().to_string();
            assert!(error.contains(says), "{text}: {error}");
        }
    }

    #[test]
    fn bad_blocks_say_why() {
        for (text, says) in [
            ("[[keyboard.shortcuts]]\ncontext = [\"chat\"]\n", "chat"),
            ("[[keyboard.shortcuts]]\ncontext = [\"app\"]\n", "app"),
            ("[[keyboard.shortcuts]]\ndevice = \"tv\"\n", "tv"),
            ("[[keyboard.shortcuts]]\ndevice = \"default\"\n", "default"),
            (
                "[[keyboard.shortcuts]]\nbindings = { \"cmd+k\" = \"new_session\" }\n",
                "cmd",
            ),
            (
                "[[keyboard.shortcuts]]\nbindings = { \"command+k\" = \"fly\" }\n",
                "fly",
            ),
            ("[[keyboard.shortcuts]]\nbindings = { \"command+k\" = true }\n", "true"),
            ("[[keyboard.shortcuts]]\nwhen = \"x\"\n", "when"),
            (
                "[[keyboard.shortcuts]]\nbindings = { \"command+shift+k\" = \"new_session\", \"shift+command+k\" = false }\n",
                "twice",
            ),
            ("[keyboard]\nnew_session = \"command+n\"\n", "new_session"),
        ] {
            let error = parse(text).unwrap_err().to_string();
            assert!(error.contains(says), "{text}: {error}");
        }
    }
}
