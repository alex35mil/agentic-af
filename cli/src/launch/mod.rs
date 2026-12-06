//! Building pi's environment and command line for a launch.

pub mod claude_sockets;
pub mod env;
pub mod fnox;
pub mod git;
pub mod handoff;
mod mode;
pub mod oneoff;
pub mod package;
pub mod sandbox;

use std::{
    collections::BTreeMap,
    path::{Component, Path, PathBuf},
};

use tokio::process::Command;

pub use self::mode::LaunchMode;
use crate::{
    config::{ConfigError, DaemonConfig, LaunchConfig},
    project::{self, ProjectError, Workspace},
};

pub type Env = BTreeMap<String, String>;

#[derive(Debug, thiserror::Error)]
pub enum LaunchError {
    #[error("workspace {path} is not a directory")]
    NotADirectory { path: PathBuf },
    #[error("{tool} env failed in {workspace}: {stderr}")]
    EnvTool {
        tool: env::EnvTool,
        workspace: PathBuf,
        stderr: String,
    },
    #[error("can't run {program}: {source}")]
    Spawn { program: String, source: std::io::Error },
    #[error("can't find this piton binary to start the sandbox: {0}")]
    Helper(std::io::Error),
    #[error(
        "workspace {workspace}: {link} is a symlink inside the checkout {checkout} that leads out of it, which a sandboxed \
         session could have made; open the real folder instead"
    )]
    WorkspaceLink {
        workspace: PathBuf,
        link: PathBuf,
        checkout: PathBuf,
    },
    /// An integration the launch needs is enabled but not installed.
    #[error(transparent)]
    Integration(#[from] crate::integrations::Unavailable),
    #[error(transparent)]
    Project(#[from] ProjectError),
    #[error(transparent)]
    Config(#[from] ConfigError),
    #[error(transparent)]
    Sandbox(#[from] crate::launch::sandbox::SandboxError),
    #[error(transparent)]
    Fnox(#[from] fnox::FnoxError),
    /// The user must decide whether to trust the repository first: the client asks, records it, and launches again.
    #[error("{0}")]
    TrustNeeded(Box<crate::trust::TrustNeeded>),
    #[error("state database: {0}")]
    State(crate::state::StateError),
    /// Without the pi package a session would run without the permissions extension.
    #[error(transparent)]
    Package(#[from] package::PackageError),
}

/// Which session pi starts with: a new one, or a saved one. A first run's model and thinking level (`New`, or `Resume`
/// of the file a failed first run's pi saved) are passed as chosen; pi takes `--model` over the file's own. A stopped
/// session's resume passes none and keeps the file's.
#[derive(Debug, Clone)]
pub enum SessionArg {
    New(crate::pi::models::ModelChoice),
    Resume(PathBuf, crate::pi::models::ModelChoice),
}

/// Captures the user's shell environment once (launchd's is minimal): a non-interactive login shell, which runs
/// `.zshenv` and `.zprofile` (where the user's setup puts PATH, `PI_CODING_AGENT_DIR`, and `mise env`) without
/// interactive-only setup (prompt, direnv hooks). Anything printed before the marker is ignored.
pub async fn login_shell_env() -> Option<Env> {
    const MARKER: &str = "__PITON_ENV__";
    let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
    let script = format!("printf '{MARKER}'; env -0");
    let child = Command::new(&shell)
        .args(["-l", "-c", &script])
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true)
        .output();
    let out = tokio::time::timeout(std::time::Duration::from_secs(20), child)
        .await
        .ok()?
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let start = out.stdout.windows(MARKER.len()).position(|w| w == MARKER.as_bytes())? + MARKER.len();
    Some(parse_env0(&out.stdout[start..]))
}

/// Resolves a command name against `PATH` in `env` (pi's environment), not the daemon's own. Names with a `/` and
/// names not found are returned as given.
pub fn resolve_program(program: &str, env: &Env) -> String {
    if program.contains('/') {
        return program.to_string();
    }
    let path = env.get("PATH").map(String::as_str).unwrap_or_default();
    for dir in path.split(':').filter(|d| !d.is_empty()) {
        let candidate = Path::new(dir).join(program);
        if let Ok(meta) = std::fs::metadata(&candidate) {
            use std::os::unix::fs::PermissionsExt;
            if meta.is_file() && meta.permissions().mode() & 0o111 != 0 {
                return candidate.to_string_lossy().into_owned();
            }
        }
    }
    program.to_string()
}

fn parse_env0(bytes: &[u8]) -> Env {
    bytes
        .split(|b| *b == 0)
        .filter_map(|entry| {
            let entry = std::str::from_utf8(entry).ok()?;
            let (key, value) = entry.split_once('=')?;
            Some((key.to_string(), value.to_string()))
        })
        .collect()
}

/// A launch whose environment, credential proxy, and, for a sandboxed one, policy are resolved.
pub enum Prepared {
    Host {
        env: Env,
        /// Where each variable of `env` was set.
        origins: env::Origins,
        proxy: Option<fnox::Proxy>,
    },
    Sandbox(Box<Sandboxed>),
}

/// A sandboxed launch's environment and policy, and the credential proxy it starts behind, checked against the policy.
pub struct Sandboxed {
    pub env: Env,
    /// Where each variable of `env` was set (Piton's own variables aren't listed).
    pub origins: env::Origins,
    pub resolution: sandbox::Resolution,
    pub proxy: Option<fnox::Proxy>,
    /// What commands the user approves run with: `all` and each `[[sandbox.commands]]` entry's policy.
    pub commands: sandbox::grant::CommandPolicies,
    /// What the session starts with a warning about.
    pub warnings: Vec<LaunchWarning>,
    /// The `pi-claude-code` preset's socket folder of the session's own, set as `CLAUDE_CODE_TMPDIR`: created when the
    /// session launches, removed when it ends.
    pub sockets: Option<PathBuf>,
}

/// Something a sandboxed session starts despite, and tells the user about.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LaunchWarning {
    /// The `pi-claude-code` preset couldn't open the config folder `PI_CLAUDE_CODE_CONFIG_DIR` names.
    ClaudeCodeFolder(sandbox::ClaudeCodeFolder),
    /// The `pi-claude-code` preset signs in with a token, and pi's environment has none.
    NoClaudeToken,
    /// The `pi-claude-code` preset doesn't open the socket folder the user's `XDG_RUNTIME_DIR` or `CLAUDE_CODE_TMPDIR`
    /// names.
    ClaudeCodeSockets {
        var: &'static str,
        path: PathBuf,
        reason: String,
    },
}

/// The variable `claude setup-token`'s token goes in.
pub const CLAUDE_CODE_TOKEN: &str = "CLAUDE_CODE_OAUTH_TOKEN";

impl std::fmt::Display for LaunchWarning {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use sandbox::ClaudeCodeFolder;
        let blocked = "so Claude Code's own files stay closed: pi's claude-code models may fail, and what `claude` \
                       writes there is asked about like any blocked process";
        let fix = "set PI_CLAUDE_CODE_CONFIG_DIR to a folder of its own (e.g. ~/.config/pi/claude) in your shell or \
                   global mise configuration";
        match self {
            LaunchWarning::ClaudeCodeFolder(folder) => match folder {
                ClaudeCodeFolder::Unset => write!(
                    f,
                    "The pi-claude-code preset is on, but PI_CLAUDE_CODE_CONFIG_DIR isn't set, {blocked}; {fix}."
                ),
                ClaudeCodeFolder::Interactive { path } => write!(
                    f,
                    "The pi-claude-code preset doesn't open {}: it's the interactive Claude Code's folder, whose hooks, \
                     plugins, and MCP servers run on the host, {blocked}; {fix}.",
                    path.display()
                ),
                ClaudeCodeFolder::Closed { path, reason } => write!(
                    f,
                    "The pi-claude-code preset doesn't open {}: {reason}, {blocked}; {fix}.",
                    path.display()
                ),
                ClaudeCodeFolder::AgentWritable { path, set_by, checkout } => write!(
                    f,
                    "The pi-claude-code preset doesn't open {}: it was set by {set_by}, which a sandboxed session can \
                     write, and it leads out of the checkout {}, {blocked}; {fix}.",
                    path.display(),
                    checkout.display()
                ),
                ClaudeCodeFolder::Granted(path) => write!(f, "The pi-claude-code preset opens {}.", path.display()),
            },
            LaunchWarning::NoClaudeToken => write!(
                f,
                "The pi-claude-code preset signs claude in with a token, but {CLAUDE_CODE_TOKEN} isn't in pi's \
                 environment or among fnox's proxy rules: pi's claude-code models won't sign in. Put the token from \
                 `claude setup-token` behind fnox (or in your environment), or set `login = \"keychain\"`."
            ),
            LaunchWarning::ClaudeCodeSockets { var, path, reason } => write!(
                f,
                "The pi-claude-code preset doesn't open {} ({var}) for claude's sockets: {reason}. claude's startup \
                 probe there meets the sandbox; unset {var} for pi (Piton then gives claude a folder of its own), or \
                 point it at a private folder of its own.",
                path.display()
            ),
        }
    }
}

/// The warnings for a sandboxed launch: the `pi-claude-code` preset's folder when it isn't opened, and its token
/// login with no token in pi's `env` or among the `proxy`'s variables.
fn launch_warnings(resolution: &sandbox::Resolution, env: &Env, proxy: Option<&fnox::Proxy>) -> Vec<LaunchWarning> {
    use sandbox::ClaudeCodeFolder;

    use crate::config::ClaudeLogin;
    let Some(claude_code) = &resolution.claude_code else {
        return Vec::new();
    };
    let mut warnings = Vec::new();
    match &claude_code.folder {
        ClaudeCodeFolder::Granted(_) => {}
        folder @ (ClaudeCodeFolder::Unset
        | ClaudeCodeFolder::Interactive { .. }
        | ClaudeCodeFolder::Closed { .. }
        | ClaudeCodeFolder::AgentWritable { .. }) => warnings.push(LaunchWarning::ClaudeCodeFolder(folder.clone())),
    }
    match claude_code.login {
        ClaudeLogin::Token => {
            let in_env = env.get(CLAUDE_CODE_TOKEN).is_some_and(|v| !v.trim().is_empty());
            let from_proxy = proxy.is_some_and(|p| p.variables().any(|v| v == CLAUDE_CODE_TOKEN));
            if !in_env && !from_proxy {
                warnings.push(LaunchWarning::NoClaudeToken);
            }
        }
        ClaudeLogin::Keychain => {}
    }
    match &claude_code.sockets {
        Some(sandbox::ClaudeCodeSockets::Refused { var, path, reason }) => {
            warnings.push(LaunchWarning::ClaudeCodeSockets {
                var,
                path: path.clone(),
                reason: reason.clone(),
            })
        }
        Some(sandbox::ClaudeCodeSockets::Own(_) | sandbox::ClaudeCodeSockets::Users { .. }) | None => {}
    }
    warnings
}

/// Builds a launch in `workspace` in `mode`.
pub async fn prepare(
    config: &DaemonConfig,
    tools: &crate::integrations::Integrations,
    resolved: &LaunchConfig,
    base: &Env,
    workspace: &Path,
    mode: LaunchMode,
) -> Result<Prepared, LaunchError> {
    Ok(match mode {
        LaunchMode::Host => {
            let (mut env, origins) = host_env(tools, base, workspace).await?;
            let proxy = proxy_for(tools, base, workspace, &mut env).await?;
            Prepared::Host { env, origins, proxy }
        }
        LaunchMode::Sandbox => Prepared::Sandbox(Box::new(
            prepare_sandbox(config, tools, resolved, base, workspace, ClaudeSockets::Session).await?,
        )),
    })
}

/// The credential proxy for a launch in `workspace`, when fnox is used and a `[proxy]` applies there; pi's `FNOX_*`
/// variables then come from the daemon's base environment only.
async fn proxy_for(
    integrations: &crate::integrations::Integrations,
    base: &Env,
    workspace: &Path,
    env: &mut Env,
) -> Result<Option<fnox::Proxy>, LaunchError> {
    let Some(program) = integrations.fnox.optional()? else {
        return Ok(None);
    };
    fnox::strip_workspace_variables(env, base);
    Ok(fnox::prepare(program, base, workspace).await?)
}

/// pi's environment for a host launch in `workspace`: the base environment and the environment tools' for that folder,
/// run on the host (a host session trusts the project by choice), then Piton's own variables.
async fn host_env(
    tools: &crate::integrations::Integrations,
    base: &Env,
    workspace: &Path,
) -> Result<(Env, env::Origins), LaunchError> {
    let (env, origins) = env::host(&env::enabled(tools)?, base, workspace).await?;
    Ok((with_piton_vars(env), origins))
}

/// A sandboxed launch's environment and policy. The environment tools run inside the sandbox, under the launch's
/// command policy with the host's agent directory (none of their values yet; pi's credentials there closed); the launch's policy is then resolved from their
/// environment, which accepts a widening value only from a file the agent can't write. When a credential proxy applies,
/// every file fnox loads is closed in the policy (and in the environment tools' sandbox), and the launch is refused when
/// the policy can read the keychain.
pub async fn prepare_sandbox(
    config: &DaemonConfig,
    all_tools: &crate::integrations::Integrations,
    resolved: &LaunchConfig,
    base: &Env,
    workspace: &Path,
    sockets: ClaudeSockets,
) -> Result<Sandboxed, LaunchError> {
    let tools = env::enabled(all_tools)?;
    // Picked once, so every resolution of this launch (the command grants' too) names the same folder.
    let own_sockets = match sockets {
        ClaudeSockets::Session => claude_sockets::pick(base.get("TMPDIR").map(Path::new), &config.state_dir()),
        ClaudeSockets::None => None,
    };
    // fnox's checks run with the base environment only, so the proxy is known before any policy.
    let proxy = match all_tools.fnox.optional()? {
        Some(program) => fnox::prepare(program, base, workspace).await?,
        None => None,
    };
    let fnox = FnoxClosed::of(proxy.as_ref());
    let own = own_sockets.as_deref();
    let sandbox_policy = |resolved: &LaunchConfig, env: &env::SandboxEnv| {
        sandbox_policy(config, resolved, base, env, workspace, &fnox, own)
    };
    let bootstrap = sandbox_policy(resolved, &env::SandboxEnv::daemon(base))?;
    let launch_env = match tools.is_empty() {
        true => env::SandboxEnv::daemon(base),
        false => {
            // The tools run the workspace's code (`mise.toml` templates), which the agent can write: a command's policy,
            // pi's credentials closed.
            env::sandboxed(
                &tools,
                base,
                workspace,
                &bootstrap.command_policy(),
                sandbox::containment(),
                &helper()?,
            )
            .await?
        }
    };
    let resolution = sandbox_policy(resolved, &launch_env)?;
    let resolver = {
        let (config, base, launch_env) = (config.clone(), base.clone(), launch_env.clone());
        let (workspace, fnox, own) = (workspace.to_path_buf(), fnox.clone(), own_sockets.clone());
        sandbox::grant::Resolver::new(resolved.clone(), move |c: &LaunchConfig| {
            self::sandbox_policy(&config, c, &base, &launch_env, &workspace, &fnox, own.as_deref())
                .map(|r| r.policy)
                .map_err(|e| e.to_string())
        })
    };
    let origins = launch_env.origins();
    let mut env = with_piton_vars(launch_env.clone().into_env());
    if let Some(proxy) = &proxy {
        fnox::strip_workspace_variables(&mut env, base);
        proxy.check_sandbox(&resolution.policy, &config.paths.home)?;
    }
    let credentials = match &proxy {
        Some(_) => sandbox::grant::Credentials::Floor,
        None => sandbox::grant::Credentials::Liftable,
    };
    let claude_login = resolution.claude_code.as_ref().map(|c| c.login);
    // What a host run gets that the agent may have chosen: values set by a file the launch's sandbox can write.
    let writable_vars = launch_env.agent_writable(|file| {
        resolution
            .policy
            .decide(&crate::agent::canonical_target(file), sandbox::Access::Write)
            .allowed
    });
    let commands = sandbox::grant::command_policies(
        &resolution.policy,
        resolution.pi_credentials(),
        credentials,
        resolver,
        resolution.silence.clone(),
        claude_login,
        writable_vars,
    );
    let warnings = launch_warnings(&resolution, &env, proxy.as_ref());
    let sockets = with_claude_sockets(&mut env, &resolution);
    // pi's own sandbox carries the companion rules a lift token reopens; the commands' policies above (bash calls) never
    // do, since a call is never given a token.
    let mut resolution = resolution;
    resolution.policy.lifts = sandbox::Lifts::Pi { credentials };
    Ok(Sandboxed {
        env,
        origins,
        resolution,
        proxy,
        commands,
        warnings,
        sockets,
    })
}

/// Sets the session's own socket folder as `CLAUDE_CODE_TMPDIR` in pi's `env` when the policy opened one, and returns
/// it. Set after the workspace's environment, like Piton's own variables: the policy opened this folder, so pi's
/// `claude` must use it, whatever the workspace set. A folder the user named is left as they set it.
fn with_claude_sockets(env: &mut Env, resolution: &sandbox::Resolution) -> Option<PathBuf> {
    match resolution.claude_code.as_ref().and_then(|c| c.sockets.as_ref()) {
        Some(sandbox::ClaudeCodeSockets::Own(folder)) => {
            env.insert(claude_sockets::VAR.into(), folder.to_string_lossy().into_owned());
            Some(folder.clone())
        }
        Some(sandbox::ClaudeCodeSockets::Users { .. } | sandbox::ClaudeCodeSockets::Refused { .. }) | None => None,
    }
}

/// Whether a sandboxed launch gets a socket folder of its own for the `pi-claude-code` preset.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClaudeSockets {
    /// A session: the daemon creates the folder at launch and removes it when the session ends.
    Session,
    /// Not a session (`piton sandbox show`, the git sandbox): nothing to create or remove.
    None,
}

/// What Piton decides, set last so a repository's environment can't override it: this binary (the pi package resolves
/// configuration through it). Everything else a session needs to know it asks the daemon for (`facts`).
fn with_piton_vars(mut env: Env) -> Env {
    // Never a value from the workspace: unset when this binary can't be found.
    env.remove("PITON_BIN");
    if let Ok(exe) = std::env::current_exe().and_then(std::fs::canonicalize) {
        env.insert("PITON_BIN".into(), exe.to_string_lossy().into_owned());
    }
    env
}

/// The launch's configuration: `[sandbox]` and `[workers]` of the workspace's chain, the repository's committed grants
/// kept as `filter` says, refusing them when they're invalid. The pi package checks its own parts when pi starts.
pub fn resolve_config(
    config: &DaemonConfig,
    workspace: &Workspace,
    filter: &crate::config::GrantFilter,
) -> Result<LaunchConfig, LaunchError> {
    Ok(crate::config::resolve_launch(workspace, &config.paths, filter)?)
}

/// The pi package's parts a launch in `workspace` loads: refused when the package can't be found.
pub fn package_load(config: &DaemonConfig, workspace: &Workspace) -> Result<package::PackageLoad, LaunchError> {
    let workflows = crate::config::resolve_workflows(workspace, &config.paths);
    Ok(package::PackageLoad::decide(
        &package::PiPackage::current(config),
        &workflows,
    )?)
}

/// A session's pi command line: the pi package's parts follow the user's arguments. pi's project trust is Piton's
/// decision, never asked or saved by pi: `--approve` or `--no-approve` (after the user's own arguments, so it wins).
/// [`process`] starts it in the launch.
pub fn command_line(
    config: &DaemonConfig,
    session: &SessionArg,
    project_trusted: bool,
    package: &package::PackageLoad,
) -> Vec<String> {
    let mut pi: Vec<String> = config.pi.command.clone();
    pi.extend(["--mode".into(), "rpc".into()]);
    pi.extend(config.pi.args.iter().cloned());
    pi.extend(package.args());
    pi.push(approve_flag(project_trusted).into());
    match session {
        SessionArg::New(choice) => pi.extend(choice.args()),
        SessionArg::Resume(file, choice) => {
            pi.push("--session".into());
            pi.push(file.to_string_lossy().into_owned());
            pi.extend(choice.args());
        }
    }
    pi
}

/// pi's project-trust flag for the user's decision.
pub fn approve_flag(project_trusted: bool) -> &'static str {
    match project_trusted {
        true => "--approve",
        false => "--no-approve",
    }
}

