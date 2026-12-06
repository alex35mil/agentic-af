//! Which model a session runs with: a model by provider and id ([`ModelRef`]), a thinking level ([`ThinkingLevel`]),
//! and the models a workspace's new session can use, with the model and level pi would start it with
//! ([`ModelList`]). A live session's list is its pi's (`get_available_models`); before a session runs, `models.mjs` asks
//! pi's SDK in the workspace's launch, as `providers` does, and the answer is cached until a file that decides it
//! changes.

use std::{
    path::{Path, PathBuf},
    sync::Mutex,
    time::Duration,
};

use serde::{Deserialize, Serialize};

use super::providers::{self, LookupError};
use crate::launch::oneoff;

const SCRIPT: &str = include_str!("models.mjs");

/// How long a list may take on its own: loading the user's extensions takes seconds.
const TIMEOUT: Duration = Duration::from_secs(60);

/// A model, as pi names it: `--model provider/id`, `set_model {provider, modelId}`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ModelRef {
    pub provider: String,
    pub id: String,
}

impl ModelRef {
    #[cfg(test)]
    pub fn new(provider: &str, id: &str) -> Self {
        ModelRef {
            provider: provider.into(),
            id: id.into(),
        }
    }

    /// What `pi --model` takes.
    pub fn pattern(&self) -> String {
        format!("{}/{}", self.provider, self.id)
    }
}

/// pi's thinking levels, lowest first. `xhigh` and `max` exist only on models that support them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ThinkingLevel {
    Off,
    Minimal,
    Low,
    Medium,
    High,
    Xhigh,
    Max,
}

impl ThinkingLevel {
    /// What pi's `--thinking` and `set_thinking_level` take.
    pub fn as_str(self) -> &'static str {
        match self {
            ThinkingLevel::Off => "off",
            ThinkingLevel::Minimal => "minimal",
            ThinkingLevel::Low => "low",
            ThinkingLevel::Medium => "medium",
            ThinkingLevel::High => "high",
            ThinkingLevel::Xhigh => "xhigh",
            ThinkingLevel::Max => "max",
        }
    }

    /// pi's name for a level; `None` for one this build doesn't know.
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "off" => Some(ThinkingLevel::Off),
            "minimal" => Some(ThinkingLevel::Minimal),
            "low" => Some(ThinkingLevel::Low),
            "medium" => Some(ThinkingLevel::Medium),
            "high" => Some(ThinkingLevel::High),
            "xhigh" => Some(ThinkingLevel::Xhigh),
            "max" => Some(ThinkingLevel::Max),
            _ => None,
        }
    }
}

/// The model and thinking level chosen for a new session: either may be left to pi's default. The model is boxed: a
/// choice sits in every first run's state, and most have none.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelChoice {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<Box<ModelRef>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking: Option<ThinkingLevel>,
}

impl ModelChoice {
    #[cfg(test)]
    pub fn new(model: Option<ModelRef>, thinking: Option<ThinkingLevel>) -> Self {
        ModelChoice {
            model: model.map(Box::new),
            thinking,
        }
    }

    /// Nothing chosen: pi's defaults.
    pub fn is_empty(&self) -> bool {
        self.model.is_none() && self.thinking.is_none()
    }

    /// pi's arguments for the choice: `--model` and `--thinking`, each only when chosen.
    pub fn args(&self) -> Vec<String> {
        let mut args = Vec::new();
        if let Some(model) = &self.model {
            args.extend(["--model".into(), model.pattern()]);
        }
        if let Some(thinking) = self.thinking {
            args.extend(["--thinking".into(), thinking.as_str().into()]);
        }
        args
    }
}

/// A model a session can use, with the thinking levels it supports.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelOption {
    pub provider: String,
    pub id: String,
    pub name: String,
    pub thinking: Vec<ThinkingLevel>,
}

/// What a session would start with when nothing is chosen: pi's default model (none when no model is usable) and
/// thinking level.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Defaults {
    pub model: Option<ModelRef>,
    pub thinking: ThinkingLevel,
}

/// The models a session can use, and what it starts with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelList {
    pub models: Vec<ModelOption>,
    pub default: Defaults,
}

