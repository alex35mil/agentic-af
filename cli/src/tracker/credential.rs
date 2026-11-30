//! The tracker's credential: the variable its MCP registration authorizes with (`Authorization: Bearer ${VAR}`, as the
//! pi package and the Neovim queue read it), and that variable's value as a session in the workspace would send it:
//!
//! - behind fnox, when a `[[proxy.rules]]` secret rule for the tracker's API host fills the variable, the secret's
//!   value from `fnox get`, run as the launch runs fnox (the daemon's base environment, in the workspace);
//! - otherwise, the variable from the environment a sandboxed session gets there (the login shell's and the
//!   workspace's mise environment).
//!
//! A variable that only holds a placeholder for the API (rules for other hosts, or a lease) is an error naming the rule
//! that's missing: the daemon can't send a placeholder.

use crate::{
    config::{GrantFilter, ResolvedMcp},
    launch::{
        self, LaunchMode, Prepared,
        fnox::{FnoxError, ProxyRule, RuleSource},
    },
};

/// A credential's value. Never printed: `Debug` shows only its length.
pub struct Secret(String);

impl Secret {
    pub fn expose(&self) -> &str {
        &self.0
    }

    #[cfg(test)]
    pub fn for_tests(value: &str) -> Self {
        Secret(value.into())
    }
}

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Secret({} bytes)", self.0.len())
    }
}

#[derive(Debug, thiserror::Error)]
pub enum CredentialError {
    #[error("the tracker's MCP server {server:?} isn't registered in the workspace's mcp.json files")]
    NotRegistered { server: String },
    #[error(
        "the tracker's MCP server {server:?} has no `Authorization: Bearer ${{VAR}}` header naming the variable that \
         holds its token"
    )]
    NoVariable { server: String },
    #[error(
        "{variable} holds a placeholder for fnox's proxy, but no [[proxy.rules]] secret rule sends it to {host}; add \
         one (secret = the secret, domain = {host:?}, env = {variable:?}) so the tracker can be read"
    )]
    NoRuleForHost { variable: String, host: String },
    #[error("{variable} isn't set in the environment of a session in {workspace}")]
    Missing { variable: String, workspace: String },
    #[error(transparent)]
    Fnox(#[from] FnoxError),
    #[error(transparent)]
    Launch(#[from] launch::LaunchError),
    #[error(transparent)]
    Integration(#[from] crate::integrations::Unavailable),
}

/// How the variable's value is found, decided from the proxy's rules.
#[derive(Debug, PartialEq, Eq)]
enum Source<'a> {
    /// A secret rule for the API host fills it: fnox resolves that secret.
    Fnox { secret: &'a str },
    /// Rules fill it, but none sends a secret to the API host: only a placeholder.
    PlaceholderOnly,
    /// No rule fills it: the session's environment holds the value.
    Environment,
}

/// The variable `server`'s registration authorizes with.
pub fn variable(servers: &ResolvedMcp, server: &str) -> Result<String, CredentialError> {
    let registration = servers
        .servers
        .iter()
        .find(|s| s.name == server)
        .ok_or_else(|| CredentialError::NotRegistered { server: server.into() })?;
    let authorization = registration
        .config
        .get("headers")
        .and_then(|h| h.get("Authorization"))
        .and_then(serde_json::Value::as_str);
    authorization
        .and_then(|a| a.strip_prefix("Bearer ${"))
        .and_then(|a| a.strip_suffix('}'))
        .filter(|var| {
            let mut chars = var.chars();
            chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
                && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
        })
        .map(str::to_string)
        .ok_or_else(|| CredentialError::NoVariable { server: server.into() })
}

/// Whether a rule's domain (exact, or `*.` and one label) covers `host`.
fn covers(domain: &str, host: &str) -> bool {
    match domain.strip_prefix("*.") {
        Some(rest) => host
            .split_once('.')
            .is_some_and(|(label, tail)| !label.is_empty() && tail.eq_ignore_ascii_case(rest)),
        None => domain.eq_ignore_ascii_case(host),
    }
}

fn source<'a>(rules: &'a [ProxyRule], variable: &str, host: &str) -> Source<'a> {
    let mut placeholder = false;
    for rule in rules.iter().filter(|r| r.variable == variable) {
        placeholder = true;
        match &rule.source {
            RuleSource::Secret { name } if covers(&rule.domain, host) => return Source::Fnox { secret: name },
            RuleSource::Secret { .. } | RuleSource::Lease { .. } => {}
        }
    }
    match placeholder {
        true => Source::PlaceholderOnly,
        false => Source::Environment,
    }
}

