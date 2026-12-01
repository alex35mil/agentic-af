//! Launching pi behind fnox's credential proxy (experimental): `fnox --non-interactive proxy run --no-sandbox -- <the
//! usual command>`. pi's environment holds placeholders; fnox, outside the sandbox, puts the real secrets into the
//! requests its rules allow.
//!
//! - fnox finds its own config files (the global one, the workspace and its parents). A workspace uses the proxy when
//!   one of them has a `[proxy]` table; otherwise its launches run without it, as if fnox were off.
//! - `fnox proxy rules` validates the config without resolving secrets: a broken config refuses the launch.
//! - A sandboxed launch closes every file fnox loads (`fnox config-files`) to writes, at its real path, with each folder
//!   on that path fixed in place (`launch/sandbox/resolve.rs`): an agent that changed one could redirect secrets.
//! - A sandboxed launch is refused when the sandbox could read the keychain (where the credentials of fnox's secret
//!   sources live): an agent could run `fnox get` itself.
//! - A secret fnox can't resolve doesn't stop the launch (fnox starts pi anyway and refuses the requests that need it):
//!   [`StartupLog`] reads fnox's warnings into the session's notice.
//!
//! fnox's messages read here aren't a documented interface; the tests pin the forms fnox 1.48 prints.

use std::path::{Path, PathBuf};

use tokio::process::Command;

use super::{
    Env,
    sandbox::{Access, Policy, Provenance, Source},
};
use crate::{agent::canonical_target, integrations::Program};

/// What fnox prints when no config with a `[proxy]` table applies to the folder.
const NO_PROXY_TABLE: &str = "No [proxy] configuration found";

/// A launch behind the proxy: fnox's command, the config files it loads for this workspace, and the environment it
/// runs with (the daemon's base environment: what those files were found with).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Proxy {
    pub program: Program,
    pub files: Vec<PathBuf>,
    pub env: Env,
    /// The proxy's rules (`fnox proxy rules`): each sets a placeholder variable in pi's environment.
    pub rules: Vec<ProxyRule>,
}

/// One `[[proxy.rules]]` entry: what fnox puts in the requests to `domain`, and the variable that holds its placeholder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProxyRule {
    pub source: RuleSource,
    /// The TLS server name, or a `*.` pattern.
    pub domain: String,
    pub variable: String,
}

/// Where a rule's value comes from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RuleSource {
    /// A secret of the active profile: `fnox get <name>` resolves it.
    Secret { name: String },
    /// A lease fnox mints when a request needs it; nothing outside the proxy can read its value.
    Lease { name: String },
}

impl Proxy {
    /// The variables fnox sets to a placeholder in pi's environment, each once.
    pub fn variables(&self) -> impl Iterator<Item = &str> {
        let mut seen: Vec<&str> = Vec::new();
        self.rules.iter().filter_map(move |rule| {
            let var = rule.variable.as_str();
            match seen.contains(&var) {
                true => None,
                false => {
                    seen.push(var);
                    Some(var)
                }
            }
        })
    }

    /// The value of `secret`, as fnox resolves it in `workspace` with the environment its checks ran with:
    /// `fnox --non-interactive get <secret>`. An unresolved secret is an error with fnox's message, never an empty
    /// value.
    pub async fn get(&self, secret: &str, workspace: &Path) -> Result<String, FnoxError> {
        let out = Command::new(&self.program.program)
            .args(&self.program.args)
            .args(["--non-interactive", "--if-missing", "error", "get", secret])
            .current_dir(workspace)
            .env_clear()
            .envs(&self.env)
            .stdin(std::process::Stdio::null())
            .kill_on_drop(true)
            .output()
            .await
            .map_err(FnoxError::Spawn)?;
        let value = String::from_utf8_lossy(&out.stdout)
            .trim_end_matches(['\r', '\n'])
            .to_string();
        match (out.status.success(), value.is_empty()) {
            (true, false) => Ok(value),
            (true, true) | (false, _) => Err(FnoxError::Get {
                secret: secret.to_string(),
                message: first_error(&strip_ansi(&String::from_utf8_lossy(&out.stderr))),
            }),
        }
    }
}

