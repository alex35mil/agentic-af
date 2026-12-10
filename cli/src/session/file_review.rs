//! A file change asked of the user: the review dialog's format, recognizing it among a session's pending dialogs, and
//! where its diff's earlier version comes from. The change and its diff are `file_change.rs`'s.
//!
//! The format is pi's file review, which pi.nvim opens as its diff view: a `select` whose title is
//! `{"prompt", "toolName", "toolInput"}` with `toolName` `write` (`toolInput {path, content}`) or `edit` (`toolInput
//! {path, edits: [{oldText, newText}]}`). pi's sends it for its own `write` and `edit` (the permissions extension); the
//! daemon's protected writes add `current` (the file's content now, null for a new file), so a client that can't read
//! the file still shows a diff. [`ReviewTitle`] is the format's one definition: the protected write builds its title
//! with it, and a pending dialog is a review when its title parses as one.

use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::file_change::{self, Before, FileChange, FileDiff};
use crate::code::Language;

/// The review format's title.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReviewTitle {
    pub prompt: String,
    #[serde(flatten)]
    pub change: FileChange,
    /// The file's content now, from the daemon's protected write: null for a new file. pi's own reviews leave it out.
    #[serde(default, skip_serializing_if = "Current::is_unknown")]
    pub current: Current,
}

/// The file's content before the change, as the dialog says.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum Current {
    /// The dialog doesn't say (pi's own reviews): the daemon reads the file.
    #[default]
    Unknown,
    /// The file doesn't exist yet.
    Absent,
    Known(String),
}

impl Current {
    fn is_unknown(&self) -> bool {
        match self {
            Current::Unknown => true,
            Current::Absent | Current::Known(_) => false,
        }
    }
}

impl Serialize for Current {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            // Never written: `skip_serializing_if` leaves the key out.
            Current::Unknown | Current::Absent => serializer.serialize_none(),
            Current::Known(text) => serializer.serialize_some(text),
        }
    }
}

impl<'de> Deserialize<'de> for Current {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(match Option::<String>::deserialize(deserializer)? {
            None => Current::Absent,
            Some(text) => Current::Known(text),
        })
    }
}

impl ReviewTitle {
    /// The review in a pending dialog's `extension_ui_request` record, or `None` for any other dialog.
    pub fn of_dialog(dialog: &Value) -> Option<ReviewTitle> {
        if dialog.get("method").and_then(Value::as_str) != Some("select") {
            return None;
        }
        let title = dialog.get("title").and_then(Value::as_str)?;
        let review: ReviewTitle = serde_json::from_str(title).ok()?;
        match &review.change {
            FileChange::Edit { edits, .. } if edits.is_empty() => None,
            FileChange::Edit { .. } | FileChange::Write { .. } => Some(review),
        }
    }

    /// What the session state shows for it: `{path, language?}`.
    pub fn summary(&self) -> Value {
        let path = self.change.path();
        let mut summary = serde_json::Map::new();
        summary.insert("path".into(), Value::String(path.display().to_string()));
        if let Some(language) = Language::from_path(path) {
            summary.insert("language".into(), Value::String(language.name().into()));
        }
        Value::Object(summary)
    }

    /// The file's earlier version for the diff: what the dialog says, else the file now (the change isn't made yet).
    fn before(&self) -> Before {
        match &self.current {
            Current::Unknown => Before::InFile,
            Current::Absent => Before::Absent,
            Current::Known(text) => Before::Known(text.clone()),
        }
    }
}

/// A pending dialog's record for the view: a file review gets `review: {path, language?}`, so the apps show it as one
/// without parsing its title.
pub fn with_review(mut dialog: Value) -> Value {
    if let Some(review) = ReviewTitle::of_dialog(&dialog)
        && let Value::Object(map) = &mut dialog
    {
        map.insert("review".into(), review.summary());
    }
    dialog
}

