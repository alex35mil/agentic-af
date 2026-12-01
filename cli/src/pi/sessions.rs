//! pi's own session files, read-only: where pi keeps a workspace's sessions, and a summary of each file (its id,
//! working folder, name, first user message, and last change), so a project lists the conversations it had, recorded
//! by Piton or not. The rules are pi 1.5's (`SessionManager.list`, `getDefaultSessionDir`; `docs/session-format.md`).

use std::{
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
};

use serde_json::Value;

/// Where pi keeps the sessions of `workspace` (canonical): `PI_CODING_AGENT_SESSION_DIR` in `env`, else the `sessionDir`
/// setting (the project's `.pi/settings.json` when pi trusts the project, then the agent directory's `settings.json`),
/// else `<agent dir>/sessions/--<path>--/`. Returns the folder and whether it's shared by several workspaces (a custom
/// one), whose files are then filtered by their working folder.
pub fn folder(workspace: &Path, env: &crate::launch::Env, home: &Path, project_trusted: bool) -> (PathBuf, bool) {
    let agent_dir = crate::launch::sandbox::agent_dir(
        env.get("PI_CODING_AGENT_DIR")
            .filter(|v| !v.is_empty())
            .map(String::as_str),
        home,
        workspace,
    );
    if let Some(dir) = env.get("PI_CODING_AGENT_SESSION_DIR").filter(|v| !v.is_empty()) {
        return (custom(dir, home, workspace), true);
    }
    let settings = |file: PathBuf| -> Option<String> {
        let text = std::fs::read_to_string(file).ok()?;
        let value: Value = serde_json::from_str(&text).ok()?;
        value
            .get("sessionDir")?
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    let project = match project_trusted {
        true => settings(workspace.join(".pi/settings.json")),
        false => None,
    };
    if let Some(dir) = project.or_else(|| settings(agent_dir.join("settings.json"))) {
        return (custom(&dir, home, workspace), true);
    }
    (default_folder(&agent_dir, workspace), false)
}

fn custom(dir: &str, home: &Path, workspace: &Path) -> PathBuf {
    workspace.join(crate::config::expand_home(dir, home))
}

/// pi's default folder for `workspace`: its path without the leading `/`, with `/`, `\`, and `:` as `-`, between `--`.
pub fn default_folder(agent_dir: &Path, workspace: &Path) -> PathBuf {
    let path = workspace.to_string_lossy();
    let safe: String = path
        .strip_prefix('/')
        .unwrap_or(&path)
        .chars()
        .map(|c| match c {
            '/' | '\\' | ':' => '-',
            other => other,
        })
        .collect();
    agent_dir.join("sessions").join(format!("--{safe}--"))
}

/// One session file, summarized.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Summary {
    pub file: PathBuf,
    pub id: String,
    /// The working folder pi recorded; empty for old files.
    pub cwd: PathBuf,
    /// The latest `session_info` name.
    pub name: Option<String>,
    /// The first line of the first user message.
    pub first_message: Option<String>,
    /// Whether the conversation has any user message: a file with none is an empty pi's.
    pub has_messages: bool,
    /// Unix milliseconds of the file's last change.
    pub modified: u64,
}

impl Summary {
    /// The title a list shows: its name, else its first message.
    pub fn title(&self) -> Option<String> {
        self.name.clone().or_else(|| self.first_message.clone())
    }
}

/// The session files in `folder` (`*.jsonl`), newest first by last change, without reading them.
pub fn files(folder: &Path) -> Vec<(PathBuf, u64)> {
    let Ok(entries) = std::fs::read_dir(folder) else {
        return Vec::new();
    };
    let mut files: Vec<(PathBuf, u64)> = entries
        .filter_map(Result::ok)
        .filter(|e| e.path().extension().is_some_and(|x| x == "jsonl"))
        .filter_map(|e| {
            let meta = e.metadata().ok()?;
            let modified = meta
                .modified()
                .ok()?
                .duration_since(std::time::UNIX_EPOCH)
                .ok()?
                .as_millis() as u64;
            meta.is_file().then(|| (e.path(), modified))
        })
        .collect();
    files.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    files
}

/// Whether `file` is a pi session file: a `.jsonl` whose first line is pi's session header.
pub fn is_session_file(file: &Path) -> bool {
    let header = || -> Option<bool> {
        if file.extension()? != "jsonl" || !file.symlink_metadata().ok()?.is_file() {
            return Some(false);
        }
        let line = BufReader::new(std::fs::File::open(file).ok()?).lines().next()?.ok()?;
        let header: Value = serde_json::from_str(&line).ok()?;
        Some(header.get("type")?.as_str()? == "session")
    };
    header().unwrap_or(false)
}