/// The line of fnox's error report that says what went wrong: the first `×` line, else the first non-empty one.
fn first_error(stderr: &str) -> String {
    let lines: Vec<&str> = stderr.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    lines
        .iter()
        .find_map(|l| l.strip_prefix('×').map(str::trim))
        .or(lines.first().copied())
        .unwrap_or("it printed nothing")
        .to_string()
}

impl Proxy {
    /// The command line that starts `argv` behind the proxy. `--no-sandbox`: Piton's sandbox applies (sandboxes don't
    /// nest), whatever `[proxy] sandbox` says. `argv` starts with this binary (`sandbox-exec` or `launch-exec`), which
    /// takes pi's environment from the handoff.
    pub fn wrap(&self, argv: Vec<String>) -> Vec<String> {
        let mut out = vec![self.program.program.clone()];
        out.extend(self.program.args.iter().cloned());
        out.extend(["--non-interactive", "proxy", "run", "--no-sandbox", "--"].map(String::from));
        out.extend(argv);
        out
    }

    /// fnox's environment for starting pi with `pi_env`: the base environment fnox's checks ran with, plus `extra`
    /// (the sandbox policy) and the handoff carrying `pi_env`. The workspace's environment never reaches fnox itself.
    pub fn environment(&self, pi_env: &Env, extra: &Env) -> Result<Env, serde_json::Error> {
        let mut env = self.env.clone();
        env.extend(extra.iter().map(|(k, v)| (k.clone(), v.clone())));
        // Measured against everything fnox starts with, so only fnox's own changes carry over to pi.
        let handoff = super::handoff::encode(pi_env, &env)?;
        env.insert(super::handoff::HANDOFF_ENV.into(), handoff);
        Ok(env)
    }

    /// Refuses a sandboxed launch whose sandbox could read the keychain. The files fnox loads are closed by the policy
    /// itself, so this never refuses one.
    pub fn check_sandbox(&self, policy: &Policy, home: &Path) -> Result<(), FnoxError> {
        let keychains = canonical_target(&home.join("Library/Keychains"));
        let read = policy.decide(&keychains, Access::Read);
        if policy.keychain || read.allowed {
            // A `"read"` entry inside the keychains folder reopens the services without deciding the folder itself.
            let opened_by = match read.source {
                Source::Preset { preset, from } => KeychainOpener::Preset { preset, from },
                Source::Config { from, .. } => KeychainOpener::Read { from: Some(from) },
                Source::Workspace
                | Source::BuiltIn { .. }
                | Source::NonoGroup { .. }
                | Source::Piton { .. }
                | Source::FnoxConfig
                | Source::AgentDir => KeychainOpener::Read { from: None },
            };
            return Err(FnoxError::Keychain { opened_by });
        }
        Ok(())
    }
}

/// What opened the keychain to a sandbox fnox refuses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KeychainOpener {
    /// A preset's keychain login (`pi-claude-code` with `login = "keychain"`).
    Preset { preset: String, from: Provenance },
    /// A `[sandbox.filesystem]` `"read"` entry covering `~/Library/Keychains` or inside it, and where it came from when
    /// it decides the folder itself.
    Read { from: Option<Provenance> },
}

