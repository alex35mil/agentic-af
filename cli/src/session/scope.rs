//! Which account a session's model provider is signed in with, for keeping rate limits apart ([`super::limits`]),
//! decided from where the credential comes from, never from what it is.
//!
//! A [`LimitsScope`] is the provider plus a [`Source`], the first that applies:
//!
//! 1. **fnox supplies the credential:** a proxy rule for the provider's domain names a secret; the source is that
//!    secret's definition as `fnox list --sources` reports it: its name, how it's stored (`provider (op)`), and the
//!    config file that defines it. Proxy rules copied into several files (fnox can't extend arrays) name the one secret
//!    defined once: one scope. fnox's provider-key column (a vault address) isn't read: for a `plain` provider it
//!    holds the value itself.
//! 2. **A credential variable in pi's environment:** its name and where it was set (a mise file, or the daemon's own
//!    environment).
//! 3. **Otherwise the provider's login directory.**
//!
//! Nothing here reads, hashes, or stores a credential's value: the inputs are variable names, where values were set,
//! fnox's secret names, types, and defining files, and paths. When sources can't tell two accounts are one, they stay apart
//! (two scopes, each less fresh); two accounts are never merged on a guess.

use std::path::{Path, PathBuf};

/// A provider whose turns carry rate limits, and where its credential can come from.
struct Provider {
    name: &'static str,
    /// The domain fnox's proxy injects its credential for.
    domain: &'static str,
    /// Variables in pi's environment that hold its credential.
    variables: &'static [&'static str],
    /// Its login directory: the first variable set, else the default under the home folder; `AgentDir` is pi's.
    login: Login,
}

enum Login {
    Dir {
        variables: &'static [&'static str],
        default: &'static str,
    },
    /// pi keeps the login in its agent directory (`PI_CODING_AGENT_DIR`, else `~/.pi/agent`).
    AgentDir,
}

/// The providers the status extension parses limits for. `pi-claude-code` strips `ANTHROPIC_API_KEY` from `claude`
/// and refuses other overrides, so its token variable and its config directory are all that decide its account.
const PROVIDERS: &[Provider] = &[
    Provider {
        name: "claude-code",
        domain: "api.anthropic.com",
        variables: &[crate::launch::CLAUDE_CODE_TOKEN],
        login: Login::Dir {
            variables: &["PI_CLAUDE_CODE_CONFIG_DIR", "CLAUDE_CONFIG_DIR"],
            default: ".claude",
        },
    },
    Provider {
        name: "openai-codex",
        domain: "chatgpt.com",
        variables: &[],
        login: Login::AgentDir,
    },
];

/// Where a credential comes from.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Source {
    /// A fnox secret: its name, how it's stored (`provider (op)`, `default value`), and the file that defines it. An
    /// empty `kind` and `file` when fnox didn't list it.
    Fnox {
        secret: String,
        kind: String,
        file: PathBuf,
    },
    /// A variable of pi's environment, and where it was set.
    Variable { name: String, set_by: SetBy },
    /// The provider's login directory.
    LoginDir { path: PathBuf },
}

/// What set a variable of pi's environment.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SetBy {
    /// The daemon's base environment (the login shell's).
    Daemon,
    /// A file an environment tool reported (`mise env --json-extended`).
    File(PathBuf),
    /// A tool that named no file: the workspace's tool configuration as a whole.
    Workspace(PathBuf),
}

/// One account's limits: the provider and where its credential comes from.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct LimitsScope {
    provider: String,
    source: Source,
}

impl LimitsScope {
    pub fn new(provider: &str, source: Source) -> Self {
        Self {
            provider: provider.to_string(),
            source,
        }
    }

    pub fn provider(&self) -> &str {
        &self.provider
    }

    /// How the Limits widget names it when the provider has more than one: short, and never a credential.
    pub fn label(&self, home: &Path) -> String {
        let short = |path: &Path| match path.strip_prefix(home) {
            Ok(rest) => format!("~/{}", rest.display()),
            Err(_) => path.display().to_string(),
        };
        match &self.source {
            Source::Fnox { secret, file, .. } => match file.as_os_str().is_empty() {
                true => format!("{secret} · fnox"),
                false => format!("{secret} · {}", short(file)),
            },
            Source::Variable { name, set_by } => match set_by {
                SetBy::Daemon => format!("{name} · shell"),
                SetBy::File(file) => format!("{name} · {}", short(file)),
                SetBy::Workspace(dir) => format!("{name} · {}", short(dir)),
            },
            Source::LoginDir { path } => short(path),
        }
    }
}

