//! What the apps show of a tool call: its kind, worked out from the tool's name and arguments and filled in from its
//! results, its status, and its output's preview. The core decides all of it, so clients only draw.
//!
//! - [`ToolKind::of`] is the one match over the tools Piton renders on their own (`read`, `bash`, `edit`, `write`,
//!   `codemode`); every other tool is `Other`, shown by its most telling argument.
//! - A finished result's text may start with a status prefix, pi.nvim's convention that the permissions extension
//!   follows: `[accepted]` (done: the change was made), `[rejected]`, or `[aborted]`. The prefix decides the status over
//!   pi's error flag, and isn't shown ([`finished`]).
//! - `codemode` lists the calls its script made, from the result's `details.calls`, while it runs and after.

use serde::Serialize;
use serde_json::Value;

use super::tool_view::{Signoff, ToolView};

/// Tool output preview bounds.
const PREVIEW_LINES: usize = 40;
const PREVIEW_BYTES: usize = 4096;

/// Arguments shown as JSON for a tool with no telling argument are cut past this.
const INPUT_BYTES: usize = 4096;

/// An unknown tool's arguments that say most about the call, in order.
const TELLING_ARGUMENTS: [&str; 7] = ["url", "path", "file_path", "query", "command", "cmd", "pattern"];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolStatus {
    /// Called by the model, not started yet.
    Pending,
    Running,
    Done,
    Error,
    /// Refused, by the user or a rule: `[rejected]`.
    Rejected,
    /// In flight when the turn was aborted: `[aborted]`.
    Aborted,
}

/// How a finished call ended: its result's status prefix, or else pi's error flag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Done,
    Error,
    Rejected,
    Aborted,
}

impl From<Outcome> for ToolStatus {
    fn from(outcome: Outcome) -> Self {
        match outcome {
            Outcome::Done => ToolStatus::Done,
            Outcome::Error => ToolStatus::Error,
            Outcome::Rejected => ToolStatus::Rejected,
            Outcome::Aborted => ToolStatus::Aborted,
        }
    }
}

/// How a finished result ended, and its text without the status prefix.
pub fn finished(text: &str, is_error: bool) -> (Outcome, &str) {
    let trimmed = text.trim_start();
    for (prefix, outcome) in [
        ("[accepted]", Outcome::Done),
        ("[rejected]", Outcome::Rejected),
        ("[aborted]", Outcome::Aborted),
    ] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return (outcome, rest.trim_start());
        }
    }
    match is_error {
        true => (Outcome::Error, text),
        false => (Outcome::Done, text),
    }
}

/// What kind of tool a call is, and what its view needs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ToolKind {
    /// One line: the path and, once read, how many lines it returned (none for an image).
    Read {
        path: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        lines: Option<usize>,
    },
    Bash {
        command: String,
    },
    /// The change shows as a diff, fetched with `session.tool_diff`.
    Edit {
        path: String,
    },
    Write {
        path: String,
    },
    /// The script and the calls it made.
    Codemode {
        code: String,
        calls: Vec<NestedCall>,
    },
    /// Any other tool: its most telling argument, else its arguments as JSON; none when it has no arguments.
    Other {
        #[serde(skip_serializing_if = "Option::is_none")]
        input: Option<String>,
    },
}

/// A call a `codemode` script made, from its `details.calls`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct NestedCall {
    pub name: String,
    /// Its arguments as compact JSON, cut short by pi.
    pub args: String,
    pub status: NestedStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    /// Its error, without a status prefix.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The view its result declared, which the script carried in its own result (`details.views`, by the call's id):
    /// pi keeps no nested call's result.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub view: Option<ToolView>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NestedStatus {
    Running,
    Done,
    Error,
    /// The script stopped while it ran.
    Cancelled,
    Rejected,
    Aborted,
}

impl From<Outcome> for NestedStatus {
    fn from(outcome: Outcome) -> Self {
        match outcome {
            Outcome::Done => NestedStatus::Done,
            Outcome::Error => NestedStatus::Error,
            Outcome::Rejected => NestedStatus::Rejected,
            Outcome::Aborted => NestedStatus::Aborted,
        }
    }
}

