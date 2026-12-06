//! One-off runs: a command the daemon starts in a workspace's launch and waits on, with no session (a title, the
//! provider lookup). It gets what a session's pi there gets: the same environment, credential proxy, and, for a
//! sandboxed launch, the same sandbox policy. A filtered network gets a gate of its own that decides as a session's
//! does but has nobody to ask: `[sandbox.network.connections]` entries and pi's own hosts decide, the rest is refused
//! and logged. Behind fnox it routes through fnox's proxy, reported by the helper with a one-time run token, exactly as
//! a session's gate is.

use std::{path::Path, process::Stdio, sync::Arc, time::Duration};

use tokio::{io::AsyncWriteExt, process::Command};

use super::{Env, LaunchError, LaunchMode, Prepared, fnox, sandbox};
use crate::{
    agent::Tokens,
    config::DaemonConfig,
    launch::sandbox::network::{self as gate, Verdict},
};

/// A prepared launch, ready for one-off runs in its workspace.
pub struct Launch {
    mode: LaunchMode,
    env: Env,
    proxy: Option<fnox::Proxy>,
    /// The sandbox, for a sandboxed launch.
    policy: Option<sandbox::Policy>,
    /// pi's trusted hosts, for a filtered network's gate.
    catalog: Option<crate::pi::catalog::Catalog>,
    state_dir: std::path::PathBuf,
}

/// What a one-off run printed, when it exited.
#[derive(Debug)]
pub struct Output {
    pub status: std::process::ExitStatus,
    pub stdout: String,
    pub stderr: String,
}

/// Why a one-off run didn't finish.
#[derive(Debug, thiserror::Error)]
pub enum RunError {
    #[error(transparent)]
    Launch(#[from] LaunchError),
    #[error("it didn't finish within {}s", after.as_secs())]
    TimedOut { after: Duration },
}

impl Launch {
    /// The launch `prepared` for `workspace`: its catalog of pi's own hosts read with pi's environment, as a session's
    /// is.
    pub fn new(config: &DaemonConfig, prepared: Prepared, levels: &[std::path::PathBuf]) -> Self {
        let state_dir = config.state_dir();
        match prepared {
            Prepared::Host { env, proxy, .. } => Self {
                mode: LaunchMode::Host,
                env,
                proxy,
                policy: None,
                catalog: None,
                state_dir,
            },
            Prepared::Sandbox(sandboxed) => {
                let super::Sandboxed {
                    env, resolution, proxy, ..
                } = *sandboxed;
                let catalog = match &resolution.policy.network {
                    sandbox::Network::Filtered { .. } => {
                        let builtin = config
                            .pi
                            .command
                            .first()
                            .map(|pi| crate::pi::catalog::builtin_for(pi, &env))
                            .unwrap_or_else(|| Ok(crate::pi::catalog::Builtin::default()))
                            .unwrap_or_else(|e| {
                                crate::log!("one-off run: pi's built-in hosts aren't trusted (refused instead): {e}");
                                crate::pi::catalog::Builtin::default()
                            });
                        let agent_dir = resolution.agent_dirs[1].clone();
                        let files = crate::pi::catalog::Files::new(agent_dir, &config.paths.global, levels);
                        Some(crate::pi::catalog::Catalog::new(builtin, files))
                    }
                    sandbox::Network::Open { .. } | sandbox::Network::Direct { .. } => None,
                };
                Self {
                    mode: LaunchMode::Sandbox,
                    env,
                    proxy,
                    policy: Some(resolution.policy),
                    catalog,
                    state_dir,
                }
            }
        }
    }

    /// The program's environment in this launch: what a session's pi gets.
    pub fn env(&self) -> &Env {
        &self.env
    }