/// A process as a launch starts it: the program, its arguments, and its environment.
#[derive(Debug)]
pub struct Process {
    pub program: String,
    pub args: Vec<String>,
    pub env: Env,
}

/// `argv` (a program and its arguments, found through `env`'s `PATH`) started in a launch in `mode` with the
/// environment `env`: a sandboxed one through `helper sandbox-exec` (this binary), which applies the policy in
/// [`sandbox::POLICY_ENV`] and runs the program; behind fnox's `proxy` when the launch has one, with the environment
/// travelling past fnox in the handoff (`launch-exec` for a host launch). `extra` is the helper's own variables (the
/// policy, the launch token): they never reach the program.
pub fn process(
    mode: LaunchMode,
    argv: Vec<String>,
    env: &Env,
    proxy: Option<&fnox::Proxy>,
    extra: Env,
    helper: &Path,
) -> Result<Process, LaunchError> {
    let encoding = |e: serde_json::Error| LaunchError::Spawn {
        program: "launch environment".into(),
        source: std::io::Error::other(e),
    };
    let through = |command: &str, argv: Vec<String>| {
        let mut through = vec![helper.to_string_lossy().into_owned(), command.into(), "--".into()];
        through.extend(argv);
        through
    };
    let (argv, launched_env) = match (proxy, mode) {
        (None, LaunchMode::Host) => (argv, env.clone()),
        // The helper is unsandboxed until it applies the policy, and the environment includes the workspace's (which a
        // sandboxed agent could have set, `DYLD_*` included): it reaches only the program, through the handoff.
        (None, LaunchMode::Sandbox) => (
            through("sandbox-exec", argv),
            handoff::for_helper(env, extra).map_err(encoding)?,
        ),
        // Behind fnox, fnox runs with the daemon's base environment and the program's travels past it in the handoff,
        // which this binary unpacks.
        (Some(proxy), LaunchMode::Sandbox) => (
            proxy.wrap(through("sandbox-exec", argv)),
            proxy.environment(env, &extra).map_err(encoding)?,
        ),
        (Some(proxy), LaunchMode::Host) => (
            proxy.wrap(through("launch-exec", argv)),
            proxy.environment(env, &extra).map_err(encoding)?,
        ),
    };
    let (program, args) = argv.split_first().expect("a command line is never empty");
    Ok(Process {
        // Through the program's own PATH: under launchd the daemon's PATH doesn't have pi.
        program: resolve_program(program, env),
        args: args.to_vec(),
        env: launched_env,
    })
}