impl ToolKind {
    /// The kind of a call to `name` with `args`. A known tool whose arguments lack what its kind shows gets it empty.
    pub fn of(name: &str, args: &Value) -> ToolKind {
        let text = |key: &str| args.get(key).and_then(Value::as_str).unwrap_or_default().to_string();
        match name {
            "read" => ToolKind::Read {
                path: text("path"),
                lines: None,
            },
            "bash" => ToolKind::Bash {
                command: text("command"),
            },
            "edit" => ToolKind::Edit { path: text("path") },
            "write" => ToolKind::Write { path: text("path") },
            "codemode" => ToolKind::Codemode {
                code: text("code"),
                calls: Vec::new(),
            },
            _ => ToolKind::Other { input: input(args) },
        }
    }

    /// What a result (partial or final) adds: read's line count once it's done, codemode's calls with their views.
    pub fn with_result(&mut self, args: &Value, result: &Value, status: ToolStatus) {
        let details = result.get("details");
        match self {
            ToolKind::Read { lines, .. } => {
                *lines = match status {
                    ToolStatus::Done => read_lines(args, result),
                    ToolStatus::Pending
                    | ToolStatus::Running
                    | ToolStatus::Error
                    | ToolStatus::Rejected
                    | ToolStatus::Aborted => None,
                }
            }
            ToolKind::Codemode { calls, .. } => {
                if let Some(Value::Array(nested)) = details.and_then(|d| d.get("calls")) {
                    let views = details.and_then(|d| d.get("views"));
                    *calls = nested.iter().filter_map(|call| nested_call(call, views)).collect();
                }
            }
            ToolKind::Bash { .. } | ToolKind::Edit { .. } | ToolKind::Write { .. } | ToolKind::Other { .. } => {}
        }
    }
}

/// A finished call's result in a few words, as an expanded tool block's row shows it after the call: `read`'s lines
/// ("42 lines"), a failed `bash`'s exit code ("exit 2", from pi's "Command exited with code N", `docs/pi-findings.md`),
/// an `edit`'s or a `write`'s lines added and removed ("+3 −1", from its arguments: a `write` counts its content as
/// added). None for anything else.
pub fn summary(name: &str, kind: &ToolKind, args: &Value, result: &Value) -> Option<String> {
    match kind {
        ToolKind::Read { lines: Some(lines), .. } => Some(match lines {
            1 => "1 line".to_string(),
            n => format!("{n} lines"),
        }),
        ToolKind::Read { lines: None, .. } => None,
        ToolKind::Bash { .. } => {
            let text = text_of(result.get("content").unwrap_or(result));
            let last = text.trim_end().lines().last()?;
            let code = last.trim().strip_prefix("Command exited with code ")?;
            code.parse::<i64>().ok().map(|code| format!("exit {code}"))
        }
        ToolKind::Edit { .. } | ToolKind::Write { .. } => {
            let change = super::file_change::FileChange::of_call(name, args)?;
            let (added, removed) = change.counts();
            Some(format!("+{added} −{removed}"))
        }
        ToolKind::Codemode { .. } | ToolKind::Other { .. } => None,
    }
}

/// An unknown tool's most telling argument, else its arguments as compact JSON, cut short.
fn input(args: &Value) -> Option<String> {
    let telling = TELLING_ARGUMENTS
        .iter()
        .find_map(|key| args.get(key).and_then(Value::as_str).filter(|s| !s.is_empty()));
    if let Some(value) = telling {
        return Some(value.to_string());
    }
    match args {
        Value::Object(map) if map.is_empty() => None,
        Value::Null => None,
        Value::Object(_) | Value::Array(_) | Value::Bool(_) | Value::Number(_) | Value::String(_) => {
            let json = args.to_string();
            Some(match json.len() > INPUT_BYTES {
                true => format!("{}…", &json[..floor_boundary(&json, INPUT_BYTES)]),
                false => json,
            })
        }
    }
}

/// How many of the file's lines a finished `read` returned: pi's own count when it cut the file, else the text's lines,
/// at most the `limit` asked for (pi adds a "more lines" note after them). None for an image.
fn read_lines(args: &Value, result: &Value) -> Option<usize> {
    let content = result.get("content").unwrap_or(&Value::Null);
    if has_image(content) {
        return None;
    }
    let truncation = result.get("details").and_then(|d| d.get("truncation"));
    if let Some(lines) = truncation.and_then(|t| t.get("outputLines")).and_then(Value::as_u64) {
        return Some(lines as usize);
    }
    let lines = text_of(content).lines().count();
    let limit = args.get("limit").and_then(Value::as_u64).map(|l| l as usize);
    Some(limit.map_or(lines, |limit| lines.min(limit)))
}