impl std::fmt::Display for KeychainOpener {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            KeychainOpener::Preset { preset, from } => write!(
                f,
                "the {preset} preset's `login = \"keychain\"` ({from}); sign `claude` in with a setup token instead: \
                 remove the login option, or set `login = \"token\"`"
            ),
            KeychainOpener::Read { from } => {
                let from = from.as_ref().map(|from| format!(" ({from})")).unwrap_or_default();
                write!(
                    f,
                    "a `\"read\"` entry for ~/Library/Keychains{from}; remove the `\"read\"` entries in \
                     [sandbox.filesystem] for ~/Library/Keychains, any folder containing it, and anything inside it \
                     (`piton config check` lists the files)"
                )
            }
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum FnoxError {
    #[error("can't run fnox: {0}")]
    Spawn(std::io::Error),
    #[error("fnox's configuration for {workspace} is invalid: {message}")]
    Config { workspace: PathBuf, message: String },
    #[error("the sandbox can read your keychain, where fnox's secret-source credentials live, because of {opened_by}")]
    Keychain { opened_by: KeychainOpener },
    #[error("fnox couldn't resolve {secret}: {message}")]
    Get { secret: String, message: String },
}

/// Whether `workspace`'s launches go behind the proxy: `None` when no `[proxy]` applies there. `env` is the daemon's
/// base environment, so a workspace's environment can't change which config fnox reads.
pub async fn prepare(program: &Program, env: &Env, workspace: &Path) -> Result<Option<Proxy>, FnoxError> {
    let run = |args: &'static [&'static str]| {
        Command::new(&program.program)
            .args(&program.args)
            .args(args)
            .current_dir(workspace)
            .env_clear()
            .envs(env)
            .stdin(std::process::Stdio::null())
            .output()
    };
    let rules = run(&["proxy", "rules"]).await.map_err(FnoxError::Spawn)?;
    if !rules.status.success() {
        let message = strip_ansi(&String::from_utf8_lossy(&rules.stderr)).trim().to_string();
        if message.contains(NO_PROXY_TABLE) {
            return Ok(None);
        }
        return Err(FnoxError::Config {
            workspace: workspace.to_path_buf(),
            message,
        });
    }
    let listed = run(&["config-files"]).await.map_err(FnoxError::Spawn)?;
    if !listed.status.success() {
        return Err(FnoxError::Config {
            workspace: workspace.to_path_buf(),
            message: strip_ansi(&String::from_utf8_lossy(&listed.stderr)).trim().to_string(),
        });
    }
    let files = String::from_utf8_lossy(&listed.stdout)
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(PathBuf::from)
        .collect();
    Ok(Some(Proxy {
        program: program.clone(),
        files,
        env: env.clone(),
        rules: parse_rules(&strip_ansi(&String::from_utf8_lossy(&rules.stdout))),
    }))
}

/// The rules `fnox proxy rules` prints (fnox 1.48 to 1.50), one line each after the `egress:` and `audit:` lines:
/// `<secret> -> https://<domain> methods=.. paths=.. header=.. env=<VAR>`, a lease as `lease:<name> -> ..`. A rule's
/// `env` can rename the variable, so the secret is read from the line, never taken from the variable's name. A line
/// of another form is skipped.
fn parse_rules(output: &str) -> Vec<ProxyRule> {
    output
        .lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            let source = words.next()?;
            if words.next()? != "->" {
                return None;
            }
            let target = words.next()?;
            let domain = target.strip_prefix("https://").unwrap_or(target).trim_end_matches('/');
            let variable = words.find_map(|word| word.strip_prefix("env="))?;
            if domain.is_empty() || variable.is_empty() {
                return None;
            }
            let source = match source.strip_prefix("lease:") {
                Some(name) => RuleSource::Lease { name: name.into() },
                None => RuleSource::Secret { name: source.into() },
            };
            Some(ProxyRule {
                source,
                domain: domain.to_string(),
                variable: variable.to_string(),
            })
        })
        .collect()
}

/// pi's environment behind the proxy: `FNOX_*` variables only as the daemon's base environment has them, so a
/// repository's `mise.toml` can't pick fnox's profile or config.
pub fn strip_workspace_variables(env: &mut Env, base: &Env) {
    env.retain(|key, _| !key.starts_with("FNOX_"));
    env.extend(
        base.iter()
            .filter(|(key, _)| key.starts_with("FNOX_"))
            .map(|(k, v)| (k.clone(), v.clone())),
    );
}

/// A secret a proxy rule names that fnox couldn't resolve when it started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unresolved {
    pub secret: String,
    /// fnox's reason, when it printed one.
    pub reason: Option<String>,
}

/// fnox's startup warnings, read from the session's stderr line by line. Reasons come before the line naming the
/// secret as unset:
///
/// ```text
/// WARN fnox_core::secret_resolver: Error resolving secret 'BAD': Provider 'nope' not configured in profile 'default'
/// Warning: Secret 'MISSING' not found and no default provided
/// WARN fnox::commands::proxy: fnox proxy: 'MISSING' is not set; requests that need it are refused until it is (...)
/// ```
#[derive(Debug, Default)]
pub struct StartupLog {
    reasons: Vec<(String, String)>,
    pub unresolved: Vec<Unresolved>,
}

