//! A file change asked of the user: the review dialog's format, recognizing it among a session's pending dialogs, and
//! its highlighted diff for the apps.
//!
//! The format is pi's file review, which pi.nvim opens as its diff view: a `select` whose title is
//! `{"prompt", "toolName", "toolInput"}` with `toolName` `write` (`toolInput {path, content}`) or `edit` (`toolInput
//! {path, edits: [{oldText, newText}]}`). pi's sends it for its own `write` and `edit` (the permissions extension); the
//! daemon's protected writes add `current` (the file's content now, null for a new file), so a client that can't read
//! the file still shows a diff. [`ReviewTitle`] is the format's one definition: the protected write builds its title
//! with it, and a pending dialog is a review when its title parses as one.
//!
//! The diff is the whole file's when both versions are known (a protected write's `current`, or the file read from the
//! session's workspace that an edit applies to exactly): each line keeps the meaning it has in its version, so a hunk
//! never starts inside a comment. Otherwise each replacement's own text is highlighted by itself.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::code::{self, DiffLine, Highlighted, Language};

/// The review format's title.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReviewTitle {
    pub prompt: String,
    #[serde(flatten)]
    pub change: ReviewChange,
    /// The file's content now, from the daemon's protected write: null for a new file. pi's own reviews leave it out.
    #[serde(default, skip_serializing_if = "Current::is_unknown")]
    pub current: Current,
}