/// A script's call from its `details.calls` entry, with the view its script carried for it in `views` (by the call's id).
fn nested_call(call: &Value, views: Option<&Value>) -> Option<NestedCall> {
    let name = call.get("name").and_then(Value::as_str)?.to_string();
    let view = call
        .get("id")
        .and_then(Value::as_str)
        .and_then(|id| views.and_then(|views| views.get(id)))
        .and_then(ToolView::declared);
    let error = call.get("error").and_then(Value::as_str);
    let (status, error) = match call.get("status").and_then(Value::as_str) {
        Some("running") => (NestedStatus::Running, error),
        Some("cancelled") => (NestedStatus::Cancelled, error),
        Some("ok") => (NestedStatus::Done, error),
        // An error says how it ended: a refusal's text carries its prefix.
        Some(_) | None => {
            let (outcome, rest) = finished(error.unwrap_or_default(), true);
            (outcome.into(), error.map(|_| rest))
        }
    };
    Some(NestedCall {
        name,
        args: call.get("args").and_then(Value::as_str).unwrap_or_default().to_string(),
        status,
        duration_ms: call
            .get("durationMs")
            .and_then(Value::as_f64)
            .map(|ms| ms.round() as u64),
        error: error.filter(|e| !e.is_empty()).map(str::to_string),
        view,
    })
}

/// What a call did, as a tool block's collapsed line counts it ("Read 4 files · Ran 3 commands · Called GitHub 5 times ·
/// Edited view.rs"): the core decides the action and its object, the apps join a block's into one line. A `codemode`
/// call is never one: the calls its script made are (`ToolAction::all`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ToolAction {
    /// A file read.
    Read,
    /// A shell command run.
    Ran,
    /// A file changed (`edit`) or written (`write`), by its file name: edits are what a reader reviews, so they're named.
    Edited { file: String },
    /// A web search.
    Searched,
    /// A page fetched.
    Fetched,
    /// A call to an MCP server's tool (`mcp__<server>__<tool>`), by the server, as its name reads ("GitHub").
    Called { server: String },
    /// A review, by its report's signoff: any call whose result declares a review view.
    Reviewed { signoff: Signoff },
    /// Any other tool, by its name.
    Used { tool: String },
}

impl ToolAction {
    /// The actions of a call to `name`: one for most, a `codemode` script's calls for it (none while it hasn't made any).
    /// `view` is what the call declared (a review's report); a script's calls carry their own.
    pub fn all(name: &str, kind: &ToolKind, view: Option<&ToolView>) -> Vec<ToolAction> {
        match kind {
            ToolKind::Codemode { calls, .. } => calls
                .iter()
                .map(|call| Self::named(&call.name, call.view.as_ref()))
                .collect(),
            ToolKind::Read { .. } => vec![ToolAction::Read],
            ToolKind::Bash { .. } => vec![ToolAction::Ran],
            ToolKind::Edit { path } | ToolKind::Write { path } => vec![ToolAction::Edited { file: file_name(path) }],
            ToolKind::Other { .. } => vec![Self::named(name, view)],
        }
    }

    /// The action of a script's call or an unknown tool's: by the view it declared, else by its tool's name.
    fn named(name: &str, view: Option<&ToolView>) -> ToolAction {
        match view {
            Some(ToolView::Review { signoff, .. }) => return ToolAction::Reviewed { signoff: *signoff },
            None => {}
        }
        if let Some(rest) = name.strip_prefix("mcp__")
            && let Some((server, _tool)) = rest.split_once("__")
        {
            return ToolAction::Called {
                server: server_name(server),
            };
        }
        match name {
            "read" => ToolAction::Read,
            "bash" => ToolAction::Ran,
            "web_search" => ToolAction::Searched,
            "fetch" => ToolAction::Fetched,
            _ => ToolAction::Used { tool: name.to_string() },
        }
    }
}

/// A path's file name, or the path when it has none.
fn file_name(path: &str) -> String {
    std::path::Path::new(path)
        .file_name()
        .map_or_else(|| path.to_string(), |f| f.to_string_lossy().into_owned())
}