/// The value of the credential `server`'s registration names, for requests to `host`, as a session in `workspace`
/// would send it.
pub async fn resolve(
    context: &super::Context<'_>,
    workspace: &crate::project::Workspace,
    filter: &GrantFilter,
    servers: &ResolvedMcp,
    server: &str,
    host: &str,
) -> Result<Secret, CredentialError> {
    let variable = variable(servers, server)?;
    launch::check_workspace_links(&workspace.path)?;
    // fnox's rules first (milliseconds): a rule that supplies the variable needs no environment preparation.
    let proxy = match context.integrations.fnox.optional()? {
        Some(program) => launch::fnox::prepare(program, context.base_env, &workspace.path).await?,
        None => None,
    };
    let rules = proxy.as_ref().map_or(&[][..], |p| p.rules.as_slice());
    match (source(rules, &variable, host), &proxy) {
        (Source::Fnox { secret }, Some(proxy)) => Ok(Secret(proxy.get(secret, &workspace.path).await?)),
        (Source::PlaceholderOnly, _) => Err(CredentialError::NoRuleForHost {
            variable,
            host: host.into(),
        }),
        (Source::Environment, _) | (Source::Fnox { .. }, None) => {
            let launch_config = launch::resolve_config(context.config, workspace, filter)?;
            let prepared = launch::prepare(
                context.config,
                context.integrations,
                &launch_config,
                context.base_env,
                &workspace.path,
                LaunchMode::Sandbox,
            )
            .await?;
            let env = match prepared {
                Prepared::Sandbox(sandboxed) => sandboxed.env,
                Prepared::Host { env, .. } => env,
            };
            env.get(&variable)
                .filter(|v| !v.trim().is_empty())
                .map(|v| Secret(v.clone()))
                .ok_or_else(|| CredentialError::Missing {
                    variable,
                    workspace: workspace.path.display().to_string(),
                })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(source: RuleSource, domain: &str, variable: &str) -> ProxyRule {
        ProxyRule {
            source,
            domain: domain.into(),
            variable: variable.into(),
        }
    }

    fn secret(name: &str) -> RuleSource {
        RuleSource::Secret { name: name.into() }
    }

    #[test]
    fn the_rule_for_the_api_host_decides() {
        let rules = [
            rule(secret("GH"), "api.githubcopilot.com", "GITHUB_TOKEN"),
            rule(secret("GH"), "api.github.com", "GITHUB_TOKEN"),
            rule(secret("RENAMED"), "api.linear.app", "LINEAR_API_KEY"),
            rule(secret("MCP_ONLY"), "mcp.linear.app", "LINEAR_MCP"),
            rule(RuleSource::Lease { name: "forge".into() }, "api.github.com", "LEASED"),
            rule(secret("ANY"), "*.example.com", "WILD"),
        ];
        assert_eq!(
            source(&rules, "GITHUB_TOKEN", "api.github.com"),
            Source::Fnox { secret: "GH" }
        );
        // A rule's `env` can name another variable than its secret.
        assert_eq!(
            source(&rules, "LINEAR_API_KEY", "api.linear.app"),
            Source::Fnox { secret: "RENAMED" }
        );
        // Filled for another host only, or by a lease: a placeholder the API would reject.
        assert_eq!(source(&rules, "LINEAR_MCP", "api.linear.app"), Source::PlaceholderOnly);
        assert_eq!(source(&rules, "LEASED", "api.github.com"), Source::PlaceholderOnly);
        assert_eq!(source(&rules, "OTHER", "api.github.com"), Source::Environment);
        assert_eq!(source(&[], "GITHUB_TOKEN", "api.github.com"), Source::Environment);
        assert_eq!(
            source(&rules, "WILD", "api.example.com"),
            Source::Fnox { secret: "ANY" }
        );
        assert_eq!(source(&rules, "WILD", "example.com"), Source::PlaceholderOnly);
        assert_eq!(source(&rules, "WILD", "a.b.example.com"), Source::PlaceholderOnly);
    }

    fn servers(json: serde_json::Value) -> ResolvedMcp {
        let serde_json::Value::Object(servers) = json else {
            unreachable!()
        };
        ResolvedMcp {
            servers: servers
                .into_iter()
                .map(|(name, config)| {
                    let serde_json::Value::Object(config) = config else {
                        unreachable!()
                    };
                    crate::config::McpServer {
                        name,
                        config,
                        path: "/g/mcp.json".into(),
                        level: crate::config::LevelKind::Global,
                    }
                })
                .collect(),
            auto_enable_codemode: None,
        }
    }

    #[test]
    fn the_registration_names_the_variable() {
        let servers = servers(serde_json::json!({
            "github": {"url": "https://api.githubcopilot.com/mcp/", "headers": {"Authorization": "Bearer ${GITHUB_PERSONAL_ACCESS_TOKEN}"}},
            "plain": {"url": "https://x", "headers": {"Authorization": "Bearer abc"}},
            "none": {"command": "x"},
        }));
        assert_eq!(variable(&servers, "github").unwrap(), "GITHUB_PERSONAL_ACCESS_TOKEN");
        assert!(matches!(
            variable(&servers, "plain"),
            Err(CredentialError::NoVariable { .. })
        ));
        assert!(matches!(
            variable(&servers, "none"),
            Err(CredentialError::NoVariable { .. })
        ));
        assert!(matches!(
            variable(&servers, "linear"),
            Err(CredentialError::NotRegistered { .. })
        ));
    }

    #[test]
    fn a_secret_never_prints_its_value() {
        assert_eq!(format!("{:?}", Secret::for_tests("ghp_x")), "Secret(5 bytes)");
    }
}