    /// Runs `argv` in `cwd`, writing `stdin` to it, and waits up to `timeout`. The process (its whole group) is killed
    /// when the wait ends early.
    pub async fn run(
        &self,
        tokens: &Arc<Tokens>,
        argv: Vec<String>,
        cwd: &Path,
        stdin: &str,
        timeout: Duration,
    ) -> Result<Output, RunError> {
        let helper = super::helper()?;
        let mut extra = Env::new();
        // Behind fnox, the helper reports fnox's proxy with a one-time token, for the gate's route.
        let mut token = match &self.proxy {
            Some(_) => {
                let token = tokens.issue_run().map_err(|source| LaunchError::Spawn {
                    program: "run token".into(),
                    source,
                })?;
                extra.insert(crate::agent::LAUNCH_TOKEN_ENV.into(), token.token.clone());
                Some(token)
            }
            None => None,
        };
        let mut env = self.env.clone();
        // The helper reaches the daemon's agent socket for its report; the program never gets a session token.
        env.insert(
            crate::agent::SOCKET_ENV.into(),
            self.state_dir.join(crate::agent::FILE).to_string_lossy().into_owned(),
        );
        let mut policy = self.policy.clone();
        let gate = match (&mut policy, &self.catalog) {
            (Some(policy), Some(catalog)) => Some(self.gate(policy, catalog)?),
            (Some(_) | None, None) | (None, Some(_)) => None,
        };
        if let Some(policy) = &policy {
            let encoded = serde_json::to_string(policy).map_err(|e| LaunchError::Spawn {
                program: "launch environment".into(),
                source: std::io::Error::other(e),
            })?;
            extra.insert(sandbox::POLICY_ENV.into(), encoded);
        }
        let process = super::process(self.mode, argv, &env, self.proxy.as_ref(), extra, &helper)?;
        let mut child = Command::new(&process.program)
            .args(&process.args)
            .current_dir(cwd)
            .env_clear()
            .envs(&process.env)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .kill_on_drop(true)
            .spawn()
            .map_err(|source| LaunchError::Spawn {
                program: process.program.clone(),
                source,
            })?;
        // The whole group goes when the run ends early: on its timeout, or when the caller stops waiting (fnox and pi
        // under it, which `kill_on_drop` alone wouldn't reach). A group that already exited is gone: the kill is a no-op.
        let _group = child.id().map(|pid| KillGroup(nix::unistd::Pid::from_raw(pid as i32)));
        let mut input = child.stdin.take().expect("piped stdin");
        let stdin = stdin.to_string();
        let feed = tokio::spawn(async move {
            // A program that exits without reading closes the pipe: nothing to report.
            let _ = input.write_all(stdin.as_bytes()).await;
        });
        // Behind fnox the gate waits for fnox's proxy: take the helper's report as it comes.
        let route = async {
            if let (Some(token), Some(gate)) = (&mut token, &gate) {
                match token
                    .reported()
                    .await
                    .flatten()
                    .and_then(|url| gate::parse_upstream(&url))
                {
                    Some(route) => gate.set_route(route),
                    None => crate::log!("one-off run: no fnox proxy reported; the gate refuses its connections"),
                }
            }
            std::future::pending::<()>().await
        };
        let finished = tokio::select! {
            out = child.wait_with_output() => Some(out),
            () = tokio::time::sleep(timeout) => None,
            () = route => None,
        };
        feed.abort();
        match finished {
            Some(out) => {
                let out = out.map_err(|source| LaunchError::Spawn {
                    program: process.program.clone(),
                    source,
                })?;
                Ok(Output {
                    status: out.status,
                    stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
                    stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
                })
            }
            None => Err(RunError::TimedOut { after: timeout }),
        }
    }

    /// A gate for one run with `policy`'s filtered network: its entries and pi's hosts decide, nobody is asked. Direct,
    /// unless the launch is behind fnox, whose proxy the helper reports.
    fn gate(
        &self,
        policy: &mut sandbox::Policy,
        catalog: &crate::pi::catalog::Catalog,
    ) -> Result<gate::Gate, LaunchError> {
        let decider = policy.clone();
        // Read once: a run lasts seconds, and `models.json` edits apply to the next one.
        let trusted = catalog.trusted();
        let decide: gate::Decide = Arc::new(move |_user, to| {
            let verdict = decide(&decider, &trusted, &to);
            if let Verdict::Deny { reason } = &verdict {
                crate::log!("one-off run: {reason}");
            }
            Box::pin(async move { verdict })
        });
        let route = match &self.proxy {
            Some(_) => None,
            None => Some(gate::Route::Direct),
        };
        let (refused, _) = tokio::sync::mpsc::unbounded_channel();
        let gate = gate::Gate::start(decide, route, refused).map_err(|source| LaunchError::Spawn {
            program: "the network gate".into(),
            source,
        })?;
        let (user, credential) = gate.issue("run");
        if let sandbox::Network::Filtered { gate: slot, .. } = &mut policy.network {
            *slot = sandbox::Gate::Listening {
                port: gate.port,
                user,
                credential,
                ssh: gate::ssh::ensure(&self.state_dir),
            };
        }
        Ok(gate)
    }
}

/// Kills a run's process group when dropped.
struct KillGroup(nix::unistd::Pid);

impl Drop for KillGroup {
    fn drop(&mut self) {
        let _ = nix::sys::signal::killpg(self.0, nix::sys::signal::Signal::SIGKILL);
    }
}

/// A one-off run's decision for a connection: a named-host entry, then pi's own hosts, then a generic entry, as a
/// session decides before it would ask; what a session would ask about is refused.
fn decide(policy: &sandbox::Policy, trusted: &[crate::pi::catalog::TrustedHost], to: &sandbox::Destination) -> Verdict {
    use crate::config::Effect;
    let literal = to.host.parse::<std::net::IpAddr>().is_ok();
    let refused = |why: String| Verdict::Deny {
        reason: format!("Piton's sandbox refused {to}: {why}"),
    };
    let ours = trusted
        .iter()
        .any(|t| t.host == to.host && t.port.is_none_or(|p| p == to.port));
    match (policy.network_entry(to), ours) {
        (Some(entry), _) if entry.target.is_named() => match entry.effect {
            Effect::Allow => Verdict::Allow { literal },
            Effect::Deny => refused(format!(
                "`{}` = \"deny\" in [sandbox.network.connections]",
                entry.target
            )),
        },
        (_, true) => Verdict::Allow { literal: false },
        (Some(entry), false) => match entry.effect {
            Effect::Allow => Verdict::Allow { literal },
            Effect::Deny => refused(format!(
                "`{}` = \"deny\" in [sandbox.network.connections]",
                entry.target
            )),
        },
        (None, false) => refused("no entry in [sandbox.network.connections] allows it, and nobody is asked".into()),
    }
}