/// What a launch knows about where its credentials come from.
pub struct Inputs<'a> {
    pub home: &'a Path,
    pub workspace: &'a Path,
    /// pi's environment: only whether a variable is set and its directory values are read.
    pub env: &'a crate::launch::Env,
    /// Where each variable of pi's environment was set.
    pub origins: &'a crate::launch::env::Origins,
    /// The proxy's rules, when the launch goes behind fnox.
    pub rules: &'a [crate::launch::fnox::ProxyRule],
    /// fnox's secret definitions, when the launch goes behind fnox.
    pub secrets: &'a [crate::launch::fnox::SecretDefinition],
}

/// The scope of every provider that reports limits, for a launch.
pub fn scopes(inputs: &Inputs<'_>) -> Vec<LimitsScope> {
    PROVIDERS
        .iter()
        .map(|provider| LimitsScope::new(provider.name, source(provider, inputs)))
        .collect()
}

fn source(provider: &Provider, inputs: &Inputs<'_>) -> Source {
    let from_fnox = inputs
        .rules
        .iter()
        .filter(|rule| rule.domain == provider.domain)
        .find_map(|rule| match &rule.source {
            crate::launch::fnox::RuleSource::Secret { name } => Some(name),
            crate::launch::fnox::RuleSource::Lease { .. } => None,
        })
        .map(|secret| match inputs.secrets.iter().find(|s| &s.name == secret) {
            Some(definition) => definition.source(),
            None => Source::Fnox {
                secret: secret.clone(),
                kind: String::new(),
                file: PathBuf::new(),
            },
        });
    if let Some(source) = from_fnox {
        return source;
    }
    let variable = provider
        .variables
        .iter()
        .find(|name| inputs.env.get(**name).is_some_and(|v| !v.is_empty()));
    if let Some(name) = variable {
        let set_by = match inputs.origins.get(*name) {
            Some(crate::launch::env::Origin::Daemon) | None => SetBy::Daemon,
            Some(crate::launch::env::Origin::Tool { source, .. }) => match source {
                crate::launch::env::ToolSource::File(file) => SetBy::File(file.clone()),
                crate::launch::env::ToolSource::Unknown => SetBy::Workspace(inputs.workspace.to_path_buf()),
            },
        };
        return Source::Variable {
            name: (*name).to_string(),
            set_by,
        };
    }
    let path = match &provider.login {
        Login::Dir { variables, default } => variables
            .iter()
            .find_map(|name| inputs.env.get(*name).filter(|v| !v.is_empty()))
            .map_or_else(
                || inputs.home.join(default),
                |value| crate::launch::sandbox::agent_dir(Some(value), inputs.home, inputs.workspace),
            ),
        Login::AgentDir => crate::launch::sandbox::agent_dir(
            inputs
                .env
                .get("PI_CODING_AGENT_DIR")
                .filter(|v| !v.is_empty())
                .map(String::as_str),
            inputs.home,
            inputs.workspace,
        ),
    };
    Source::LoginDir { path }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::launch::{
        env::{EnvTool, Origin, Origins, ToolSource},
        fnox::{ProxyRule, RuleSource, SecretDefinition},
    };

    const SENTINEL: &str = "sk-ant-SENTINEL-never-in-a-scope";

    fn env(vars: &[(&str, &str)]) -> crate::launch::Env {
        vars.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    fn claude(inputs: &Inputs<'_>) -> LimitsScope {
        scopes(inputs)
            .into_iter()
            .find(|s| s.provider() == "claude-code")
            .unwrap()
    }

    fn rule(secret: &str) -> ProxyRule {
        ProxyRule {
            source: RuleSource::Secret { name: secret.into() },
            domain: "api.anthropic.com".into(),
            variable: "CLAUDE_CODE_OAUTH_TOKEN".into(),
        }
    }

    fn defined(name: &str, file: &str) -> SecretDefinition {
        SecretDefinition {
            name: name.into(),
            kind: "provider (op)".into(),
            file: file.into(),
        }
    }

    /// Proxy rules copied into another file (fnox can't extend arrays) still name the one secret, defined once: one
    /// scope. A secret defined in another file is another.
    #[test]
    fn fnox_secrets_scope_by_their_definition() {
        let home = Path::new("/h");
        let none = Origins::default();
        let personal = [defined("CLAUDE_CODE_OAUTH_TOKEN", "/h/.config/fnox/config.toml")];
        let at = |workspace: &str, secrets: &[SecretDefinition]| {
            claude(&Inputs {
                home,
                workspace: Path::new(workspace),
                env: &env(&[("CLAUDE_CODE_OAUTH_TOKEN", "fnox-placeholder")]),
                origins: &none,
                rules: &[rule("CLAUDE_CODE_OAUTH_TOKEN")],
                secrets,
            })
        };
        assert_eq!(at("/p/personal", &personal), at("/p/work/team-reports", &personal));
        let work = [defined("CLAUDE_CODE_OAUTH_TOKEN", "/p/work/fnox.toml")];
        assert_ne!(at("/p/personal", &personal), at("/p/work", &work));
        assert_eq!(
            at("/p/personal", &personal).label(home),
            "CLAUDE_CODE_OAUTH_TOKEN · ~/.config/fnox/config.toml"
        );
    }

    /// Behind fnox pi's variable holds a placeholder, and the scope never takes a value, whatever the variable holds.
    #[test]
    fn a_fnox_scope_never_holds_a_value() {
        let scope = claude(&Inputs {
            home: Path::new("/h"),
            workspace: Path::new("/p"),
            env: &env(&[("CLAUDE_CODE_OAUTH_TOKEN", SENTINEL)]),
            origins: &Origins::default(),
            rules: &[rule("CLAUDE_CODE_OAUTH_TOKEN")],
            secrets: &[defined("CLAUDE_CODE_OAUTH_TOKEN", "/p/fnox.toml")],
        });
        assert!(!format!("{scope:?}{}", scope.label(Path::new("/h"))).contains("SENTINEL"));
    }

    /// Without fnox: the variable's name and the file that set it; the value never reaches the scope.
    #[test]
    fn a_variable_scopes_by_where_it_was_set() {
        let mut origins = Origins::default();
        let from = |file: &str| Origin::Tool {
            tool: EnvTool::Mise,
            source: ToolSource::File(file.into()),
        };
        let scope_with = |origins: &Origins| {
            claude(&Inputs {
                home: Path::new("/h"),
                workspace: Path::new("/p/app"),
                env: &env(&[("CLAUDE_CODE_OAUTH_TOKEN", SENTINEL)]),
                origins,
                rules: &[],
                secrets: &[],
            })
        };
        let shell = scope_with(&origins);
        origins.insert("CLAUDE_CODE_OAUTH_TOKEN".into(), from("/p/work/mise.toml"));
        let work = scope_with(&origins);
        origins.insert("CLAUDE_CODE_OAUTH_TOKEN".into(), from("/p/other/mise.toml"));
        let other = scope_with(&origins);
        assert_ne!(shell, work);
        assert_ne!(
            work, other,
            "two files: two scopes, even if the token is the same (never merged on a guess)"
        );
        for scope in [&shell, &work, &other] {
            assert!(!format!("{scope:?}{}", scope.label(Path::new("/h"))).contains("SENTINEL"));
        }
        assert_eq!(shell.label(Path::new("/h")), "CLAUDE_CODE_OAUTH_TOKEN · shell");
    }

    /// Without fnox or a token: the login directory, the provider's own variable first; Codex's is pi's agent folder.
    #[test]
    fn otherwise_the_login_directory() {
        let none = Origins::default();
        let at = |vars: &[(&str, &str)]| {
            scopes(&Inputs {
                home: Path::new("/h"),
                workspace: Path::new("/p/app"),
                env: &env(vars),
                origins: &none,
                rules: &[],
                secrets: &[],
            })
        };
        let default = at(&[]);
        assert_eq!(
            default[0].source,
            Source::LoginDir {
                path: "/h/.claude".into()
            }
        );
        assert_eq!(
            default[1].source,
            Source::LoginDir {
                path: "/h/.pi/agent".into()
            }
        );
        let work = at(&[
            ("PI_CODING_AGENT_DIR", "/p/work/.config/pi/agent"),
            ("PI_CLAUDE_CODE_CONFIG_DIR", "/p/work/.config/claude"),
            ("CLAUDE_CONFIG_DIR", "/ignored"),
        ]);
        assert_eq!(
            work[0].source,
            Source::LoginDir {
                path: "/p/work/.config/claude".into()
            }
        );
        assert_eq!(
            work[1].source,
            Source::LoginDir {
                path: "/p/work/.config/pi/agent".into()
            }
        );
        assert_eq!(work[0].label(Path::new("/h")), "/p/work/.config/claude");
        assert_eq!(default[0].label(Path::new("/h")), "~/.claude");
    }
}