impl ModelOption {
    /// From one of pi's model objects (`get_available_models`): its levels from its capabilities, as pi's
    /// `getSupportedThinkingLevels` decides them. `None` for an object without a provider or id.
    pub fn from_pi(model: &serde_json::Value) -> Option<Self> {
        let text = |key: &str| model.get(key).and_then(serde_json::Value::as_str).map(str::to_string);
        let provider = text("provider")?;
        let id = text("id")?;
        let name = text("name").unwrap_or_else(|| id.clone());
        Some(ModelOption {
            provider,
            id,
            name,
            thinking: supported_levels(model),
        })
    }
}

/// pi's `getSupportedThinkingLevels`: `off` alone for a model without reasoning; otherwise every level up to `high`
/// that its `thinkingLevelMap` doesn't turn off (`null`), and `xhigh` and `max` only when the map names them.
pub fn supported_levels(model: &serde_json::Value) -> Vec<ThinkingLevel> {
    if model.get("reasoning").and_then(serde_json::Value::as_bool) != Some(true) {
        return vec![ThinkingLevel::Off];
    }
    let map = model.get("thinkingLevelMap");
    [
        ThinkingLevel::Off,
        ThinkingLevel::Minimal,
        ThinkingLevel::Low,
        ThinkingLevel::Medium,
        ThinkingLevel::High,
        ThinkingLevel::Xhigh,
        ThinkingLevel::Max,
    ]
    .into_iter()
    .filter(|level| {
        let mapped = map.and_then(|m| m.get(level.as_str()));
        match level {
            ThinkingLevel::Xhigh | ThinkingLevel::Max => mapped.is_some_and(|v| !v.is_null()),
            ThinkingLevel::Off
            | ThinkingLevel::Minimal
            | ThinkingLevel::Low
            | ThinkingLevel::Medium
            | ThinkingLevel::High => !mapped.is_some_and(serde_json::Value::is_null),
        }
    })
    .collect()
}

/// Why a workspace's models couldn't be listed.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ListError {
    /// pi's package folder wasn't found, or the run failed: `message` says how.
    #[error("listing pi's models failed: {message}")]
    Failed { message: String },
}

impl From<LookupError> for ListError {
    fn from(e: LookupError) -> Self {
        ListError::Failed { message: e.to_string() }
    }
}

/// What a list is for: the same inputs give the same answer while the watched files don't change. The environment is a
/// digest of the launch's (a key set there makes a provider usable), kept in memory only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Key {
    pub package: PathBuf,
    pub checkout: PathBuf,
    pub mode: crate::launch::LaunchMode,
    pub project_trusted: bool,
    pub env: u64,
}

/// A digest of a launch's environment, for [`Key`]: never stored or shown.
pub fn env_digest(env: &crate::launch::Env) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    env.hash(&mut hasher);
    hasher.finish()
}

/// The files whose change can change a list: what decides a provider lookup, and pi's credentials (`auth.json`, whose
/// modification time is read, never its contents).
pub fn watched(agent_dir: &Path, checkout: &Path) -> Vec<PathBuf> {
    let mut files = providers::watched(agent_dir, checkout);
    files.push(agent_dir.join("auth.json"));
    files
}

type Stamps = Vec<(PathBuf, Option<std::time::SystemTime>)>;

fn stamps(files: &[PathBuf]) -> Stamps {
    files
        .iter()
        .map(|file| (file.clone(), std::fs::metadata(file).and_then(|m| m.modified()).ok()))
        .collect()
}

/// Lists, each kept while its watched files are as they were. A failed list isn't kept.
#[derive(Debug, Default)]
pub struct Cache {
    entries: Mutex<Vec<(Key, Stamps, ModelList)>>,
}

impl Cache {
    pub fn get(&self, key: &Key, files: &[PathBuf]) -> Option<ModelList> {
        let now = stamps(files);
        crate::session::lock(&self.entries)
            .iter()
            .find(|(k, seen, _)| k == key && *seen == now)
            .map(|(_, _, list)| list.clone())
    }

    pub fn put(&self, key: Key, files: &[PathBuf], list: &ModelList) {
        let mut entries = crate::session::lock(&self.entries);
        entries.retain(|(k, _, _)| *k != key);
        entries.push((key, stamps(files), list.clone()));
    }
}