impl StartupLog {
    /// Reads one stderr line; true when it named another unresolved secret.
    pub fn read(&mut self, line: &str) -> bool {
        let line = strip_ansi(line);
        if let Some((secret, reason)) = after(&line, "Error resolving secret '").and_then(|r| r.split_once("': ")) {
            self.reasons.push((secret.to_string(), reason.trim().to_string()));
            return false;
        }
        if let Some((secret, reason)) = after(&line, "Warning: Secret '").and_then(|r| r.split_once("' ")) {
            self.reasons.push((secret.to_string(), reason.trim().to_string()));
            return false;
        }
        let Some(secret) = after(&line, "fnox proxy: '")
            .and_then(|r| r.split_once("' is not set;"))
            .map(|(secret, _)| secret.to_string())
        else {
            return false;
        };
        if self.unresolved.iter().any(|u| u.secret == secret) {
            return false;
        }
        let reason = self
            .reasons
            .iter()
            .rev()
            .find(|(name, _)| *name == secret)
            .map(|(_, reason)| shorten(reason));
        self.unresolved.push(Unresolved { secret, reason });
        true
    }

    /// The conversation's notice: which secrets are missing and what that means.
    pub fn notice(&self) -> Option<String> {
        if self.unresolved.is_empty() {
            return None;
        }
        let list = self
            .unresolved
            .iter()
            .map(|u| match &u.reason {
                Some(reason) => format!("{} ({reason})", u.secret),
                None => u.secret.clone(),
            })
            .collect::<Vec<_>>()
            .join("; ");
        Some(format!(
            "fnox couldn't read these secrets when this session started: {list}. Requests that need them are refused \
             until fnox can read them."
        ))
    }

    /// The status line entry: short, for an editor's status area.
    pub fn status(&self) -> Option<String> {
        match self.unresolved.len() {
            0 => None,
            1 => Some("fnox: 1 secret unavailable".into()),
            n => Some(format!("fnox: {n} secrets unavailable")),
        }
    }
}

fn after<'a>(line: &'a str, marker: &str) -> Option<&'a str> {
    line.find(marker).map(|at| &line[at + marker.len()..])
}

fn shorten(reason: &str) -> String {
    const MAX: usize = 200;
    match reason.char_indices().nth(MAX) {
        Some((at, _)) => format!("{}…", &reason[..at]),
        None => reason.to_string(),
    }
}