/// What the review asks to change.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "toolName", content = "toolInput", rename_all = "snake_case")]
pub enum ReviewChange {
    Write { path: PathBuf, content: String },
    Edit { path: PathBuf, edits: Vec<Edit> },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Edit {
    pub old_text: String,
    pub new_text: String,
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

impl ReviewChange {
    pub fn path(&self) -> &Path {
        match self {
            ReviewChange::Write { path, .. } | ReviewChange::Edit { path, .. } => path,
        }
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
            ReviewChange::Edit { edits, .. } if edits.is_empty() => None,
            ReviewChange::Edit { .. } | ReviewChange::Write { .. } => Some(review),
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

/// The review's diff, as `session.file_review` replies.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Review {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<Language>,
    pub diff: ReviewDiff,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ReviewDiff {
    /// Both versions of the whole file were known: its diff, each line highlighted as part of its version.
    Files { lines: Vec<DiffLine> },
    /// They weren't: each replacement's own text, highlighted by itself.
    Hunks { hunks: Vec<Hunk> },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Hunk {
    pub removed: Highlighted,
    pub added: Highlighted,
}

/// `review`'s diff. `workspace` is the session's: the only place the file is read from, after resolving symlinks, so an
/// agent's path can't make the daemon show a file outside it. Synchronous, for a blocking thread.
pub fn diff(review: &ReviewTitle, workspace: &Path) -> Review {
    let path = review.change.path();
    let language = Language::from_path(path);
    let read = || read_inside(workspace, path);
    let versions: Result<(String, String), Vec<(String, String)>> = match (&review.change, &review.current) {
        (ReviewChange::Write { content, .. }, Current::Known(current)) => Ok((current.clone(), content.clone())),
        (ReviewChange::Write { content, .. }, Current::Absent) => Ok((String::new(), content.clone())),
        (ReviewChange::Write { content, .. }, Current::Unknown) => match read() {
            Read::Text(old) => Ok((old, content.clone())),
            Read::Missing => Ok((String::new(), content.clone())),
            Read::Unavailable => Err(vec![(String::new(), content.clone())]),
        },
        (ReviewChange::Edit { edits, .. }, current) => {
            let hunks = || edits.iter().map(|e| (e.old_text.clone(), e.new_text.clone())).collect();
            let old = match current {
                Current::Known(text) => Some(text.clone()),
                Current::Absent => None,
                Current::Unknown => match read() {
                    Read::Text(text) => Some(text),
                    Read::Missing | Read::Unavailable => None,
                },
            };
            match old {
                Some(old) => match apply(&old, edits) {
                    Some(new) => Ok((normalize(&old), new)),
                    None => Err(hunks()),
                },
                None => Err(hunks()),
            }
        }
    };
    let diff = match versions {
        Ok((old, new)) if old.len() <= code::MAX_INPUT && new.len() <= code::MAX_INPUT => ReviewDiff::Files {
            lines: code::diff(
                &code::highlight(language, &old),
                &code::highlight(language, &new),
                code::CONTEXT_LINES,
            ),
        },
        Ok((old, new)) => ReviewDiff::Hunks {
            hunks: vec![Hunk {
                removed: Highlighted::plain(&old),
                added: Highlighted::plain(&new),
            }],
        },
        Err(hunks) => ReviewDiff::Hunks {
            hunks: hunks
                .iter()
                .map(|(removed, added)| Hunk {
                    removed: (*code::highlight(language, removed)).clone(),
                    added: (*code::highlight(language, added)).clone(),
                })
                .collect(),
        },
    };
    Review {
        path: path.display().to_string(),
        language,
        diff,
    }
}

/// A file read from inside the workspace.
enum Read {
    Text(String),
    /// Nothing at the path (inside the workspace): a new file.
    Missing,
    /// Outside the workspace, through a symlink out of it, not a regular file, too large, or not text.
    Unavailable,
}

fn read_inside(workspace: &Path, path: &Path) -> Read {
    let Ok(root) = workspace.canonicalize() else {
        return Read::Unavailable;
    };
    let path = match path.is_absolute() {
        true => path.to_path_buf(),
        false => workspace.join(path),
    };
    let resolved = match path.canonicalize() {
        Ok(resolved) => resolved,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            // A new file: its folder must still be the workspace's.
            let inside = path
                .parent()
                .and_then(|parent| parent.canonicalize().ok())
                .is_some_and(|parent| parent.starts_with(&root));
            return match inside {
                true => Read::Missing,
                false => Read::Unavailable,
            };
        }
        Err(_) => return Read::Unavailable,
    };
    if !resolved.starts_with(&root) {
        return Read::Unavailable;
    }
    match std::fs::metadata(&resolved) {
        Ok(meta) if meta.is_file() && meta.len() <= code::MAX_INPUT as u64 => {}
        Ok(_) | Err(_) => return Read::Unavailable,
    }
    match std::fs::read(&resolved).map(String::from_utf8) {
        Ok(Ok(text)) => Read::Text(text),
        Ok(Err(_)) | Err(_) => Read::Unavailable,
    }
}

/// Line endings as pi's edit tool matches against them: LF only.
fn normalize(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n")
}

/// `old` with the edits applied as pi's edit tool applies exact matches: on the LF-normalized text, each `oldText`
/// found exactly once in the original, none overlapping. `None` when that doesn't hold: pi would refuse, or match
/// fuzzily, which only pi does.
fn apply(old: &str, edits: &[Edit]) -> Option<String> {
    let old = normalize(old);
    let mut ranges: Vec<(usize, usize, String)> = Vec::new();
    for edit in edits {
        let find = normalize(&edit.old_text);
        if find.is_empty() {
            return None;
        }
        let start = old.find(&find)?;
        // Counted as pi counts occurrences: without overlap.
        if old[start + find.len()..].contains(find.as_str()) {
            return None;
        }
        ranges.push((start, start + find.len(), normalize(&edit.new_text)));
    }
    ranges.sort_by_key(|(start, _, _)| *start);
    if ranges.windows(2).any(|w| w[0].1 > w[1].0) {
        return None;
    }
    let mut new = String::with_capacity(old.len());
    let mut at = 0;
    for (start, end, text) in ranges {
        new.push_str(&old[at..start]);
        new.push_str(&text);
        at = end;
    }
    new.push_str(&old[at..]);
    Some(new)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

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

    fn kind(review: &Review) -> &'static str {
        match review.diff {
            ReviewDiff::Files { .. } => "files",
            ReviewDiff::Hunks { .. } => "hunks",
        }
    }

    #[test]
    fn reviews_are_recognized_and_other_dialogs_are_not() {
        let edit = pi_edit(Path::new("/w/a.rs"), &[("a", "b")]);
        assert_eq!(edit.current, Current::Unknown);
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
                change: ReviewChange::Write {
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

    #[test]
    fn a_protected_write_diffs_against_its_current_content() {
        let dir = tempfile::tempdir().unwrap();
        let title = ReviewTitle {
            prompt: "p".into(),
            change: ReviewChange::Write {
                path: "/elsewhere/config.toml".into(),
                content: "a = 2\n".into(),
            },
            current: Current::Known("a = 1\n".into()),
        };
        let review = diff(&title, dir.path());
        assert_eq!(review.language, Some(Language::Toml));
        let ReviewDiff::Files { lines } = review.diff else {
            panic!("files")
        };
        assert!(matches!(
            &lines[..],
            [DiffLine::Removed { old: 1, .. }, DiffLine::Added { new: 1, .. }]
        ));
        let new_file = ReviewTitle {
            current: Current::Absent,
            ..title
        };
        let ReviewDiff::Files { lines } = diff(&new_file, dir.path()).diff else {
            panic!("files")
        };
        assert!(matches!(&lines[..], [DiffLine::Added { new: 1, .. }]));
    }

    #[test]
    fn pi_writes_read_the_file_inside_the_workspace() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().join("w");
        std::fs::create_dir_all(&workspace).unwrap();
        std::fs::write(workspace.join("a.rs"), "fn a() {}\n").unwrap();
        // An existing file: its whole diff.
        let review = diff(&pi_write(&workspace.join("a.rs"), "fn b() {}\n"), &workspace);
        assert_eq!(kind(&review), "files");
        // A new file: all added.
        let review = diff(&pi_write(&workspace.join("new.rs"), "fn n() {}\n"), &workspace);
        let ReviewDiff::Files { lines } = review.diff else {
            panic!("files")
        };
        assert!(matches!(&lines[..], [DiffLine::Added { .. }]));
        // Outside the workspace: never read, the content alone.
        std::fs::write(dir.path().join("secret.rs"), "secret\n").unwrap();
        let review = diff(&pi_write(&dir.path().join("secret.rs"), "x\n"), &workspace);
        let ReviewDiff::Hunks { hunks } = review.diff else {
            panic!("hunks")
        };
        assert!(hunks[0].removed.lines.is_empty());
    }

    #[test]
    fn a_symlink_out_of_the_workspace_is_never_read() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().join("w");
        std::fs::create_dir_all(&workspace).unwrap();
        std::fs::write(dir.path().join("secret"), "the secret\n").unwrap();
        std::os::unix::fs::symlink(dir.path().join("secret"), workspace.join("link")).unwrap();
        let review = diff(&pi_edit(&workspace.join("link"), &[("the", "a")]), &workspace);
        assert_eq!(kind(&review), "hunks");
        let text = serde_json::to_string(&review).unwrap();
        assert!(!text.contains("secret"), "{text}");
    }

    #[test]
    fn pi_edits_apply_exactly_or_fall_back_to_their_own_text() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().canonicalize().unwrap();
        let file = workspace.join("a.rs");
        std::fs::write(&file, "/*\n * one\n * two\n */\nfn a() { 1 }\nfn b() { 1 }\n").unwrap();
        // Applies: the whole file's diff, and the changed comment line is still a comment.
        let review = diff(&pi_edit(&file, &[(" * two", " * three")]), &workspace);
        let ReviewDiff::Files { lines } = review.diff else {
            panic!("files")
        };
        let added = lines
            .iter()
            .find_map(|l| match l {
                DiffLine::Added { runs, .. } => Some(runs.clone()),
                DiffLine::Same { .. } | DiffLine::Removed { .. } | DiffLine::Gap { .. } => None,
            })
            .unwrap();
        assert_eq!(added[0].meaning, Some(code::Meaning::Comment));
        // Not unique, overlapping, or not in the file (changed since): each replacement's own text.
        for edits in [
            vec![("{ 1 }", "{ 2 }")],
            vec![("fn a() { 1 }", "x"), ("{ 1 }\nfn b", "y")],
            vec![("fn c()", "fn d()")],
        ] {
            let review = diff(&pi_edit(&file, &edits), &workspace);
            let ReviewDiff::Hunks { hunks } = review.diff else {
                panic!("{edits:?}: hunks")
            };
            assert_eq!(hunks.len(), edits.len());
            assert_eq!(hunks[0].removed.line_text(0), edits[0].0.lines().next().unwrap());
        }
        // Several edits, in any order, against the original.
        let review = diff(&pi_edit(&file, &[("fn b", "fn bb"), ("fn a", "fn aa")]), &workspace);
        assert_eq!(kind(&review), "files");
    }

    #[test]
    fn edits_match_against_lf_line_endings() {
        assert_eq!(
            apply(
                "a\r\nb\r\n",
                &[Edit {
                    old_text: "a\nb".into(),
                    new_text: "c".into()
                }]
            ),
            Some("c\n".into())
        );
    }
}