/// Lists the models in `launch`, in `key`'s checkout.
pub async fn list(
    launch: &oneoff::Launch,
    tokens: &std::sync::Arc<crate::agent::Tokens>,
    pi_command: &str,
    key: &Key,
) -> Result<ModelList, ListError> {
    let failed = |message: String| ListError::Failed { message };
    let argv = vec![
        providers::node(pi_command, launch.env())?,
        "--input-type=module".into(),
        "-e".into(),
        SCRIPT.into(),
        "--".into(),
        key.package.to_string_lossy().into_owned(),
        key.checkout.to_string_lossy().into_owned(),
        match key.project_trusted {
            true => "approve",
            false => "no-approve",
        }
        .into(),
    ];
    let out = launch
        .run(tokens, argv, &key.checkout, "", TIMEOUT)
        .await
        .map_err(|e| failed(e.to_string()))?;
    if !out.status.success() {
        let stderr = out.stderr.trim();
        let line = stderr.lines().find(|l| l.contains("Error")).unwrap_or(stderr);
        return Err(failed(line.to_string()));
    }
    parse(&out.stdout)
}

/// The line before the answer: anything above it is what extensions printed while they loaded.
const MARKER: &str = "__PITON_MODELS__";

/// The answer as `models.mjs` prints it: levels as pi names them, so a level this build doesn't know is dropped, not a
/// failure.
#[derive(Deserialize)]
struct Answer {
    models: Vec<AnswerModel>,
    default: AnswerDefault,
}

#[derive(Deserialize)]
struct AnswerModel {
    provider: String,
    id: String,
    name: String,
    thinking: Vec<String>,
}

#[derive(Deserialize)]
struct AnswerDefault {
    model: Option<ModelRef>,
    thinking: String,
}

