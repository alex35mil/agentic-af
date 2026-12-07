//! Editing `[[keyboard.shortcuts]]` in `config.client.toml` the way a person would: the apps' Settings changes bindings
//! in the block it writes for one context and device (the last block with exactly that context and device and no
//! `override`, or a new one at the end), and leaves every other block, comment, and key as written. A block's
//! `bindings` may be an inline table or a sub-table (`[keyboard.shortcuts.bindings]`). An inline table Settings writes
//! to is laid out one binding per line (TOML 1.1), keeping the comments already between its lines:
//!
//! ```toml
//! bindings = {
//!     j = "next_session",
//! }
//! ```
//!
//! Keys are matched by their parsed sequence, so `"command+shift+k"` and `"shift+command+k"` are the same key.

use std::path::Path;

use toml_edit::{ArrayOfTables, DocumentMut, InlineTable, Item, RawString, Table, Value};

use super::edit::{EditError, write_document};
use crate::config::model::{
    keyboard::{ActionName, BlockDevice, ContextName, KeySequence},
    paths::{Paths, Scope},
};

/// One binding change: set a sequence to an action or `false`, or remove it from the block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BindingChange {
    pub sequence: KeySequence,
    pub value: BindingEdit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BindingEdit {
    Action(ActionName),
    Off,
    Remove,
}

/// Which block an edit goes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlockTarget {
    /// The last block with exactly that context and device and no `override`, or a new one at the end.
    Last,
    /// A new block at the end, so its bindings come after every block in the file.
    New,
}

/// Applies `changes` to the block for `context` and `device` in the client file, checked as every reader will read it.
pub fn edit_keymap(
    paths: &Paths,
    context: &[ContextName],
    device: Option<BlockDevice>,
    target: BlockTarget,
    changes: &[BindingChange],
) -> Result<(), EditError> {
    let path = paths.global_files(Scope::Client).shared;
    write_document(
        &path,
        &mut |doc: &mut DocumentMut| apply(doc, context, device, target, changes, &path),
        &|text, path| super::file::WriteLevel::Client.validate_text(text, path),
    )
}

/// The edit on a parsed document; whether anything changed.
fn apply(
    doc: &mut DocumentMut,
    context: &[ContextName],
    device: Option<BlockDevice>,
    target: BlockTarget,
    changes: &[BindingChange],
    path: &Path,
) -> Result<bool, EditError> {
    let not_a_table = || EditError::NotATable {
        path: path.to_path_buf(),
        key: "keyboard.shortcuts".into(),
    };
    let keyboard = doc
        .as_table_mut()
        .entry("keyboard")
        .or_insert_with(|| {
            let mut table = Table::new();
            table.set_implicit(true);
            Item::Table(table)
        })
        .as_table_mut()
        .ok_or_else(not_a_table)?;
    let blocks = keyboard
        .entry("shortcuts")
        .or_insert_with(|| Item::ArrayOfTables(ArrayOfTables::new()))
        .as_array_of_tables_mut()
        .ok_or_else(not_a_table)?;
    let matching: Vec<usize> = blocks
        .iter()
        .enumerate()
        .filter(|(_, block)| targets(block, context, device))
        .map(|(index, _)| index)
        .collect();
    let existing = match target {
        BlockTarget::Last => matching.last().copied(),
        BlockTarget::New => None,
    };
    let index = match existing {
        Some(index) => index,
        None => {
            // Nothing to remove from a block that doesn't exist.
            if changes.iter().all(|change| change.value == BindingEdit::Remove) {
                return Ok(false);
            }
            blocks.push(new_block(context, device));
            blocks.len() - 1
        }
    };
    let block = blocks.get_mut(index).ok_or_else(not_a_table)?;
    let mut changed = false;
    for change in changes {
        changed |= set(block, change, path)?;
    }
    Ok(changed)
}

/// Whether `block` is the one Settings writes for this context and device.
fn targets(block: &Table, context: &[ContextName], device: Option<BlockDevice>) -> bool {
    let block_context: Vec<&str> = match block.get("context") {
        None => Vec::new(),
        Some(item) => match item.as_array() {
            Some(array) => array.iter().filter_map(Value::as_str).collect(),
            None => return false,
        },
    };
    let block_device = block.get("device").and_then(Item::as_str);
    let overrides = block.get("override").and_then(Item::as_bool).unwrap_or(false);
    block_context == context.iter().map(|c| c.as_str()).collect::<Vec<_>>()
        && block_device == device.map(device_name)
        && !overrides
}