/// Text without terminal color codes: fnox colors its log lines even when stderr isn't a terminal.
fn strip_ansi(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' && chars.peek() == Some(&'[') {
            chars.next();
            for c in chars.by_ref() {
                if c.is_ascii_alphabetic() {
                    break;
                }
            }
            continue;
        }
        out.push(c);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::launch::sandbox::{Rule, Source, Target};

    /// fnox 1.48's startup output with a missing secret and a provider error, colors included.
    #[test]
    fn reads_fnox_startup_warnings() {
        let mut log = StartupLog::default();
        let lines = [
            "\u{1b}[2m2026-11-18T18:45:38.441779Z\u{1b}[0m \u{1b}[33m WARN\u{1b}[0m \u{1b}[2mfnox_core::secret_resolver\u{1b}[0m\u{1b}[2m:\u{1b}[0m Error resolving secret 'BAD': Provider 'nope' not configured in profile 'default'",
            "  (provider not defined in any config file)",
            "Warning: Secret 'MISSING_ONE' not found and no default provided",
            "\u{1b}[2m2026-11-18T18:45:38.442312Z\u{1b}[0m \u{1b}[33m WARN\u{1b}[0m \u{1b}[2mfnox::commands::proxy\u{1b}[0m\u{1b}[2m:\u{1b}[0m fnox proxy: 'MISSING_ONE' is not set; requests that need it are refused until it is (for example, run `fnox set MISSING_ONE`)",
            "2026-11-18T18:45:38.442321Z  WARN fnox::commands::proxy: fnox proxy: 'BAD' is not set; requests that need it are refused until it is (for example, run `fnox set BAD`)",
            "2026-11-18T18:45:38.550131Z  WARN fnox::commands::proxy: fnox proxy is not sandboxing the command; same-user code may bypass the proxy (see --sandbox)",
            "proxied request method=POST domain=\"api.example.com\" path=/ injected=[]",
        ];
        let named: Vec<bool> = lines.iter().map(|l| log.read(l)).collect();
        assert_eq!(named, [false, false, false, true, true, false, false]);
        assert_eq!(
            log.unresolved,
            [
                Unresolved {
                    secret: "MISSING_ONE".into(),
                    reason: Some("not found and no default provided".into()),
                },
                Unresolved {
                    secret: "BAD".into(),
                    reason: Some("Provider 'nope' not configured in profile 'default'".into()),
                },
            ]
        );
        assert!(!log.read(lines[4]), "a repeated warning isn't new");
        assert_eq!(log.status().as_deref(), Some("fnox: 2 secrets unavailable"));
        let notice = log.notice().unwrap();
        assert!(
            notice.contains("MISSING_ONE (not found and no default provided); BAD (Provider"),
            "{notice}"
        );
        assert_eq!(StartupLog::default().notice(), None);
    }

    #[test]
    fn wraps_the_command() {
        let proxy = Proxy {
            program: Program {
                program: "/bin/fnox".into(),
                args: vec!["-P".into(), "agent".into()],
            },
            files: vec![],
            env: Env::new(),
            rules: vec![],
        };
        assert_eq!(
            proxy.wrap(vec!["pi".into(), "--mode".into(), "rpc".into()]),
            [
                "/bin/fnox",
                "-P",
                "agent",
                "--non-interactive",
                "proxy",
                "run",
                "--no-sandbox",
                "--",
                "pi",
                "--mode",
                "rpc"
            ]
        );
    }

    /// `fnox proxy rules` as fnox 1.50 prints it (captured): a secret rule, one whose `env` renames the variable, and
    /// a lease rule. Each rule's source, domain, and placeholder variable are read; the variables are listed once.
    #[test]
    fn reads_the_rules() {
        let output = "egress: Strict\naudit: true\n\
            CLAUDE_CODE_OAUTH_TOKEN -> https://api.anthropic.com methods=* paths=* header=authorization env=CLAUDE_CODE_OAUTH_TOKEN\n\
            A -> https://api.example.com methods=* paths=* header=authorization env=B\n\
            GH -> https://api.githubcopilot.com methods=* paths=* header=authorization env=GITHUB_PERSONAL_ACCESS_TOKEN\n\
            GH -> https://api.github.com methods=* paths=* header=authorization env=GITHUB_PERSONAL_ACCESS_TOKEN\n\
            lease:forge -> https://forge.example.com methods=* paths=* header=private-token env=GITLAB_TOKEN credential=GITLAB_TOKEN\n";
        let rules = parse_rules(output);
        let secret = |name: &str| RuleSource::Secret { name: name.into() };
        let rule = |source: RuleSource, domain: &str, variable: &str| ProxyRule {
            source,
            domain: domain.into(),
            variable: variable.into(),
        };
        assert_eq!(
            rules,
            [
                rule(
                    secret("CLAUDE_CODE_OAUTH_TOKEN"),
                    "api.anthropic.com",
                    "CLAUDE_CODE_OAUTH_TOKEN"
                ),
                rule(secret("A"), "api.example.com", "B"),
                rule(secret("GH"), "api.githubcopilot.com", "GITHUB_PERSONAL_ACCESS_TOKEN"),
                rule(secret("GH"), "api.github.com", "GITHUB_PERSONAL_ACCESS_TOKEN"),
                rule(
                    RuleSource::Lease { name: "forge".into() },
                    "forge.example.com",
                    "GITLAB_TOKEN"
                ),
            ]
        );
        let proxy = Proxy {
            program: Program {
                program: "fnox".into(),
                args: vec![],
            },
            files: vec![],
            env: Env::new(),
            rules,
        };
        assert_eq!(
            proxy.variables().collect::<Vec<_>>(),
            [
                "CLAUDE_CODE_OAUTH_TOKEN",
                "B",
                "GITHUB_PERSONAL_ACCESS_TOKEN",
                "GITLAB_TOKEN"
            ]
        );
        assert!(parse_rules("egress: Permissive\naudit: true\n").is_empty());
    }

    #[test]
    fn reports_fnox_s_own_error_line() {
        let stderr = "Error: fnox::secret::not_found (https://fnox.jdx.dev)\n\n  \u{d7} Secret 'X' not found in profile 'default'\n  help: ...\n";
        assert_eq!(first_error(stderr), "Secret 'X' not found in profile 'default'");
        assert_eq!(first_error("boom\n"), "boom");
        assert_eq!(first_error(""), "it printed nothing");
    }

    #[test]
    fn workspace_fnox_variables_are_replaced_by_the_base_ones() {
        let base: Env = [("FNOX_PROFILE".to_string(), "agent".to_string())].into();
        let mut env: Env = [
            ("FNOX_PROFILE".to_string(), "repo".to_string()),
            ("FNOX_CONFIG".to_string(), "/repo/fnox.toml".to_string()),
            ("PATH".to_string(), "/bin".to_string()),
        ]
        .into();
        strip_workspace_variables(&mut env, &base);
        assert_eq!(
            env,
            [
                ("FNOX_PROFILE".to_string(), "agent".to_string()),
                ("PATH".to_string(), "/bin".to_string())
            ]
            .into()
        );
    }

    fn policy(rules: Vec<Rule>, keychain: bool) -> Policy {
        Policy {
            rules,
            keychain,
            services: crate::launch::sandbox::Services::Every {
                source: crate::launch::sandbox::Source::Workspace,
            },
            apps: crate::launch::sandbox::Apps::Closed,
            network: crate::launch::sandbox::Network::Open {
                source: crate::launch::sandbox::Source::Workspace,
            },
            listen: crate::launch::sandbox::Listen::Closed,
            tag: String::new(),
            lifts: Default::default(),
        }
    }

    fn allow(access: Access, path: &str) -> Rule {
        Rule {
            effect: crate::launch::sandbox::Effect::Allow,
            access: vec![access],
            target: Target::Subpath { path: path.into() },
            source: Source::Workspace,
        }
    }

    #[test]
    fn refuses_a_sandbox_that_can_read_the_keychain() {
        let proxy = Proxy {
            program: Program {
                program: "fnox".into(),
                args: vec![],
            },
            files: vec!["/w/shared/secrets.toml".into(), "/h/.config/fnox/config.toml".into()],
            env: Env::new(),
            rules: vec![],
        };
        let home = Path::new("/h");
        // Reads are open by default; deny the keychain as the built-in policy does.
        let closed_keychain = Rule {
            effect: crate::launch::sandbox::Effect::Deny,
            access: vec![Access::Read],
            target: Target::Subpath {
                path: "/h/Library/Keychains".into(),
            },
            source: Source::Workspace,
        };
        let ok = policy(vec![allow(Access::Write, "/w/src"), closed_keychain.clone()], false);
        assert!(proxy.check_sandbox(&ok, home).is_ok());
        // A writable fnox file isn't refused: the launch's policy closes it (`launch/sandbox/resolve.rs`).
        let writable = policy(vec![allow(Access::Write, "/w"), closed_keychain.clone()], false);
        assert!(proxy.check_sandbox(&writable, home).is_ok());
        let exposed = policy(
            vec![closed_keychain.clone(), allow(Access::Read, "/h/Library/Keychains")],
            false,
        );
        assert!(matches!(
            proxy.check_sandbox(&exposed, home),
            Err(FnoxError::Keychain {
                opened_by: KeychainOpener::Read { from: None }
            })
        ));
        let services = policy(vec![closed_keychain.clone()], true);
        assert!(matches!(
            proxy.check_sandbox(&services, home),
            Err(FnoxError::Keychain { .. })
        ));
        // The rule that opened it is named: the preset's keychain login, with the file that set it.
        let preset_login = Rule {
            source: Source::Preset {
                preset: "pi-claude-code".into(),
                from: Provenance::File {
                    path: "/h/.config/piton/config.local.toml".into(),
                },
            },
            ..allow(Access::Read, "/h/Library/Keychains")
        };
        let by_preset = policy(vec![closed_keychain, preset_login], true);
        let refusal = proxy.check_sandbox(&by_preset, home).unwrap_err();
        assert!(matches!(
            &refusal,
            FnoxError::Keychain { opened_by: KeychainOpener::Preset { preset, .. } } if preset == "pi-claude-code"
        ));
        let message = refusal.to_string();
        assert!(
            message.contains("login = \"keychain\"") && message.contains("config.local.toml"),
            "{message}"
        );
    }
}