fn parse(stdout: &str) -> Result<ModelList, ListError> {
    let unreadable = |why: String| ListError::Failed {
        message: format!(
            "unreadable answer ({why}): {}",
            stdout.trim().chars().take(200).collect::<String>()
        ),
    };
    let (_, answer) = stdout
        .rsplit_once(&format!("{MARKER}\n"))
        .ok_or_else(|| unreadable("no answer line".into()))?;
    let answer: Answer = serde_json::from_str(answer.trim()).map_err(|e| unreadable(e.to_string()))?;
    Ok(ModelList {
        models: answer
            .models
            .into_iter()
            .map(|m| ModelOption {
                provider: m.provider,
                id: m.id,
                name: m.name,
                thinking: m.thinking.iter().filter_map(|l| ThinkingLevel::parse(l)).collect(),
            })
            .collect(),
        default: Defaults {
            model: answer.default.model,
            thinking: ThinkingLevel::parse(&answer.default.thinking).unwrap_or(ThinkingLevel::Off),
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_choice_passes_only_what_was_chosen() {
        assert!(ModelChoice::default().args().is_empty());
        let both = ModelChoice::new(
            Some(ModelRef::new("anthropic", "claude-sonnet-4")),
            Some(ThinkingLevel::High),
        );
        assert_eq!(
            both.args(),
            ["--model", "anthropic/claude-sonnet-4", "--thinking", "high"]
        );
        let thinking = ModelChoice::new(None, Some(ThinkingLevel::Off));
        assert_eq!(thinking.args(), ["--thinking", "off"]);
    }

    #[test]
    fn levels_follow_the_models_capabilities() {
        use ThinkingLevel::*;
        let levels = |model: serde_json::Value| supported_levels(&model);
        assert_eq!(levels(serde_json::json!({"reasoning": false})), [Off]);
        assert_eq!(levels(serde_json::json!({})), [Off]);
        assert_eq!(
            levels(serde_json::json!({"reasoning": true})),
            [Off, Minimal, Low, Medium, High]
        );
        assert_eq!(
            levels(
                serde_json::json!({"reasoning": true, "thinkingLevelMap": {"minimal": null, "xhigh": "x", "max": null}})
            ),
            [Off, Low, Medium, High, Xhigh]
        );
    }

    #[test]
    fn answers_parse() {
        let answer = |json: &str| format!("extension noise\n{MARKER}\n{json}\n");
        let list = parse(&answer(
            r#"{"models":[{"provider":"faux","id":"faux-1","name":"Faux 1","thinking":["off","high","future"]}],
                "default":{"model":{"provider":"faux","id":"faux-1"},"thinking":"high"}}"#,
        ))
        .unwrap();
        assert_eq!(list.models[0].thinking, [ThinkingLevel::Off, ThinkingLevel::High]);
        assert_eq!(list.default.thinking, ThinkingLevel::High);
        assert_eq!(list.default.model.unwrap().pattern(), "faux/faux-1");
        let none = parse(&answer(r#"{"models":[],"default":{"model":null,"thinking":"off"}}"#)).unwrap();
        assert!(none.models.is_empty() && none.default.model.is_none());
        assert!(matches!(parse("garbage"), Err(ListError::Failed { .. })));
    }

    #[test]
    fn the_cache_drops_a_list_when_credentials_change() {
        let dir = tempfile::tempdir().unwrap();
        let agent = dir.path().join("agent");
        std::fs::create_dir_all(&agent).unwrap();
        let files = watched(&agent, dir.path());
        let key = |env: u64| Key {
            package: "/pi".into(),
            checkout: dir.path().into(),
            mode: crate::launch::LaunchMode::Host,
            project_trusted: false,
            env,
        };
        let list = ModelList {
            models: Vec::new(),
            default: Defaults {
                model: None,
                thinking: ThinkingLevel::Off,
            },
        };
        let cache = Cache::default();
        cache.put(key(1), &files, &list);
        assert_eq!(cache.get(&key(1), &files), Some(list.clone()));
        // Another environment (a key set there) is another list.
        assert_eq!(cache.get(&key(2), &files), None);
        // A sign-in writes auth.json.
        std::fs::write(agent.join("auth.json"), "{}").unwrap();
        assert_eq!(cache.get(&key(1), &files), None);
    }

    /// The real pi on this machine, when one is installed, with a scratch agent directory whose settings load the faux
    /// extension: its provider, which only an extension registers, is listed and is the default. Skipped where pi or
    /// node isn't on PATH.
    #[tokio::test]
    async fn lists_an_extensions_models_with_the_installed_pi() {
        let path = std::env::var("PATH").unwrap_or_default();
        if !path.split(':').any(|d| Path::new(d).join("pi").is_file()) {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let agent = dir.path().join("agent");
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&agent).unwrap();
        std::fs::create_dir_all(&repo).unwrap();
        // A copy of its own: pi caches a compiled extension by path, and a cold one shows the registration race
        // `models.mjs` waits out.
        let faux = dir.path().join("faux-extension.ts");
        std::fs::copy(
            concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/faux-extension.ts"),
            &faux,
        )
        .unwrap();
        std::fs::write(
            agent.join("settings.json"),
            serde_json::json!({"extensions": [faux], "defaultProvider": "faux", "defaultModel": "faux-1"}).to_string(),
        )
        .unwrap();
        let mut env: crate::launch::Env = std::env::vars().collect();
        env.insert("PI_CODING_AGENT_DIR".into(), agent.to_string_lossy().into_owned());
        env.insert("PI_OFFLINE".into(), "1".into());
        let Ok(package) = providers::package("pi", &env) else {
            return;
        };
        let launch = oneoff::Launch::new(
            &crate::config::DaemonConfig::for_tests(),
            crate::launch::Prepared::Host {
                env: env.clone(),
                origins: Default::default(),
                proxy: None,
            },
            &[],
        );
        let tokens = std::sync::Arc::new(crate::agent::Tokens::default());
        let key = Key {
            package,
            checkout: repo,
            mode: crate::launch::LaunchMode::Host,
            project_trusted: false,
            env: env_digest(&env),
        };
        let list = list(&launch, &tokens, "pi", &key).await.unwrap();
        assert!(
            list.models.iter().any(|m| m.provider == "faux" && m.id == "faux-1"),
            "{list:?}"
        );
        assert_eq!(list.default.model.map(|m| m.pattern()).as_deref(), Some("faux/faux-1"));
    }
}