/// This binary: the sandbox helper. In Piton.app it's the bundled `piton`. A test binary isn't one: its tests that
/// start a launch through the helper name the built `piton` in `PITON_TEST_HELPER`.
pub fn helper() -> Result<PathBuf, LaunchError> {
    #[cfg(test)]
    if let Some(built) = std::env::var_os("PITON_TEST_HELPER") {
        return std::fs::canonicalize(built).map_err(LaunchError::Helper);
    }
    std::env::current_exe()
        .and_then(std::fs::canonicalize)
        .map_err(LaunchError::Helper)
}

/// What a launch behind fnox's proxy closes for fnox: the files it loads, and where its daemon listens. Empty without
/// the proxy.
#[derive(Debug, Clone, Default)]
struct FnoxClosed {
    files: Vec<PathBuf>,
    daemon: Option<fnox::DaemonSocket>,
}

impl FnoxClosed {
    fn of(proxy: Option<&fnox::Proxy>) -> Self {
        match proxy {
            Some(proxy) => FnoxClosed {
                files: proxy.files.clone(),
                daemon: Some(proxy.daemon_socket()),
            },
            None => FnoxClosed::default(),
        }
    }
}

/// The sandbox policy of a launch in `workspace`, with pi's environment `env`, and the grants it doesn't follow
/// through a symlink.
fn sandbox_policy(
    config: &DaemonConfig,
    resolved: &LaunchConfig,
    base: &Env,
    env: &env::SandboxEnv,
    workspace: &Path,
    fnox: &FnoxClosed,
    claude_sockets: Option<&Path>,
) -> Result<sandbox::Resolution, LaunchError> {
    let state = config.state_dir();
    let agent_socket = config.agent_socket();
    let logs = crate::logging::root();
    Ok(sandbox::resolve(
        resolved,
        &sandbox::Facts {
            home: &config.paths.home,
            base_env: base,
            launch_env: env,
            workspace,
            state_dir: &state,
            control_socket: &config.socket,
            agent_socket: &agent_socket,
            logs: &logs,
            write_roots: sandbox::WRITE_ROOTS,
            fnox_files: &fnox.files,
            fnox_daemon: fnox.daemon.as_ref(),
            claude_sockets,
        },
    )?)
}

