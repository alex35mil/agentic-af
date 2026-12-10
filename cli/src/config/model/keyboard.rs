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
//! name or `false` (off). The apps own the defaults, precedence, and every rule that needs them (an action outside its
//! context, conflicts, overrides, reserved keys); this module checks the grammar and the names. PitonKit mirrors it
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
pub const CONTEXTS: &[&str] = &["session_list", "conversation", "selector", "prompt", "inspector"];

/// The app actions a binding may run.
pub const ACTIONS: &[&str] = &[
    "new_session",
    "new_empty_session",
    "new_session_from_tracker",
    "new_session_from_recent",
    "new_session_existing_worker",
    "change_project",
    "rename_session",
    "stop_session",
    "refresh_credentials",
    "command_palette",
    "switch_session",
    "next_session",
    "previous_session",
    "selector_secondary",
    "selector_tertiary",
    "selector_actions",
    "selector_menu",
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

/// What a sequence does in a block: run an action, or nothing (`false`, turning off what another layer binds).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Binding {
    Action(ActionName),
    Off,
}

impl Serialize for Binding {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Binding::Action(action) => action.serialize(serializer),
            Binding::Off => serializer.serialize_bool(false),
        }
    }
}

impl<'de> Deserialize<'de> for Binding {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Raw {
            Name(String),
            Flag(bool),
        }
        match Raw::deserialize(deserializer).map_err(|_| D::Error::custom("expected an action's name or false"))? {
            Raw::Name(name) => ActionName::parse(&name).map(Binding::Action).map_err(D::Error::custom),
            Raw::Flag(false) => Ok(Binding::Off),
            Raw::Flag(true) => Err(D::Error::custom(
                "true isn't a binding: name an action, or false to turn it off",
            )),
        }
    }
}

/// One `[[keyboard.shortcuts]]` block.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct KeymapBlock {
    /// The context path its bindings apply in; empty: the window.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub context: Vec<ContextName>,
    /// The devices it applies to; `None`: every device.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<BlockDevice>,
    /// Its bindings take keys from other actions on purpose: no warning.
    #[serde(default, rename = "override", skip_serializing_if = "std::ops::Not::not")]
    pub overrides: bool,
    /// In file order, keys canonical.
    #[serde(default, deserialize_with = "bindings")]
    pub bindings: IndexMap<String, Binding>,
}

/// The bindings, each key parsed and written back canonically; a key written twice in two forms is refused.
fn bindings<'de, D: Deserializer<'de>>(deserializer: D) -> Result<IndexMap<String, Binding>, D::Error> {
    use serde::de::Error;
    let raw = IndexMap::<String, Binding>::deserialize(deserializer)?;
    let mut out = IndexMap::new();
    for (key, binding) in raw {
        let sequence: KeySequence = key
            .parse()
            .map_err(|e: ChordError| D::Error::custom(format!("{key:?}: {e}")))?;
        let canonical = sequence.to_string();
        if out.insert(canonical.clone(), binding).is_some() {
            return Err(D::Error::custom(format!("{canonical:?} is bound twice in one block")));
        }
    }
    Ok(out)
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
        assert_eq!(blocks[0].bindings.get("command+p"), Some(&Binding::Off));
        assert_eq!(blocks[1].context[0].as_str(), "conversation");
        assert_eq!(blocks[1].device, Some(BlockDevice::Ipad));
        assert!(blocks[1].overrides);
        // The key reads back canonically.
        assert!(matches!(
            blocks[1].bindings.get("command+j u"),
            Some(Binding::Action(_))
        ));
        // Multi-line inline tables (TOML 1.1).
        let multiline =
            parse("[[keyboard.shortcuts]]\nbindings = {\n  j = \"next_session\",\n  k = \"previous_session\",\n}\n");
        assert!(multiline.is_ok(), "{multiline:?}");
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