/// An MCP server's name as people read it: the known ones as their products spell them, any other with its first letter
/// up ("linear" → "Linear").
fn server_name(server: &str) -> String {
    match server {
        "github" => "GitHub".to_string(),
        "gitlab" => "GitLab".to_string(),
        _ => {
            let mut chars = server.chars();
            chars
                .next()
                .map_or_else(String::new, |first| first.to_uppercase().chain(chars).collect())
        }
    }
}

/// A result's preview: the tail of `text`, bounded, and whether it was cut. `images`: the full output has images the
/// preview can't show, so it counts as cut.
pub fn preview(text: &str, images: bool) -> (String, bool) {
    let lines: Vec<&str> = text.lines().collect();
    let mut truncated = images || lines.len() > PREVIEW_LINES;
    let mut out = lines[lines.len().saturating_sub(PREVIEW_LINES)..].join("\n");
    if out.len() > PREVIEW_BYTES {
        let mut cut = out.len() - PREVIEW_BYTES;
        while !out.is_char_boundary(cut) {
            cut += 1;
        }
        out = out[cut..].to_string();
        truncated = true;
    }
    (out, truncated)
}

/// Whether a content value has an image block.
pub fn has_image(content: &Value) -> bool {
    match content {
        Value::Array(blocks) => blocks
            .iter()
            .any(|b| b.get("type").and_then(Value::as_str) == Some("image")),
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Object(_) => false,
    }
}

/// The text of a content value: a string, or the `text` of its text blocks joined.
pub fn text_of(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::Object(_) => String::new(),
    }
}