/// Resolves a workspace path the way pi sees its cwd (symlinks resolved), and its relation to its project.
pub fn resolve_workspace(path: &Path) -> Result<Workspace, LaunchError> {
    let canonical = std::fs::canonicalize(path).map_err(|_| LaunchError::NotADirectory {
        path: path.to_path_buf(),
    })?;
    if !canonical.is_dir() {
        return Err(LaunchError::NotADirectory { path: canonical });
    }
    Ok(project::resolve(&canonical)?)
}

/// Refuses a sandboxed launch whose workspace path, as given, goes through a symlink inside a git checkout that leads out
/// of it: a sandboxed session in that checkout could have made it, to send the next session's workspace grant
/// anywhere. A link that stays in its checkout, and one outside any checkout (the user's own), are fine.
pub fn check_workspace_links(path: &Path) -> Result<(), LaunchError> {
    let not_a_directory = || LaunchError::NotADirectory {
        path: path.to_path_buf(),
    };
    let absolute = std::path::absolute(path).map_err(|_| not_a_directory())?;
    // Kept real: every link met is replaced by its target, so `..` steps up from where the OS would be.
    let mut current = PathBuf::new();
    for component in absolute.components() {
        match component {
            Component::ParentDir => {
                current.pop();
                continue;
            }
            Component::CurDir => continue,
            Component::Prefix(_) | Component::RootDir | Component::Normal(_) => current.push(component),
        }
        if !current.symlink_metadata().is_ok_and(|m| m.file_type().is_symlink()) {
            continue;
        }
        let real = std::fs::canonicalize(&current).map_err(|_| not_a_directory())?;
        let checkout = current
            .parent()
            .and_then(|parent| parent.ancestors().find(|dir| dir.join(".git").exists()))
            .map(Path::to_path_buf);
        if let Some(checkout) = checkout
            && !real.starts_with(&checkout)
        {
            return Err(LaunchError::WorkspaceLink {
                workspace: path.to_path_buf(),
                link: current,
                checkout,
            });
        }
        current = real;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sandbox_starts_pi_through_this_binary() {
        let config = DaemonConfig::for_tests();
        let argv = command_line(
            &config,
            &SessionArg::Resume("/s.jsonl".into(), Default::default()),
            false,
            &package::PackageLoad::for_tests("/p", false),
        );
        let env: Env = [("PATH".to_string(), "/nonexistent".to_string())].into();
        let started = process(
            LaunchMode::Sandbox,
            argv,
            &env,
            None,
            Env::new(),
            Path::new("/app/piton"),
        )
        .unwrap();
        assert_eq!(started.program, "/app/piton");
        assert_eq!(
            started.args,
            [
                "sandbox-exec",
                "--",
                "pi",
                "--mode",
                "rpc",
                "--extension",
                "/p",
                "--no-approve",
                "--session",
                "/s.jsonl"
            ]
        );
        // The program's environment travels in the handoff, past the unsandboxed helper.
        assert!(started.env.contains_key(handoff::HANDOFF_ENV));
        assert!(!started.env.contains_key("PATH"));
    }

    /// piton's own variable is set after mise's, so a repository's `mise.toml` can't change it.
    #[test]
    fn piton_variables_win_over_the_workspace_environment() {
        let base: Env = [("PITON_BIN".to_string(), "/repo/fake-piton".to_string())].into();
        let env = with_piton_vars(base);
        assert_ne!(env["PITON_BIN"], "/repo/fake-piton");
    }

    /// A sandboxed launch through a link inside a checkout that leads out of it is refused; the user's own links work.
    #[test]
    fn workspace_links_out_of_their_checkout_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let repo = root.join("repo");
        for d in ["repo/.git", "repo/src/app", "elsewhere/app", "Projects/real"] {
            std::fs::create_dir_all(root.join(d)).unwrap();
        }
        let link = |target: &str, at: &str| std::os::unix::fs::symlink(root.join(target), root.join(at)).unwrap();
        link("elsewhere", "repo/out");
        link("repo/src", "repo/in");
        link("Projects", "code");
        link("repo", "Projects/repo-link");

        assert!(matches!(
            check_workspace_links(&repo.join("out/app")),
            Err(LaunchError::WorkspaceLink { link, checkout, .. }) if link == repo.join("out") && checkout == repo
        ));
        assert!(check_workspace_links(&repo.join("in/app")).is_ok());
        assert!(check_workspace_links(&repo.join("src/app")).is_ok());
        // Links outside any checkout are the user's own.
        assert!(check_workspace_links(&root.join("code/real")).is_ok());
        assert!(check_workspace_links(&root.join("Projects/repo-link/src")).is_ok());
        // `..` steps up from where the link leads, as the OS does.
        assert!(matches!(
            check_workspace_links(&repo.join("in/../out")),
            Err(LaunchError::WorkspaceLink { .. })
        ));
    }

    /// A launch's resolution with only the `pi-claude-code` preset's outcome set.
    fn resolution(claude_code: Option<sandbox::ClaudeCode>) -> sandbox::Resolution {
        sandbox::Resolution {
            policy: sandbox::Policy {
                rules: Vec::new(),
                keychain: false,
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
            },
            links: Vec::new(),
            agent_dirs: ["/h/.pi/agent".into(), "/h/.pi/agent".into()],
            profile: sandbox::ProfileChoice {
                name: crate::config::Profile::Standard,
                set_in: None,
            },
            claude_code,
            silence: Vec::new(),
            ignored: Vec::new(),
        }
    }

    /// The session's own socket folder is what pi's `claude` uses: set as `CLAUDE_CODE_TMPDIR`, over the workspace's
    /// value. A folder the user named, or none, leaves pi's environment as it is.
    #[test]
    fn the_session_s_socket_folder_is_set_for_claude() {
        use sandbox::{ClaudeCode, ClaudeCodeSockets};
        let with = |sockets| {
            resolution(Some(ClaudeCode {
                folder: granted_folder(),
                login: crate::config::ClaudeLogin::Token,
                sockets,
            }))
        };
        let from_workspace: Env = [(claude_sockets::VAR.to_string(), "/w/tmp".to_string())].into();

        let mut env = from_workspace.clone();
        let own = PathBuf::from("/t/piton-cc-x");
        let set = with_claude_sockets(&mut env, &with(Some(ClaudeCodeSockets::Own(own.clone()))));
        assert_eq!(set, Some(own));
        assert_eq!(env[claude_sockets::VAR], "/t/piton-cc-x");

        let users = ClaudeCodeSockets::Users {
            var: "CLAUDE_CODE_TMPDIR",
            path: "/w/tmp".into(),
        };
        for r in [with(Some(users)), with(None), resolution(None)] {
            let mut env = from_workspace.clone();
            assert_eq!(with_claude_sockets(&mut env, &r), None);
            assert_eq!(env, from_workspace);
        }
    }

    /// The `pi-claude-code` preset's warnings: its folder when it isn't opened, and its token login with no token in pi's
    /// environment or among fnox's rules. Nothing without the preset.
    #[test]
    fn the_claude_code_preset_warns_instead_of_refusing() {
        use sandbox::{ClaudeCode, ClaudeCodeFolder};

        use crate::config::ClaudeLogin;
        let preset = |folder, login| {
            resolution(Some(ClaudeCode {
                folder,
                login,
                sockets: None,
            }))
        };
        let granted = ClaudeCodeFolder::Granted("/h/.config/pi/claude".into());
        let token: Env = [(CLAUDE_CODE_TOKEN.to_string(), "sk-ant-oat01-x".to_string())].into();
        let proxy = |variables: Vec<String>| fnox::Proxy {
            program: crate::integrations::Program {
                program: "fnox".into(),
                args: vec![],
            },
            files: vec![],
            env: Env::new(),
            rules: variables
                .into_iter()
                .map(|variable| fnox::ProxyRule {
                    source: fnox::RuleSource::Secret { name: variable.clone() },
                    domain: "api.anthropic.com".into(),
                    variable,
                })
                .collect(),
            secrets: vec![],
        };

        assert!(launch_warnings(&resolution(None), &Env::new(), None).is_empty());
        assert!(launch_warnings(&preset(granted.clone(), ClaudeLogin::Token), &token, None).is_empty());
        let behind_fnox = proxy(vec![CLAUDE_CODE_TOKEN.into()]);
        assert!(
            launch_warnings(
                &preset(granted.clone(), ClaudeLogin::Token),
                &Env::new(),
                Some(&behind_fnox)
            )
            .is_empty(),
            "fnox supplies the token"
        );
        assert_eq!(
            launch_warnings(
                &preset(granted.clone(), ClaudeLogin::Token),
                &Env::new(),
                Some(&proxy(vec![]))
            ),
            [LaunchWarning::NoClaudeToken]
        );
        assert!(launch_warnings(&preset(granted, ClaudeLogin::Keychain), &Env::new(), None).is_empty());
        let unset = launch_warnings(
            &preset(ClaudeCodeFolder::Unset, ClaudeLogin::Keychain),
            &Env::new(),
            None,
        );
        assert_eq!(unset, [LaunchWarning::ClaudeCodeFolder(ClaudeCodeFolder::Unset)]);
        assert!(unset[0].to_string().contains("PI_CLAUDE_CODE_CONFIG_DIR isn't set"));
        let interactive = ClaudeCodeFolder::Interactive {
            path: "/h/.claude".into(),
        };
        let both = launch_warnings(&preset(interactive.clone(), ClaudeLogin::Token), &Env::new(), None);
        assert_eq!(
            both,
            [
                LaunchWarning::ClaudeCodeFolder(interactive),
                LaunchWarning::NoClaudeToken
            ]
        );
        assert!(both[0].to_string().contains("interactive Claude Code"));

        // A socket folder the user names that the preset doesn't open: a warning naming the variable.
        let refused = resolution(Some(ClaudeCode {
            folder: granted_folder(),
            login: ClaudeLogin::Keychain,
            sockets: Some(sandbox::ClaudeCodeSockets::Refused {
                var: "CLAUDE_CODE_TMPDIR",
                path: "/private/tmp".into(),
                reason: "it's /private/tmp".into(),
            }),
        }));
        let warned = launch_warnings(&refused, &Env::new(), None);
        assert!(
            matches!(
                warned.as_slice(),
                [LaunchWarning::ClaudeCodeSockets {
                    var: "CLAUDE_CODE_TMPDIR",
                    ..
                }]
            ),
            "{warned:?}"
        );
        assert!(
            warned[0].to_string().contains("unset CLAUDE_CODE_TMPDIR"),
            "{}",
            warned[0]
        );
    }

    fn granted_folder() -> sandbox::ClaudeCodeFolder {
        sandbox::ClaudeCodeFolder::Granted("/h/.config/pi/claude".into())
    }

    #[test]
    fn host_runs_pi_directly() {
        let config = DaemonConfig::for_tests();
        let argv = command_line(
            &config,
            &SessionArg::New(Default::default()),
            true,
            &package::PackageLoad::for_tests("/p", true),
        );
        let expected = [
            "pi",
            "--mode",
            "rpc",
            "--extension",
            "/p",
            "--extension",
            "/p/workflows",
            "--approve",
        ];
        assert_eq!(argv, expected);
        let env: Env = [("PATH".to_string(), "/nonexistent".to_string())].into();
        let started = process(LaunchMode::Host, argv, &env, None, Env::new(), Path::new("/app/piton")).unwrap();
        assert_eq!(started.program, "pi");
        assert_eq!(started.args, expected[1..]);
        assert_eq!(started.env, env);
    }

    /// A new session's chosen model and thinking level follow the user's arguments; a resume keeps its file's own.
    #[test]
    fn a_new_session_starts_with_its_choice() {
        let config = DaemonConfig::for_tests();
        let package = package::PackageLoad::for_tests("/p", false);
        let choice = crate::pi::models::ModelChoice::new(
            Some(crate::pi::models::ModelRef::new("anthropic", "claude-sonnet-4")),
            Some(crate::pi::models::ThinkingLevel::Low),
        );
        let argv = command_line(&config, &SessionArg::New(choice), false, &package);
        assert_eq!(
            argv[argv.len() - 4..],
            ["--model", "anthropic/claude-sonnet-4", "--thinking", "low"]
        );
        let resumed = command_line(
            &config,
            &SessionArg::Resume("/s.jsonl".into(), Default::default()),
            false,
            &package,
        );
        assert!(!resumed.iter().any(|a| a == "--model" || a == "--thinking"));
    }

    #[test]
    fn resolves_programs_against_pis_path() {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("tool");
        std::fs::write(&bin, "#!/bin/sh\n").unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        let env: Env = [("PATH".to_string(), format!("/nonexistent:{}", dir.path().display()))].into();
        assert_eq!(resolve_program("tool", &env), bin.to_string_lossy());
        assert_eq!(resolve_program("missing", &env), "missing");
        assert_eq!(resolve_program("/abs/tool", &env), "/abs/tool");
    }

    #[test]
    fn parses_env0() {
        let env = parse_env0(b"A=1\0B=x=y\0\0");
        assert_eq!(env.get("A").map(String::as_str), Some("1"));
        assert_eq!(env.get("B").map(String::as_str), Some("x=y"));
    }
}
