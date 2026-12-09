//! A change to a file an agent asked for (pi's `write` or `edit`), and its highlighted diff for the apps. A pending file
//! review (`file_review.rs`) and a tool call in the conversation (`session.tool_diff`) both show one.
//!
//! The diff is the whole file's when both versions are known: each line keeps the meaning it has in its version, so a
//! hunk never starts inside a comment. Where the earlier version comes from is [`Before`]: given (a protected write's
//! current content), the file now (a change not made yet), or the file now with an edit taken back out (a change already
//! made). When neither version can be had, each replacement's own text is highlighted by itself.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::code::{self, DiffLine, Highlighted, Language};

/// What the change does: pi's `write` and `edit` arguments.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "toolName", content = "toolInput", rename_all = "snake_case")]
pub enum FileChange {
    Write { path: PathBuf, content: String },
    Edit { path: PathBuf, edits: Vec<Edit> },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Edit {
    pub old_text: String,
    pub new_text: String,
}

impl FileChange {
    pub fn path(&self) -> &Path {
        match self {
            FileChange::Write { path, .. } | FileChange::Edit { path, .. } => path,
        }
    }

    /// The change a `write` or `edit` call's arguments ask for; `None` for any other tool, or arguments without a path.
    /// An `edit` may still have pi's older single replacement (`oldText`, `newText`), which pi accepts too.
    pub fn of_call(name: &str, args: &Value) -> Option<FileChange> {
        let path = PathBuf::from(args.get("path").and_then(Value::as_str)?);
        let text = |value: &Value, key: &str| value.get(key).and_then(Value::as_str).map(str::to_string);
        match name {
            "write" => Some(FileChange::Write {
                path,
                content: text(args, "content").unwrap_or_default(),
            }),
            "edit" => {
                let edit = |value: &Value| {
                    Some(Edit {
                        old_text: text(value, "oldText")?,
                        new_text: text(value, "newText")?,
                    })
                };
                let edits: Vec<Edit> = match args.get("edits").and_then(Value::as_array) {
                    Some(edits) => edits.iter().filter_map(edit).collect(),
                    None => edit(args).into_iter().collect(),
                };
                (!edits.is_empty()).then_some(FileChange::Edit { path, edits })
            }
            _ => None,
        }
    }

    /// Lines added and removed, from the change alone (the file isn't read): an edit's replacements diffed line by line,
    /// a write's content all added.
    pub fn counts(&self) -> (usize, usize) {
        match self {
            FileChange::Write { content, .. } => (content.lines().count(), 0),
            FileChange::Edit { edits, .. } => edits.iter().fold((0, 0), |(added, removed), edit| {
                let diff = similar::TextDiff::from_lines(&edit.old_text, &edit.new_text);
                let (a, r) = diff
                    .iter_all_changes()
                    .fold((0, 0), |(a, r), change| match change.tag() {
                        similar::ChangeTag::Insert => (a + 1, r),
                        similar::ChangeTag::Delete => (a, r + 1),
                        similar::ChangeTag::Equal => (a, r),
                    });
                (added + a, removed + r)
            }),
        }
    }
}

/// Where the file's earlier version comes from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Before {
    /// Given: a protected write's current content.
    Known(String),
    /// The file doesn't exist yet.
    Absent,
    /// The file as it is now: the change isn't made yet.
    InFile,
    /// The file as it is now has the change: an edit is taken back out of it; a write's earlier content is gone.
    Applied,
}