fn device_name(device: BlockDevice) -> &'static str {
    match device {
        BlockDevice::Mac => "mac",
        BlockDevice::Mobile => "mobile",
        BlockDevice::Iphone => "iphone",
        BlockDevice::Ipad => "ipad",
    }
}

fn new_block(context: &[ContextName], device: Option<BlockDevice>) -> Table {
    let mut block = Table::new();
    if !context.is_empty() {
        let array: toml_edit::Array = context.iter().map(|c| c.as_str()).collect();
        block.insert("context", toml_edit::value(array));
    }
    if let Some(device) = device {
        block.insert("device", toml_edit::value(device_name(device)));
    }
    block.insert("bindings", toml_edit::value(InlineTable::new()));
    block.decor_mut().set_prefix("\n");
    block
}

/// Sets or removes one key in the block's bindings; whether it changed anything.
fn set(block: &mut Table, change: &BindingChange, path: &Path) -> Result<bool, EditError> {
    let not_a_table = || EditError::NotATable {
        path: path.to_path_buf(),
        key: "keyboard.shortcuts.bindings".into(),
    };
    let wanted = change.sequence.to_string();
    let value = match change.value {
        BindingEdit::Action(action) => Some(Value::from(action.as_str())),
        BindingEdit::Off => Some(Value::from(false)),
        BindingEdit::Remove => None,
    };
    if !block.contains_key("bindings") {
        if value.is_none() {
            return Ok(false);
        }
        block.insert("bindings", toml_edit::value(InlineTable::new()));
    }
    let bindings = block.get_mut("bindings").ok_or_else(not_a_table)?;
    // The key as the file spells it, when it's there in another form.
    let same = |key: &str| key.parse::<KeySequence>().is_ok_and(|s| s.to_string() == wanted);
    match bindings {
        Item::Value(Value::InlineTable(table)) => {
            let existing = table.iter().map(|(k, _)| k.to_string()).find(|k| same(k));
            let changed = match (existing, value) {
                (Some(key), Some(value)) => {
                    let unchanged = table.get(&key).is_some_and(|old| same_value(old, &value));
                    let decor = table.get(&key).map(|old| old.decor().clone());
                    let slot = table.get_mut(&key).ok_or_else(not_a_table)?;
                    *slot = value;
                    if let Some(decor) = decor {
                        *slot.decor_mut() = decor;
                    }
                    !unchanged
                }
                (None, Some(value)) => {
                    table.insert(&wanted, value);
                    true
                }
                (Some(key), None) => table.remove(&key).is_some(),
                (None, None) => false,
            };
            if changed {
                one_binding_per_line(table);
            }
            Ok(changed)
        }
        Item::Table(table) => {
            let existing = table.iter().map(|(k, _)| k.to_string()).find(|k| same(k));
            Ok(match (existing, value) {
                (Some(key), Some(value)) => {
                    let unchanged = table
                        .get(&key)
                        .and_then(Item::as_value)
                        .is_some_and(|old| same_value(old, &value));
                    let slot = table
                        .get_mut(&key)
                        .and_then(Item::as_value_mut)
                        .ok_or_else(not_a_table)?;
                    let decor = slot.decor().clone();
                    *slot = value;
                    *slot.decor_mut() = decor;
                    !unchanged
                }
                (None, Some(value)) => {
                    table.insert(&wanted, Item::Value(value));
                    true
                }
                (Some(key), None) => table.remove(&key).is_some(),
                (None, None) => false,
            })
        }
        Item::None | Item::Value(_) | Item::ArrayOfTables(_) => Err(not_a_table()),
    }
}

/// Lays out an inline bindings table one binding per line, each followed by a comma, and `}` on its own line; an
/// empty one is `{}`. What a binding already on its own line has above it, and every comment, stay as written.
fn one_binding_per_line(table: &mut InlineTable) {
    if table.is_empty() {
        table.set_trailing_comma(false);
        table.set_trailing("");
        return;
    }
    // A comment after a value, before its comma (the last binding's, when the table had no trailing comma), moves
    // after the comma: to the start of the next binding's line gap, or before `}`.
    let mut carried = String::new();
    for (mut key, value) in table.iter_mut() {
        let gap = raw_text(key.leaf_decor().prefix());
        let gap = if gap.contains('\n') {
            gap
        } else {
            format!("\n{BINDING_INDENT}")
        };
        key.leaf_decor_mut().set_prefix(format!("{carried}{gap}"));
        key.leaf_decor_mut().set_suffix(" ");
        value.decor_mut().set_prefix(" ");
        carried = raw_text(value.decor().suffix()).trim_end().to_owned();
        value.decor_mut().set_suffix("");
    }
    let closing = raw_text(Some(table.trailing()));
    let closing = if closing.contains('\n') {
        closing
    } else {
        "\n".to_owned()
    };
    table.set_trailing(format!("{carried}{closing}"));
    table.set_trailing_comma(true);
}

