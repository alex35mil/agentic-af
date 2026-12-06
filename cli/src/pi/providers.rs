//! Which model a pi model pattern names, and which extension provides it: `providers.mjs`, run with pi's own SDK in the
//! workspace's launch (it runs the user's extension code, so it runs where the workspace's sessions do). A one-off pi
//! run then loads only that extension (`--no-extensions -e <file>`), so an extension provider such as `claude-code`
//! works and nothing else loads.
//!
//! Loading every extension takes seconds, so results are cached per pi installation, checkout, trust decision, and
//! pattern, until a file that decides them changes: pi's settings, packages, extensions, and `models.json` in the agent
//! directory, and the project's `.pi/settings.json` and `.pi/extensions/`.

use std::{
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, SystemTime},
};

use serde::Deserialize;

use crate::launch::oneoff;

const SCRIPT: &str = include_str!("providers.mjs");

/// How long a lookup may take on its own (loading the user's extensions); a caller's deadline ends it sooner.
const TIMEOUT: Duration = Duration::from_secs(60);

/// The model a pattern names, and the extension that provides it (`None`: built into pi, or from `models.json`).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Found {
    /// `provider/id`, with the pattern's `:<thinking>` when it had one: what `pi --model` gets.
    pub model: String,
    pub extension: Option<PathBuf>,
}

/// Why a pattern resolves to no model.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum LookupError {
    /// pi knows no model for the pattern; `message` is pi's.
    #[error("{message}")]
    UnknownModel { pattern: Option<String>, message: String },
    /// No pattern, and pi's settings name no default model.
    #[error("pi has no default model: set one in pi, or a model in [models]")]
    NoDefaultModel,
    /// pi's package folder wasn't found from the `pi` this launch runs.
    #[error("pi's package folder wasn't found from {launcher}")]
    NoPackage { launcher: String },
    /// The lookup itself failed: `message` says how.
    #[error("finding the model's provider failed: {message}")]
    Failed { message: String },
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Reply {
    Found { model: String, extension: Option<PathBuf> },
    UnknownModel { message: String },
    NoDefaultModel,
}

/// What a lookup is for: the same inputs give the same answer while the watched files don't change. The mode is part
/// of it: an extension may load differently in the sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Key {
    pub package: PathBuf,
    pub checkout: PathBuf,
    pub mode: crate::launch::LaunchMode,
    pub project_trusted: bool,
    pub pattern: Option<String>,
}

/// The files whose change can change a lookup: pi's agent directory's settings, models, packages, and extensions, and
/// the project's pi settings and extensions.
pub fn watched(agent_dir: &Path, checkout: &Path) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = ["settings.json", "models.json", "npm", "git", "extensions"]
        .iter()
        .map(|name| agent_dir.join(name))
        .collect();
    files.extend([checkout.join(".pi/settings.json"), checkout.join(".pi/extensions")]);
    files
}

type Stamps = Vec<(PathBuf, Option<SystemTime>)>;

/// One lookup's answer, with the state of its files when it was made.
type Entry = (Key, Stamps, Result<Found, LookupError>);

fn stamps(files: &[PathBuf]) -> Stamps {
    files
        .iter()
        .map(|file| (file.clone(), std::fs::metadata(file).and_then(|m| m.modified()).ok()))
        .collect()
}

/// Lookups, each kept while its watched files are as they were.
#[derive(Debug, Default)]
pub struct Cache {
    entries: Mutex<Vec<Entry>>,
}

impl Cache {
    /// The cached answer for `key`, when its files haven't changed.
    pub fn get(&self, key: &Key, files: &[PathBuf]) -> Option<Result<Found, LookupError>> {
        let now = stamps(files);
        crate::session::lock(&self.entries)
            .iter()
            .find(|(k, seen, _)| k == key && *seen == now)
            .map(|(_, _, answer)| answer.clone())
    }

    /// Keeps `answer` for `key` as of `files`' current state. Only a model's answer or pi's own refusal is kept: a
    /// failed lookup is tried again next time.
    pub fn put(&self, key: Key, files: &[PathBuf], answer: &Result<Found, LookupError>) {
        match answer {
            Ok(_) | Err(LookupError::UnknownModel { .. } | LookupError::NoDefaultModel) => {}
            Err(LookupError::NoPackage { .. } | LookupError::Failed { .. }) => return,
        }
        let mut entries = crate::session::lock(&self.entries);
        entries.retain(|(k, _, _)| *k != key);
        entries.push((key, stamps(files), answer.clone()));
    }
}