/// A change's diff, as `session.file_review` and `session.tool_diff` reply.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct FileDiff {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<Language>,
    pub diff: FileDiffBody,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum FileDiffBody {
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

/// `change`'s diff. `workspace` is the session's: the only place the file is read from, after resolving symlinks, so an
/// agent's path can't make the daemon show a file outside it. Synchronous, for a blocking thread.
pub fn diff(change: &FileChange, before: &Before, workspace: &Path) -> FileDiff {
    let path = change.path();
    let language = Language::from_path(path);
    let read = || read_inside(workspace, path);
    let versions: Result<(String, String), Vec<(String, String)>> = match (change, before) {
        (FileChange::Write { content, .. }, Before::Known(current)) => Ok((current.clone(), content.clone())),
        (FileChange::Write { content, .. }, Before::Absent | Before::Applied) => Ok((String::new(), content.clone())),
        (FileChange::Write { content, .. }, Before::InFile) => match read() {
            Read::Text(old) => Ok((old, content.clone())),
            Read::Missing => Ok((String::new(), content.clone())),
            Read::Unavailable => Err(vec![(String::new(), content.clone())]),
        },
        (FileChange::Edit { edits, .. }, before) => {
            let hunks = || edits.iter().map(|e| (e.old_text.clone(), e.new_text.clone())).collect();
            let file = || match read() {
                Read::Text(text) => Some(text),
                Read::Missing | Read::Unavailable => None,
            };
            let versions = match before {
                Before::Known(text) => apply(text, edits).map(|new| (normalize(text), new)),
                Before::Absent => None,
                Before::InFile => file().and_then(|old| apply(&old, edits).map(|new| (normalize(&old), new))),
                Before::Applied => file().and_then(|new| {
                    let reversed: Vec<Edit> = edits
                        .iter()
                        .map(|e| Edit {
                            old_text: e.new_text.clone(),
                            new_text: e.old_text.clone(),
                        })
                        .collect();
                    apply(&new, &reversed).map(|old| (old, normalize(&new)))
                }),
            };
            versions.ok_or_else(hunks)
        }
    };
    let diff = match versions {
        Ok((old, new)) if old.len() <= code::MAX_INPUT && new.len() <= code::MAX_INPUT => FileDiffBody::Files {
            lines: code::diff(
                &code::highlight(language, &old),
                &code::highlight(language, &new),
                code::CONTEXT_LINES,
            ),
        },
        Ok((old, new)) => FileDiffBody::Hunks {
            hunks: vec![Hunk {
                removed: Highlighted::plain(&old),
                added: Highlighted::plain(&new),
            }],
        },
        Err(hunks) => FileDiffBody::Hunks {
            hunks: hunks
                .iter()
                .map(|(removed, added)| Hunk {
                    removed: (*code::highlight(language, removed)).clone(),
                    added: (*code::highlight(language, added)).clone(),
                })
                .collect(),
        },
    };
    FileDiff {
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
/// fuzzily, which only pi does. Taking a made edit back out is the same with each edit's texts swapped.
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

    fn edit(path: &Path, edits: &[(&str, &str)]) -> FileChange {
        FileChange::Edit {
            path: path.to_path_buf(),
            edits: edits
                .iter()
                .map(|(o, n)| Edit {
                    old_text: o.to_string(),
                    new_text: n.to_string(),
                })
                .collect(),
        }
    }

    fn write(path: &Path, content: &str) -> FileChange {
        FileChange::Write {
            path: path.to_path_buf(),
            content: content.into(),
        }
    }

    fn kind(diff: &FileDiff) -> &'static str {
        match diff.diff {
            FileDiffBody::Files { .. } => "files",
            FileDiffBody::Hunks { .. } => "hunks",
        }
    }

    #[test]
    fn calls_give_their_change() {
        let edits = json!({"path": "/w/a.rs", "edits": [{"oldText": "a", "newText": "b"}]});
        assert_eq!(
            FileChange::of_call("edit", &edits),
            Some(edit(Path::new("/w/a.rs"), &[("a", "b")]))
        );
        let legacy = json!({"path": "/w/a.rs", "oldText": "a", "newText": "b"});
        assert_eq!(
            FileChange::of_call("edit", &legacy),
            FileChange::of_call("edit", &edits)
        );
        assert_eq!(
            FileChange::of_call("write", &json!({"path": "/w/n", "content": "x"})),
            Some(write(Path::new("/w/n"), "x"))
        );
        assert_eq!(FileChange::of_call("edit", &json!({"path": "/w/a", "edits": []})), None);
        assert_eq!(FileChange::of_call("write", &json!({})), None);
        assert_eq!(FileChange::of_call("bash", &json!({"path": "/w/a"})), None);
    }

    #[test]
    fn a_known_write_diffs_against_its_content() {
        let dir = tempfile::tempdir().unwrap();
        let change = write(Path::new("/elsewhere/config.toml"), "a = 2\n");
        let diff = diff(&change, &Before::Known("a = 1\n".into()), dir.path());
        assert_eq!(diff.language, Some(Language::Toml));
        let FileDiffBody::Files { lines } = diff.diff else {
            panic!("files")
        };
        assert!(matches!(
            &lines[..],
            [DiffLine::Removed { old: 1, .. }, DiffLine::Added { new: 1, .. }]
        ));
        let FileDiffBody::Files { lines } = super::diff(&change, &Before::Absent, dir.path()).diff else {
            panic!("files")
        };
        assert!(matches!(&lines[..], [DiffLine::Added { new: 1, .. }]));
    }

    #[test]
    fn writes_read_the_file_inside_the_workspace() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().join("w");
        std::fs::create_dir_all(&workspace).unwrap();
        std::fs::write(workspace.join("a.rs"), "fn a() {}\n").unwrap();
        // An existing file: its whole diff.
        let diff_of = |change: &FileChange, before: &Before| diff(change, before, &workspace);
        assert_eq!(
            kind(&diff_of(
                &write(&workspace.join("a.rs"), "fn b() {}\n"),
                &Before::InFile
            )),
            "files"
        );
        // A new file: all added.
        let FileDiffBody::Files { lines } =
            diff_of(&write(&workspace.join("new.rs"), "fn n() {}\n"), &Before::InFile).diff
        else {
            panic!("files")
        };
        assert!(matches!(&lines[..], [DiffLine::Added { .. }]));
        // Made already: its earlier content is gone, so all added.
        let FileDiffBody::Files { lines } =
            diff_of(&write(&workspace.join("a.rs"), "fn a() {}\n"), &Before::Applied).diff
        else {
            panic!("files")
        };
        assert!(matches!(&lines[..], [DiffLine::Added { .. }]));
        // Outside the workspace: never read, the content alone.
        std::fs::write(dir.path().join("secret.rs"), "secret\n").unwrap();
        let FileDiffBody::Hunks { hunks } = diff_of(&write(&dir.path().join("secret.rs"), "x\n"), &Before::InFile).diff
        else {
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
        for before in [Before::InFile, Before::Applied] {
            let diff = diff(&edit(&workspace.join("link"), &[("the", "a")]), &before, &workspace);
            assert_eq!(kind(&diff), "hunks");
            let text = serde_json::to_string(&diff).unwrap();
            assert!(!text.contains("secret"), "{text}");
        }
    }

    #[test]
    fn edits_apply_exactly_or_fall_back_to_their_own_text() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().canonicalize().unwrap();
        let file = workspace.join("a.rs");
        std::fs::write(&file, "/*\n * one\n * two\n */\nfn a() { 1 }\nfn b() { 1 }\n").unwrap();
        // Applies: the whole file's diff, and the changed comment line is still a comment.
        let FileDiffBody::Files { lines } =
            diff(&edit(&file, &[(" * two", " * three")]), &Before::InFile, &workspace).diff
        else {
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
            let FileDiffBody::Hunks { hunks } = diff(&edit(&file, &edits), &Before::InFile, &workspace).diff else {
                panic!("{edits:?}: hunks")
            };
            assert_eq!(hunks.len(), edits.len());
            assert_eq!(hunks[0].removed.line_text(0), edits[0].0.lines().next().unwrap());
        }
        // Several edits, in any order, against the original.
        let both = edit(&file, &[("fn b", "fn bb"), ("fn a", "fn aa")]);
        assert_eq!(kind(&diff(&both, &Before::InFile, &workspace)), "files");
    }

    /// An edit already made is taken back out of the file: the diff has the file's own line numbers. When its new text
    /// isn't in the file once (changed since, or a deletion), each replacement's own text instead.
    #[test]
    fn a_made_edit_is_taken_back_out_of_the_file() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().canonicalize().unwrap();
        let file = workspace.join("a.rs");
        std::fs::write(&file, "fn a() {}\nfn b() {}\nfn c() {}\n").unwrap();
        let made = edit(&file, &[("fn x() {}", "fn b() {}")]);
        let FileDiffBody::Files { lines } = diff(&made, &Before::Applied, &workspace).diff else {
            panic!("files")
        };
        assert!(
            lines.iter().any(|l| matches!(l, DiffLine::Removed { old: 2, .. })),
            "{lines:?}"
        );
        assert!(lines.iter().any(|l| matches!(l, DiffLine::Added { new: 2, .. })));
        for edits in [vec![("fn x() {}", "fn z() {}")], vec![("fn b() {}\n", "")]] {
            assert_eq!(kind(&diff(&edit(&file, &edits), &Before::Applied, &workspace)), "hunks");
        }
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