/// `review`'s diff, as `session.file_review` replies. Synchronous, for a blocking thread.
pub fn diff(review: &ReviewTitle, workspace: &Path) -> FileDiff {
    file_change::diff(&review.change, &review.before(), workspace)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::{
        code::DiffLine,
        session::file_change::{Edit, FileDiffBody},
    };

    fn dialog(title: Value) -> Value {
        json!({"type": "extension_ui_request", "id": "d1", "method": "select", "title": title.to_string(),
            "options": ["Accept", "Reject"]})
    }

    fn pi_edit(path: &Path, edits: &[(&str, &str)]) -> ReviewTitle {
        let edits: Vec<Value> = edits.iter().map(|(o, n)| json!({"oldText": o, "newText": n})).collect();
        ReviewTitle::of_dialog(&dialog(json!({
            "prompt": format!("edit: {}", path.display()), "toolName": "edit",
            "toolInput": {"path": path, "edits": edits}
        })))
        .unwrap()
    }

    fn pi_write(path: &Path, content: &str) -> ReviewTitle {
        ReviewTitle::of_dialog(&dialog(json!({
            "prompt": "write", "toolName": "write", "toolInput": {"path": path, "content": content}
        })))
        .unwrap()
    }

    #[test]
    fn reviews_are_recognized_and_other_dialogs_are_not() {
        let edit = pi_edit(Path::new("/w/a.rs"), &[("a", "b")]);
        assert_eq!(edit.current, Current::Unknown);
        assert_eq!(
            edit.change,
            FileChange::Edit {
                path: "/w/a.rs".into(),
                edits: vec![Edit {
                    old_text: "a".into(),
                    new_text: "b".into()
                }]
            }
        );
        assert_eq!(edit.summary(), json!({"path": "/w/a.rs", "language": "rust"}));
        let write = pi_write(Path::new("/w/notes"), "x");
        assert_eq!(write.summary(), json!({"path": "/w/notes"}));
        let plain = json!({"method": "select", "title": "Allow?", "options": ["Allow", "Block"]});
        assert_eq!(ReviewTitle::of_dialog(&plain), None);
        let confirm = json!({"method": "confirm", "title": dialog(json!({})).get("title").unwrap()});
        assert_eq!(ReviewTitle::of_dialog(&confirm), None);
        let other_tool = dialog(json!({"prompt": "p", "toolName": "bash", "toolInput": {"command": "ls"}}));
        assert_eq!(ReviewTitle::of_dialog(&other_tool), None);
        let no_edits = dialog(json!({"prompt": "p", "toolName": "edit", "toolInput": {"path": "/a", "edits": []}}));
        assert_eq!(ReviewTitle::of_dialog(&no_edits), None);
    }

    /// A review dialog gets `review` in the view's state; any other dialog is left as it is.
    #[test]
    fn the_view_marks_reviews() {
        let review = with_review(dialog(json!({
            "prompt": "edit: /w/a.rs", "toolName": "edit",
            "toolInput": {"path": "/w/a.rs", "edits": [{"oldText": "a", "newText": "b"}]}
        })));
        assert_eq!(review["review"], json!({"path": "/w/a.rs", "language": "rust"}));
        let protected = crate::agent::write_dialog(
            "piton:w:1",
            Path::new("/r/.piton/config.toml"),
            crate::agent::Controls::Other,
            None,
            "x",
        );
        assert_eq!(
            with_review(protected)["review"],
            json!({"path": "/r/.piton/config.toml", "language": "toml"})
        );
        let plain = json!({"id": "d2", "method": "select", "title": "Allow?", "options": ["Allow"]});
        assert_eq!(with_review(plain.clone()), plain);
    }

    /// The protected write's title (`current` null for a new file, the content otherwise) round-trips.
    #[test]
    fn the_title_round_trips_with_current() {
        for current in [Current::Absent, Current::Known("old".into())] {
            let title = ReviewTitle {
                prompt: "write (protected): /r/x".into(),
                change: FileChange::Write {
                    path: "/r/x".into(),
                    content: "new".into(),
                },
                current: current.clone(),
            };
            let text = serde_json::to_string(&title).unwrap();
            let value: Value = serde_json::from_str(&text).unwrap();
            assert_eq!(value["toolName"], "write");
            assert_eq!(value["toolInput"], json!({"path": "/r/x", "content": "new"}));
            assert!(value.as_object().unwrap().contains_key("current"));
            assert_eq!(serde_json::from_str::<ReviewTitle>(&text).unwrap(), title);
        }
    }

    /// A protected write diffs against the `current` it carries; pi's own review against the file now.
    #[test]
    fn a_review_diffs_against_what_its_dialog_says() {
        let dir = tempfile::tempdir().unwrap();
        let title = ReviewTitle {
            prompt: "p".into(),
            change: FileChange::Write {
                path: "/elsewhere/config.toml".into(),
                content: "a = 2\n".into(),
            },
            current: Current::Known("a = 1\n".into()),
        };
        let FileDiffBody::Files { lines } = diff(&title, dir.path()).diff else {
            panic!("files")
        };
        assert!(matches!(
            &lines[..],
            [DiffLine::Removed { old: 1, .. }, DiffLine::Added { new: 1, .. }]
        ));
        let workspace = dir.path().canonicalize().unwrap();
        std::fs::write(workspace.join("a.rs"), "fn a() {}\n").unwrap();
        let FileDiffBody::Files { lines } =
            diff(&pi_edit(&workspace.join("a.rs"), &[("fn a", "fn b")]), &workspace).diff
        else {
            panic!("files")
        };
        assert!(matches!(&lines[..], [DiffLine::Removed { .. }, DiffLine::Added { .. }]));
    }
}