/// The largest char boundary at or before `at`.
fn floor_boundary(s: &str, at: usize) -> usize {
    let mut at = at.min(s.len());
    while !s.is_char_boundary(at) {
        at -= 1;
    }
    at
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// A call's actions: reads and commands counted, edits by their file, searches and fetches, MCP calls by their server,
    /// a review by its signoff, any other tool by its name; a `codemode` call is the calls its script made.
    #[test]
    fn each_call_has_its_actions() {
        let actions = |name: &str, args: Value| ToolAction::all(name, &ToolKind::of(name, &args), None);
        assert_eq!(actions("read", json!({"path": "a/b.rs"})), [ToolAction::Read]);
        assert_eq!(actions("bash", json!({"command": "ls"})), [ToolAction::Ran]);
        assert_eq!(
            actions("edit", json!({"path": "cli/src/view.rs"})),
            [ToolAction::Edited { file: "view.rs".into() }]
        );
        assert_eq!(
            actions("write", json!({"path": "notes.md", "content": "x"})),
            [ToolAction::Edited {
                file: "notes.md".into()
            }]
        );
        assert_eq!(actions("web_search", json!({"query": "q"})), [ToolAction::Searched]);
        assert_eq!(actions("fetch", json!({"url": "u"})), [ToolAction::Fetched]);
        assert_eq!(
            actions("mcp__github__issue_read", json!({})),
            [ToolAction::Called {
                server: "GitHub".into()
            }]
        );
        assert_eq!(
            actions("mcp__linear__get_issue", json!({})),
            [ToolAction::Called {
                server: "Linear".into()
            }]
        );
        assert_eq!(
            actions("publish_plan", json!({})),
            [ToolAction::Used {
                tool: "publish_plan".into()
            }]
        );
        assert_eq!(
            actions("codemode", json!({"code": "x"})),
            [],
            "before its script calls anything"
        );
        // Its script's calls, each by its own name, or by the view the script carried for it: a review by its signoff
        // whatever the tool's name. A view that doesn't match, or one for another call, gives nothing.
        let review = |signoff: &str| json!({"type": "review", "findings": [], "signoff": signoff});
        let mut script = ToolKind::of("codemode", &json!({"code": "x"}));
        script.with_result(
            &json!({}),
            &json!({"details": {
                "calls": [
                    {"id": "c/1", "name": "mcp__github__issue_read", "args": "{}", "status": "ok"},
                    {"id": "c/2", "name": "read", "args": "{}", "status": "ok"},
                    {"id": "c/3", "name": "review_task", "args": "{}", "status": "ok"},
                    {"id": "c/4", "name": "review_epic", "args": "{}", "status": "ok"},
                    {"id": "c/5", "name": "review_task", "args": "{}", "status": "ok"}],
                "views": {"c/3": review("blocked"), "c/4": review("maybe"), "c/9": review("approved")}}}),
            ToolStatus::Done,
        );
        assert_eq!(
            ToolAction::all("codemode", &script, None),
            [
                ToolAction::Called {
                    server: "GitHub".into()
                },
                ToolAction::Read,
                ToolAction::Reviewed {
                    signoff: Signoff::Blocked
                },
                ToolAction::Used {
                    tool: "review_epic".into()
                },
                ToolAction::Used {
                    tool: "review_task".into()
                }
            ]
        );
        let ToolKind::Codemode { calls, .. } = &script else {
            panic!("codemode")
        };
        assert!(
            matches!(calls[2].view, Some(ToolView::Review { .. })),
            "the call keeps its view"
        );
        // A direct call is a review by the view its result declares, not by its name; without one, it's any tool.
        let report = ToolView::of(Some(&json!({"view": review("approved")})));
        for name in ["review", "review_task"] {
            assert_eq!(
                ToolAction::all(name, &ToolKind::of(name, &json!({})), report.as_ref()),
                [ToolAction::Reviewed {
                    signoff: Signoff::Approved
                }]
            );
        }
        assert_eq!(
            ToolAction::all("review", &ToolKind::of("review", &json!({})), None),
            [ToolAction::Used { tool: "review".into() }],
            "a review without its report yet"
        );
    }

    #[test]
    fn each_known_tool_has_its_kind() {
        assert_eq!(
            ToolKind::of("read", &json!({"path": "a.rs", "offset": 3})),
            ToolKind::Read {
                path: "a.rs".into(),
                lines: None
            }
        );
        assert_eq!(
            ToolKind::of("bash", &json!({"command": "ls\npwd"})),
            ToolKind::Bash {
                command: "ls\npwd".into()
            }
        );
        assert_eq!(
            ToolKind::of("edit", &json!({"path": "a", "edits": []})),
            ToolKind::Edit { path: "a".into() }
        );
        assert_eq!(
            ToolKind::of("write", &json!({"path": "a", "content": "x"})),
            ToolKind::Write { path: "a".into() }
        );
        assert_eq!(
            ToolKind::of("codemode", &json!({"code": "return 1"})),
            ToolKind::Codemode {
                code: "return 1".into(),
                calls: vec![]
            }
        );
        // Arguments missing: the kind stays, empty.
        assert_eq!(
            ToolKind::of("bash", &json!({})),
            ToolKind::Bash { command: String::new() }
        );
        assert_eq!(
            serde_json::to_value(ToolKind::of("read", &json!({"path": "a"}))).unwrap(),
            json!({"type": "read", "path": "a"})
        );
    }

    #[test]
    fn other_tools_show_their_most_telling_argument() {
        let other = |args: Value| {
            let ToolKind::Other { input } = ToolKind::of("mcp__x", &args) else {
                panic!("other")
            };
            input
        };
        assert_eq!(
            other(json!({"query": "rust", "url": "https://x"})).as_deref(),
            Some("https://x")
        );
        assert_eq!(other(json!({"pattern": "foo", "glob": "*.rs"})).as_deref(), Some("foo"));
        assert_eq!(
            other(json!({"path": "", "n": 2})).as_deref(),
            Some(r#"{"path":"","n":2}"#)
        );
        assert_eq!(other(json!({})), None);
        assert_eq!(other(Value::Null), None);
        let long = other(json!({"body": "é".repeat(INPUT_BYTES)})).unwrap();
        assert!(long.ends_with('…') && long.len() <= INPUT_BYTES + '…'.len_utf8());
    }

    #[test]
    fn prefixes_decide_the_status_over_the_error_flag() {
        assert_eq!(finished("[accepted] Applied.", false), (Outcome::Done, "Applied."));
        assert_eq!(finished("[accepted] Applied.", true), (Outcome::Done, "Applied."));
        assert_eq!(finished("[rejected] No.", false), (Outcome::Rejected, "No."));
        assert_eq!(finished("  [aborted]\nStopped", true), (Outcome::Aborted, "Stopped"));
        assert_eq!(finished("boom", true), (Outcome::Error, "boom"));
        assert_eq!(finished("ok [rejected]", false), (Outcome::Done, "ok [rejected]"));
    }

    #[test]
    fn a_read_counts_the_lines_it_returned() {
        let done = |args: Value, result: Value| {
            let mut kind = ToolKind::of("read", &args);
            kind.with_result(&args, &result, ToolStatus::Done);
            let ToolKind::Read { lines, .. } = kind else {
                panic!("read")
            };
            lines
        };
        let text = |t: &str| json!({"content": [{"type": "text", "text": t}]});
        assert_eq!(done(json!({"path": "a"}), text("a\nb\nc\n")), Some(3));
        // pi's note after a limited read isn't a line of the file.
        let limited = text("a\nb\n\n[8 more lines in file. Use offset=3 to continue.]");
        assert_eq!(done(json!({"path": "a", "limit": 2}), limited), Some(2));
        // Cut by pi: its own count.
        let cut = json!({"content": [{"type": "text", "text": "a\n\n[Showing lines 1-2000 of 9000.]"}],
            "details": {"truncation": {"truncated": true, "outputLines": 2000}}});
        assert_eq!(done(json!({"path": "a"}), cut), Some(2000));
        let image = json!({"content": [{"type": "text", "text": "Read image"}, {"type": "image", "image": 1}]});
        assert_eq!(done(json!({"path": "a.png"}), image), None);
        // A failed read counts nothing.
        let mut kind = ToolKind::of("read", &json!({"path": "a"}));
        kind.with_result(&json!({"path": "a"}), &text("ENOENT"), ToolStatus::Error);
        assert_eq!(
            kind,
            ToolKind::Read {
                path: "a".into(),
                lines: None
            }
        );
    }

    /// pi 1.5.2's `details.calls` (`dist/extensions/codemode/tool.d.ts`), from an update and from the end.
    #[test]
    fn codemode_lists_its_calls() {
        let args = json!({"code": "await tools.bash({command: 'ls'})"});
        let mut kind = ToolKind::of("codemode", &args);
        let running = json!({"content": [], "details": {"calls": [
            {"id": "c/1", "name": "bash", "args": "{\"command\":\"ls\"}", "status": "running"}
        ]}});
        kind.with_result(&args, &running, ToolStatus::Running);
        let ToolKind::Codemode { calls, .. } = &kind else {
            panic!("{kind:?}")
        };
        assert_eq!(calls[0].status, NestedStatus::Running);
        let end = json!({"content": [{"type": "text", "text": "Script completed"}], "details": {"calls": [
            {"id": "c/1", "name": "bash", "args": "{\"command\":\"ls\"}", "status": "ok", "durationMs": 12.6},
            {"id": "c/2", "name": "edit", "args": "{}", "status": "error", "durationMs": 3,
                "error": "[rejected] User rejected the edit."},
            {"id": "c/3", "name": "read", "args": "{}", "status": "error", "error": "ENOENT"},
            {"id": "c/4", "name": "bash", "args": "{}", "status": "cancelled"}
        ]}});
        kind.with_result(&args, &end, ToolStatus::Done);
        let ToolKind::Codemode { calls, .. } = kind else {
            panic!("codemode")
        };
        assert_eq!(
            calls[0],
            NestedCall {
                name: "bash".into(),
                args: "{\"command\":\"ls\"}".into(),
                status: NestedStatus::Done,
                duration_ms: Some(13),
                error: None,
                view: None,
            }
        );
        assert_eq!(calls[1].status, NestedStatus::Rejected);
        assert_eq!(calls[1].error.as_deref(), Some("User rejected the edit."));
        assert_eq!(calls[2].status, NestedStatus::Error);
        assert_eq!(calls[2].error.as_deref(), Some("ENOENT"));
        assert_eq!(calls[3].status, NestedStatus::Cancelled);
        // A result without details keeps the calls it had.
        let mut kept = ToolKind::Codemode {
            code: String::new(),
            calls: calls.clone(),
        };
        kept.with_result(&args, &json!({"content": []}), ToolStatus::Done);
        assert_eq!(
            kept,
            ToolKind::Codemode {
                code: String::new(),
                calls
            }
        );
    }

    #[test]
    fn previews_are_bounded_tails() {
        let long: String = (0..100).map(|i| format!("line{i}\n")).collect();
        let (text, truncated) = preview(&long, false);
        assert!(truncated);
        assert!(text.ends_with("line99"));
        assert_eq!(text.lines().count(), PREVIEW_LINES);
        assert_eq!(preview("ok", false), ("ok".to_string(), false));
        assert_eq!(preview("ok", true), ("ok".to_string(), true), "images count as cut");
    }
}