/// pi's package folder for the `pi` that `command` runs with `env`'s `PATH`.
pub fn package(command: &str, env: &crate::launch::Env) -> Result<PathBuf, LookupError> {
    let launcher = crate::launch::resolve_program(command, env);
    super::catalog::package_folder(Path::new(&launcher)).ok_or(LookupError::NoPackage { launcher })
}

/// Node for `pi`'s launcher: the one next to it (a bundled one), else `env`'s `PATH`. Never a bare `node`, which the
/// launch would look up in its own `PATH` and could find something else (a test harness, in a test).
pub(super) fn node(command: &str, env: &crate::launch::Env) -> Result<String, LookupError> {
    let launcher = crate::launch::resolve_program(command, env);
    let beside = Path::new(&launcher)
        .parent()
        .map(|d| d.join("node"))
        .filter(|n| n.is_file());
    let node = match beside {
        Some(node) => node.to_string_lossy().into_owned(),
        None => crate::launch::resolve_program("node", env),
    };
    match node.contains('/') {
        true => Ok(node),
        false => Err(LookupError::Failed {
            message: "node isn't on pi's PATH".into(),
        }),
    }
}

/// Runs the lookup in `launch`, in `checkout`, for `key`.
pub async fn lookup(
    launch: &oneoff::Launch,
    tokens: &std::sync::Arc<crate::agent::Tokens>,
    pi_command: &str,
    key: &Key,
) -> Result<Found, LookupError> {
    let failed = |message: String| LookupError::Failed { message };
    let mut argv = vec![
        node(pi_command, launch.env())?,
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
    argv.extend(key.pattern.clone());
    let out = launch
        .run(tokens, argv, &key.checkout, "", TIMEOUT)
        .await
        .map_err(|e| failed(e.to_string()))?;
    if !out.status.success() {
        let stderr = out.stderr.trim();
        let line = stderr.lines().find(|l| l.contains("Error")).unwrap_or(stderr);
        return Err(failed(line.to_string()));
    }
    parse(&out.stdout, key.pattern.as_deref())
}

/// The line before the answer: anything above it is what extensions printed while they loaded.
const MARKER: &str = "__PITON_PROVIDERS__";

fn parse(stdout: &str, pattern: Option<&str>) -> Result<Found, LookupError> {
    let unreadable = |why: String| LookupError::Failed {
        message: format!(
            "unreadable answer ({why}): {}",
            stdout.trim().chars().take(200).collect::<String>()
        ),
    };
    let (_, answer) = stdout
        .rsplit_once(&format!("{MARKER}\n"))
        .ok_or_else(|| unreadable("no answer line".into()))?;
    let reply: Reply = serde_json::from_str(answer.trim()).map_err(|e| unreadable(e.to_string()))?;
    match reply {
        Reply::Found { model, extension } => Ok(Found { model, extension }),
        Reply::UnknownModel { message } => Err(LookupError::UnknownModel {
            pattern: pattern.map(str::to_string),
            message,
        }),
        Reply::NoDefaultModel => Err(LookupError::NoDefaultModel),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_parse() {
        let answer = |json: &str| format!("extension noise\n{MARKER}\n{json}\n");
        assert_eq!(
            parse(
                &answer(r#"{"kind":"found","model":"claude-code/haiku","extension":"/e/index.ts"}"#),
                Some("x")
            ),
            Ok(Found {
                model: "claude-code/haiku".into(),
                extension: Some("/e/index.ts".into())
            })
        );
        assert_eq!(
            parse(
                &answer(r#"{"kind":"found","model":"openai/gpt","extension":null}"#),
                None
            )
            .unwrap()
            .extension,
            None
        );
        assert!(matches!(
            parse(&answer(r#"{"kind":"unknown_model","message":"no"}"#), Some("nope/nope")),
            Err(LookupError::UnknownModel { pattern: Some(p), .. }) if p == "nope/nope"
        ));
        assert_eq!(
            parse(&answer(r#"{"kind":"no_default_model"}"#), None),
            Err(LookupError::NoDefaultModel)
        );
        assert!(matches!(parse("garbage", None), Err(LookupError::Failed { .. })));
    }

    /// The real pi on this machine, when one is installed, with a scratch agent directory whose settings load the faux
    /// extension: the faux provider maps to that file, a built-in model to none, the default model to faux, and an
    /// unknown pattern fails typed. Skipped where pi or node isn't on PATH.
    #[tokio::test]
    async fn looks_up_the_installed_pi() {
        let path = std::env::var("PATH").unwrap_or_default();
        if !path.split(':').any(|d| Path::new(d).join("pi").is_file()) {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let agent = dir.path().join("agent");
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(&agent).unwrap();
        std::fs::create_dir_all(&repo).unwrap();
        let faux =
            std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/faux-extension.ts")).unwrap();
        std::fs::write(
            agent.join("settings.json"),
            serde_json::json!({
                "extensions": [faux],
                "defaultProvider": "faux",
                "defaultModel": "faux-1",
            })
            .to_string(),
        )
        .unwrap();
        let mut env: crate::launch::Env = std::env::vars().collect();
        env.insert("PI_CODING_AGENT_DIR".into(), agent.to_string_lossy().into_owned());
        env.insert("PI_OFFLINE".into(), "1".into());
        let Ok(package) = package("pi", &env) else {
            return;
        };
        let launch = oneoff::Launch::new(
            &crate::config::DaemonConfig::for_tests(),
            crate::launch::Prepared::Host {
                env,
                origins: Default::default(),
                proxy: None,
            },
            &[],
        );
        let tokens = std::sync::Arc::new(crate::agent::Tokens::default());
        let look = |pattern: Option<&str>| Key {
            package: package.clone(),
            checkout: repo.clone(),
            mode: crate::launch::LaunchMode::Host,
            project_trusted: false,
            pattern: pattern.map(str::to_string),
        };
        let found = lookup(&launch, &tokens, "pi", &look(Some("faux/faux-1")))
            .await
            .unwrap();
        assert_eq!(found.model, "faux/faux-1");
        assert_eq!(found.extension.as_deref(), Some(faux.as_path()));
        let default = lookup(&launch, &tokens, "pi", &look(None)).await.unwrap();
        assert_eq!(default, found);
        let builtin = lookup(&launch, &tokens, "pi", &look(Some("openai/gpt-4o")))
            .await
            .unwrap();
        assert_eq!(builtin.extension, None);
        assert!(matches!(
            lookup(&launch, &tokens, "pi", &look(Some("nope/nope"))).await,
            Err(LookupError::UnknownModel { .. })
        ));
    }

    /// A cached answer holds until a watched file changes; a failed lookup isn't kept.
    #[test]
    fn the_cache_follows_its_files() {
        let dir = tempfile::tempdir().unwrap();
        let agent = dir.path().join("agent");
        std::fs::create_dir_all(&agent).unwrap();
        let files = watched(&agent, &dir.path().join("repo"));
        let key = Key {
            package: "/pi".into(),
            checkout: dir.path().join("repo"),
            mode: crate::launch::LaunchMode::Sandbox,
            project_trusted: false,
            pattern: Some("p".into()),
        };
        let cache = Cache::default();
        let found = Ok(Found {
            model: "a/b".into(),
            extension: None,
        });
        cache.put(key.clone(), &files, &found);
        assert_eq!(cache.get(&key, &files), Some(found.clone()));
        let other = Key {
            pattern: Some("q".into()),
            ..key.clone()
        };
        assert_eq!(cache.get(&other, &files), None);
        let host = Key {
            mode: crate::launch::LaunchMode::Host,
            ..key.clone()
        };
        assert_eq!(cache.get(&host, &files), None, "a sandboxed lookup isn't a host one");

        // A new models.json (a provider the user just added) invalidates it.
        std::fs::write(agent.join("models.json"), "{}").unwrap();
        assert_eq!(cache.get(&key, &files), None);
        cache.put(key.clone(), &files, &found);
        assert!(cache.get(&key, &files).is_some());
        // So does a settings change, once its time differs.
        let settings = agent.join("settings.json");
        std::fs::write(&settings, "{}").unwrap();
        assert_eq!(cache.get(&key, &files), None);

        let failed = Err(LookupError::Failed { message: "x".into() });
        cache.put(other.clone(), &files, &failed);
        assert_eq!(cache.get(&other, &files), None);
    }
}