/// The text of a parsed or set gap; empty when there is none.
fn raw_text(raw: Option<&RawString>) -> String {
    raw.and_then(RawString::as_str).unwrap_or("").to_owned()
}

const BINDING_INDENT: &str = "    ";

fn same_value(old: &Value, new: &Value) -> bool {
    match (old, new) {
        (Value::String(a), Value::String(b)) => a.value() == b.value(),
        (Value::Boolean(a), Value::Boolean(b)) => a.value() == b.value(),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::model::client::ClientFile;

    fn paths(dir: &Path) -> Paths {
        Paths {
            home: dir.to_path_buf(),
            global: dir.join("piton"),
        }
    }

    fn change(sequence: &str, value: BindingEdit) -> BindingChange {
        BindingChange {
            sequence: sequence.parse().unwrap(),
            value,
        }
    }

    fn action(name: &str) -> BindingEdit {
        BindingEdit::Action(ActionName::parse(name).unwrap())
    }

    fn list() -> Vec<ContextName> {
        vec![ContextName::parse("session_list").unwrap()]
    }

    fn file(paths: &Paths) -> String {
        std::fs::read_to_string(paths.global.join("config.client.toml")).unwrap()
    }

    fn write(paths: &Paths, text: &str) {
        std::fs::create_dir_all(&paths.global).unwrap();
        std::fs::write(paths.global.join("config.client.toml"), text).unwrap();
    }

    #[test]
    fn a_new_block_is_appended_and_parses() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        write(&paths, "# fonts\n[appearance]\ntheme = \"neon\"\n");
        edit_keymap(
            &paths,
            &list(),
            Some(BlockDevice::Mac),
            BlockTarget::Last,
            &[
                change("j", action("next_session")),
                change("Command+Shift+K", BindingEdit::Off),
            ],
        )
        .unwrap();
        let text = file(&paths);
        assert!(text.starts_with("# fonts\n[appearance]\ntheme = \"neon\"\n"), "{text}");
        assert!(text.contains("context = [\"session_list\"]"), "{text}");
        assert!(text.contains("device = \"mac\""), "{text}");
        assert!(text.contains("\"shift+command+k\" = false"), "{text}");
        let parsed: ClientFile = toml::from_str(&text).unwrap();
        assert_eq!(parsed.keyboard.shortcuts.len(), 1);
        assert_eq!(parsed.keyboard.shortcuts[0].bindings.len(), 2);
    }

    #[test]
    fn the_last_matching_block_is_edited_in_place() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        let before = "\
# mine
[[keyboard.shortcuts]]
context = [\"session_list\"]
bindings = { j = \"next_session\" }   # vim

[[keyboard.shortcuts]]
context = [\"session_list\"]
override = true
bindings = { x = \"stop_session\" }

[[keyboard.shortcuts]]
context = [\"session_list\"]
[keyboard.shortcuts.bindings]
# down the list
\"command+shift+j\" = \"next_session\"
";
        write(&paths, before);
        edit_keymap(
            &paths,
            &list(),
            None,
            BlockTarget::Last,
            &[
                // The same key in another spelling replaces the value, keeping its comment.
                change("shift+command+j", action("previous_session")),
                change("k", action("previous_session")),
            ],
        )
        .unwrap();
        let text = file(&paths);
        // The first block and the override block are untouched.
        assert!(text.contains("bindings = { j = \"next_session\" }   # vim"), "{text}");
        assert!(text.contains("bindings = { x = \"stop_session\" }"), "{text}");
        // The last plain block got both changes, in its sub-table.
        assert!(
            text.contains("# down the list\n\"command+shift+j\" = \"previous_session\""),
            "{text}"
        );
        assert!(text.contains("k = \"previous_session\""), "{text}");
        // Removing a key leaves the rest.
        edit_keymap(
            &paths,
            &list(),
            None,
            BlockTarget::Last,
            &[change("k", BindingEdit::Remove)],
        )
        .unwrap();
        let text = file(&paths);
        assert!(!text.contains("k = "), "{text}");
        assert!(text.contains("\"command+shift+j\""), "{text}");
        // A new block goes after every block, even with a matching one before it.
        edit_keymap(
            &paths,
            &list(),
            None,
            BlockTarget::New,
            &[change("x", BindingEdit::Off)],
        )
        .unwrap();
        let parsed: ClientFile = toml::from_str(&file(&paths)).unwrap();
        assert_eq!(parsed.keyboard.shortcuts.len(), 4);
        let last = parsed.keyboard.shortcuts.last().unwrap();
        assert_eq!(last.bindings.len(), 1);
        assert!(!last.overrides);
    }

    #[test]
    fn a_new_block_has_one_binding_per_line() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        write(&paths, "[appearance]\ntheme = \"neon\"\n");
        edit_keymap(
            &paths,
            &list(),
            Some(BlockDevice::Mac),
            BlockTarget::Last,
            &[change("x", action("stop_session"))],
        )
        .unwrap();
        assert_eq!(
            file(&paths),
            "[appearance]\ntheme = \"neon\"\n\n\
             [[keyboard.shortcuts]]\n\
             context = [\"session_list\"]\n\
             device = \"mac\"\n\
             bindings = {\n    x = \"stop_session\",\n}\n"
        );
    }

    #[test]
    fn inline_bindings_are_laid_out_one_per_line() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        // A one-line table, with the stray spaces Settings used to write.
        write(
            &paths,
            "[[keyboard.shortcuts]]\nbindings = { \"option+command+n\" = false , \"command+p\" = false }\n",
        );
        edit_keymap(
            &paths,
            &[],
            None,
            BlockTarget::Last,
            &[
                change("option+shift+command+n", BindingEdit::Off),
                change("shift+command+n", action("new_empty_session")),
            ],
        )
        .unwrap();
        assert_eq!(
            file(&paths),
            "[[keyboard.shortcuts]]\nbindings = {\n\
             \x20   \"option+command+n\" = false,\n\
             \x20   \"command+p\" = false,\n\
             \x20   \"option+shift+command+n\" = false,\n\
             \x20   \"shift+command+n\" = \"new_empty_session\",\n\
             }\n"
        );
        // Removing a binding takes its line; the rest stay as they are.
        edit_keymap(
            &paths,
            &[],
            None,
            BlockTarget::Last,
            &[change("shift+command+n", BindingEdit::Remove)],
        )
        .unwrap();
        assert_eq!(
            file(&paths),
            "[[keyboard.shortcuts]]\nbindings = {\n\
             \x20   \"option+command+n\" = false,\n\
             \x20   \"command+p\" = false,\n\
             \x20   \"option+shift+command+n\" = false,\n\
             }\n"
        );
        // Removing every binding leaves an empty table.
        edit_keymap(
            &paths,
            &[],
            None,
            BlockTarget::Last,
            &[
                change("option+command+n", BindingEdit::Remove),
                change("command+p", BindingEdit::Remove),
                change("option+shift+command+n", BindingEdit::Remove),
            ],
        )
        .unwrap();
        assert_eq!(file(&paths), "[[keyboard.shortcuts]]\nbindings = {}\n");
    }

    #[test]
    fn a_multi_line_table_keeps_its_comments() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        let before = "\
[[keyboard.shortcuts]]
bindings = {
  # vim
  j = \"next_session\", # down
  k = \"previous_session\" # up
}
";
        write(&paths, before);
        edit_keymap(
            &paths,
            &[],
            None,
            BlockTarget::Last,
            &[change("x", action("stop_session"))],
        )
        .unwrap();
        let text = file(&paths);
        assert_eq!(
            text,
            "\
[[keyboard.shortcuts]]
bindings = {
  # vim
  j = \"next_session\", # down
  k = \"previous_session\", # up
    x = \"stop_session\",
}
"
        );
        let parsed: ClientFile = toml::from_str(&text).unwrap();
        assert_eq!(parsed.keyboard.shortcuts[0].bindings.len(), 3);
    }

    #[test]
    fn removing_from_a_missing_block_changes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        write(&paths, "[appearance]\ntheme = \"neon\"\n");
        edit_keymap(
            &paths,
            &[],
            None,
            BlockTarget::Last,
            &[change("command+k", BindingEdit::Remove)],
        )
        .unwrap();
        assert_eq!(file(&paths), "[appearance]\ntheme = \"neon\"\n");
    }

    #[test]
    fn a_result_the_reader_refuses_is_not_written() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        // An inline `keyboard` the edit can't extend: refused, the file as it was.
        let before = "keyboard = { shortcuts = 1 }\n";
        write(&paths, before);
        let result = edit_keymap(
            &paths,
            &[],
            None,
            BlockTarget::Last,
            &[change("command+k", action("new_session"))],
        );
        assert!(result.is_err());
        assert_eq!(file(&paths), before);
    }
}