/// Reads one session file's summary; `None` when it isn't a pi session file.
pub fn summarize(file: &Path, modified: u64) -> Option<Summary> {
    let reader = BufReader::new(std::fs::File::open(file).ok()?);
    let mut lines = reader.lines();
    let header: Value = serde_json::from_str(&lines.next()?.ok()?).ok()?;
    if header.get("type")?.as_str()? != "session" {
        return None;
    }
    let mut summary = Summary {
        file: file.to_path_buf(),
        id: header.get("id")?.as_str()?.to_string(),
        cwd: PathBuf::from(header.get("cwd").and_then(Value::as_str).unwrap_or_default()),
        name: None,
        first_message: None,
        has_messages: false,
        modified,
    };
    for line in lines.map_while(Result::ok) {
        let Ok(entry) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        match entry.get("type").and_then(Value::as_str) {
            Some("session_info") => {
                summary.name = entry
                    .get("name")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|n| !n.is_empty())
                    .map(str::to_string);
            }
            Some("message") => {
                let message = entry.get("message");
                if message.and_then(|m| m.get("role")).and_then(Value::as_str) != Some("user") {
                    continue;
                }
                summary.has_messages = true;
                if summary.first_message.is_none() {
                    summary.first_message = message.and_then(|m| m.get("content")).and_then(first_line);
                }
            }
            Some(_) | None => {}
        }
    }
    Some(summary)
}

/// The first non-empty line of a message's content (a string, or text blocks), at most 80 characters.
fn first_line(content: &Value) -> Option<String> {
    let text = match content {
        Value::String(text) => text.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Null | Value::Bool(_) | Value::Number(_) | Value::Object(_) => return None,
    };
    let line = text.lines().map(str::trim).find(|l| !l.is_empty())?;
    Some(match line.chars().count() > 80 {
        true => format!("{}…", line.chars().take(79).collect::<String>()),
        false => line.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_default_folder_is_pi_s() {
        assert_eq!(
            default_folder(Path::new("/a/agent"), Path::new("/Users/me/Projects/app.workers/fix")),
            PathBuf::from("/a/agent/sessions/--Users-me-Projects-app.workers-fix--")
        );
    }

    #[test]
    fn folders_follow_pi_s_order() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let agent = home.join("agent");
        let workspace = home.join("repo");
        std::fs::create_dir_all(workspace.join(".pi")).unwrap();
        std::fs::create_dir_all(&agent).unwrap();
        let mut env: crate::launch::Env = [("PI_CODING_AGENT_DIR".to_string(), agent.display().to_string())].into();
        assert_eq!(
            folder(&workspace, &env, home, true),
            (default_folder(&agent, &workspace), false)
        );
        std::fs::write(agent.join("settings.json"), r#"{"sessionDir": "~/global-sessions"}"#).unwrap();
        assert_eq!(
            folder(&workspace, &env, home, true),
            (home.join("global-sessions"), true)
        );
        std::fs::write(workspace.join(".pi/settings.json"), r#"{"sessionDir": "local"}"#).unwrap();
        assert_eq!(folder(&workspace, &env, home, true), (workspace.join("local"), true));
        // An untrusted project's settings aren't read.
        assert_eq!(
            folder(&workspace, &env, home, false),
            (home.join("global-sessions"), true)
        );
        env.insert("PI_CODING_AGENT_SESSION_DIR".into(), "/env/sessions".into());
        assert_eq!(
            folder(&workspace, &env, home, true),
            (PathBuf::from("/env/sessions"), true)
        );
    }

    #[test]
    fn files_are_summarized() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("2026_a.jsonl");
        let lines = [
            r#"{"type":"session","version":3,"id":"a","timestamp":"t","cwd":"/w"}"#,
            r#"{"type":"message","id":"1","parentId":null,"timestamp":"t","message":{"role":"system","content":""}}"#,
            r#"{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{"role":"user","content":[{"type":"text","text":"\n  Fix the login bug\nplease"}]}}"#,
            r#"{"type":"session_info","id":"3","parentId":"2","timestamp":"t","name":"Login"}"#,
            "not json",
        ];
        std::fs::write(&file, lines.join("\n")).unwrap();
        let summary = summarize(&file, 9).unwrap();
        assert_eq!(summary.id, "a");
        assert_eq!(summary.cwd, PathBuf::from("/w"));
        assert_eq!(summary.first_message.as_deref(), Some("Fix the login bug"));
        assert_eq!(summary.title().as_deref(), Some("Login"));
        assert!(summary.has_messages);
        let empty = dir.path().join("b.jsonl");
        std::fs::write(&empty, lines[0]).unwrap();
        assert!(!summarize(&empty, 1).unwrap().has_messages);
        let other = dir.path().join("c.jsonl");
        std::fs::write(&other, "{\"type\":\"x\"}").unwrap();
        assert_eq!(summarize(&other, 1), None);
        std::fs::write(dir.path().join("notes.txt"), "").unwrap();
        let listed: Vec<_> = files(dir.path()).into_iter().map(|(f, _)| f).collect();
        assert_eq!(listed.len(), 3);
    }
}
