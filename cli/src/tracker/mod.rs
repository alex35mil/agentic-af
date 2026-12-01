//! A project's tracker, read for the apps' creation route: its open items (not Done or Canceled) that no worker of the
//! project is for yet, as one list per request (the first ones by Priority, or the most recently created) or a search.
//! The tracker's server selects, sorts, and limits: each request is one round trip returning one page per list it asks
//! for, never a full read. Read fresh on each request, with the credential the tracker's MCP registration names
//! ([`credential`]), from the GitHub Project ([`github`]) or Linear team ([`linear`]) of the workspace's nearest
//! `[tracker]`, as long as the workspace uses workflows.
//!
//! The credential's value lives only for the request: it's never cached, stored, logged, or part of an error or reply.

mod credential;
mod forge;
mod github;
mod http;
mod linear;
mod rank;

use std::path::PathBuf;

use serde::Serialize;

pub use self::credential::CredentialError;
use crate::config::{
    Role, RoleOff, Workflows,
    tables::tracker::{StatusValues, TrackerProvider},
};

/// How many items each list holds.
pub const LIST_LIMIT: usize = 10;
/// How many items a search returns.
pub const SEARCH_LIMIT: usize = 20;

/// What the creation route gets from a workspace's tracker and forge, for a list or a search. Serialized with
/// `state`: `workflows_off` (with the file that turned them off), `no_tracker` (neither role is on; `reason` is the
/// tracker's: `absent`, or `disabled` with its `path`), or `ready` with the tracker's provider (absent with only a
/// forge), the items (the tracker's, then the forge's incoming pull requests), and the roles that failed, each read on
/// its own.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Listing {
    WorkflowsOff {
        path: PathBuf,
    },
    NoTracker(RoleOff),
    Ready {
        #[serde(skip_serializing_if = "Option::is_none")]
        provider: Option<Provider>,
        items: Vec<Item>,
        #[serde(skip_serializing_if = "Vec::is_empty")]
        problems: Vec<RoleProblem>,
    },
}

/// A role that couldn't be read while the other one was.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RoleProblem {
    pub role: ListedRole,
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ListedRole {
    Tracker,
    Forge,
}

/// Which list: the apps show each as a tab and ask for it when the tab opens.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum List {
    /// By Priority (unset last), then the tracker's manual order.
    Priority,
    /// Newest first.
    Recent,
}

/// How long each step of a request took, for the daemon's log. A step that didn't run is none.
#[derive(Debug, Clone, Copy, Default)]
pub struct Timings {
    /// Configuration and trust.
    pub config: Option<std::time::Duration>,
    /// The project's workers' items.
    pub workers: Option<std::time::Duration>,
    /// The credential: fnox's rules and `fnox get`, or the session's environment.
    pub credential: Option<std::time::Duration>,
    /// The tracker's round trips.
    pub tracker: Option<std::time::Duration>,
}

impl std::fmt::Display for Timings {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let steps = [
            ("config", self.config),
            ("workers", self.workers),
            ("credential", self.credential),
            ("tracker", self.tracker),
        ];
        let shown: Vec<String> = steps
            .iter()
            .filter_map(|(name, d)| d.map(|d| format!("{name} {}ms", d.as_millis())))
            .collect();
        f.write_str(&shown.join(", "))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Provider {
    Github,
    Linear,
}

/// One open item: a GitHub issue, or a Linear issue or Project.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Item {
    /// Stable identity, as a worker's `item_id` records it: `github:<owner>/<repo>#<n>`, `linear:issue:<uuid>`,
    /// `linear:project:<uuid>`.
    pub id: String,
    /// `#12` or `ENG-12`; none for a Linear Project.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    pub title: String,
    pub url: String,
    pub kind: ItemKind,
    pub status: Status,
    /// The configured Priority option (GitHub), or Linear's own priority name; none when unset.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<String>,
    /// ISO 8601, UTC, as the tracker reports it.
    pub created_at: String,
    /// The first prompt starting work on it begins with (`prompt_for`).
    pub prompt: String,
}

/// What starting the item would make: an Epic, a Task (with its parent), an incoming pull request's review, or, on a
/// tracker with no Epic Kind label, top-level work that can't be told apart.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ItemKind {
    Epic,
    Task { parent: Parent },
    PullRequest,
    Unclassified,
}

/// The first prompt that starts work on an item: its workflow command, its reference, and its title, with a trailing
/// space for anything the user adds. An unclassified item gets no command: the agent reads it and picks the workflow.
/// The one rule for every client (Neovim's queue moves onto it with #475).
pub fn prompt_for(kind: &ItemKind, reference: Option<&str>, title: &str) -> String {
    let subject = match reference {
        Some(reference) => format!("{reference} {title}"),
        None => title.to_string(),
    };
    match kind {
        ItemKind::Epic => format!("/epic {subject} "),
        ItemKind::Task { .. } => format!("/task {subject} "),
        ItemKind::PullRequest => format!("/pr {subject} "),
        ItemKind::Unclassified => format!("{subject} "),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Parent {
    Epic {
        #[serde(skip_serializing_if = "Option::is_none")]
        reference: Option<String>,
        title: String,
    },
    None,
}

/// An item's Status. Serialized with `state`: `set` with the tracker's own `name` and the open `lifecycle` value it
/// maps to in the configuration (absent when it maps to none), or `unset` (a GitHub Project item with no Status).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Status {
    Set {
        name: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        lifecycle: Option<OpenLifecycle>,
    },
    Unset,
}

/// The lifecycle values an open item can have.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum OpenLifecycle {
    Backlog,
    Todo,
    InProgress,
    InReview,
}

/// Where a Status name stands in the configured lifecycle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Lifecycle {
    Open(OpenLifecycle),
    Closed,
    /// A Status the configuration doesn't name: open, unless the tracker's own state says it's closed.
    Unmapped,
}

impl Lifecycle {
    fn of(name: &str, values: &StatusValues) -> Self {
        let is = |value: &crate::config::tables::integration::Text| value.as_str() == name;
        if is(&values.done) || is(&values.canceled) {
            Lifecycle::Closed
        } else if is(&values.backlog) {
            Lifecycle::Open(OpenLifecycle::Backlog)
        } else if is(&values.todo) {
            Lifecycle::Open(OpenLifecycle::Todo)
        } else if is(&values.in_progress) {
            Lifecycle::Open(OpenLifecycle::InProgress)
        } else if is(&values.in_review) {
            Lifecycle::Open(OpenLifecycle::InReview)
        } else {
            Lifecycle::Unmapped
        }
    }

    /// The item's status, or none when it's closed.
    fn status(name: &str, values: &StatusValues) -> Option<Status> {
        match Lifecycle::of(name, values) {
            Lifecycle::Closed => None,
            Lifecycle::Open(lifecycle) => Some(Status::Set {
                name: name.to_string(),
                lifecycle: Some(lifecycle),
            }),
            Lifecycle::Unmapped => Some(Status::Set {
                name: name.to_string(),
                lifecycle: None,
            }),
        }
    }
}

/// Why a workspace's tracker couldn't be read.
#[derive(Debug, thiserror::Error)]
pub enum TrackerError {
    #[error(transparent)]
    Workspace(#[from] crate::launch::LaunchError),
    #[error(transparent)]
    Config(#[from] crate::config::ConfigError),
    #[error(transparent)]
    Credential(#[from] CredentialError),
    #[error(transparent)]
    Http(#[from] http::HttpError),
    #[error("{0}")]
    NotFound(String),
    #[error("can't read the project's workers: {0}")]
    Workers(String),
}

/// What reading a tracker needs from the daemon.
pub struct Context<'a> {
    pub config: &'a crate::config::DaemonConfig,
    pub integrations: &'a crate::integrations::Integrations,
    /// The daemon's base environment: what a launch's environment starts from.
    pub base_env: &'a crate::launch::Env,
    /// The user's trust decision for the workspace's repository.
    pub trust: &'a (
            dyn Fn(&crate::project::Workspace) -> Result<crate::trust::TrustState, crate::launch::LaunchError>
                + Send
                + Sync
        ),
}

/// What a request reads from its workspace: nothing to read, or the roles that are on, each with its credential (or
/// why it can't be read).
enum Target {
    WorkflowsOff(PathBuf),
    NoTracker(RoleOff),
    Roles(Box<Roles>),
}

/// The roles that are on, each ready to read or why it can't be.
struct Roles {
    tracker: Option<Result<Connection, TrackerError>>,
    forge: Option<Result<ForgeConnection, TrackerError>>,
}

/// A tracker ready to read, and the item IDs of the project's workers, which no reply lists.
struct Connection {
    tracker: TrackerProvider,
    client: http::Client,
    active: Vec<String>,
}

/// A forge ready to read.
struct ForgeConnection {
    forge: crate::config::tables::forge::GitHubForge,
    client: http::Client,
}

/// Runs `step`, adding its time to `slot`.
async fn timed<T>(slot: &mut Option<std::time::Duration>, step: impl std::future::Future<Output = T>) -> T {
    let started = std::time::Instant::now();
    let out = step.await;
    *slot = Some(slot.unwrap_or_default() + started.elapsed());
    out
}

async fn target(
    context: &Context<'_>,
    workspace: &std::path::Path,
    timings: &mut Timings,
) -> Result<Target, TrackerError> {
    let (workspace, trust, resolved) = timed(&mut timings.config, async {
        let workspace = crate::launch::resolve_workspace(workspace)?;
        let trust = (context.trust)(&workspace)?;
        let resolved = crate::config::resolve(
            &workspace,
            &context.config.paths,
            crate::config::Runtime::Host,
            &trust.filter(),
        )?;
        Ok::<_, TrackerError>((workspace, trust, resolved))
    })
    .await?;
    match resolved.workflows? {
        Workflows::Off { path } => return Ok(Target::WorkflowsOff(path)),
        Workflows::On => {}
    }
    let tracker = resolved.tracker?;
    let forge = match resolved.forge? {
        Role::On {
            config: crate::config::tables::forge::ForgeProvider::GitHub(github),
            ..
        } => Some(github),
        Role::Off(_) => None,
    };
    let tracker = match (tracker, &forge) {
        (Role::Off(off), None) => return Ok(Target::NoTracker(off)),
        (Role::Off(_), Some(_)) => None,
        (Role::On { config, .. }, _) => Some(config),
    };
    let servers = match trust.pi_trusts() {
        true => resolved.mcp?,
        false => resolved.mcp_global?,
    };
    let tracker = match tracker {
        None => None,
        Some(tracker) => Some(
            async {
                let (host, server) = match &tracker {
                    TrackerProvider::GitHub(github) => (github::HOST, github.mcp_server.as_str()),
                    TrackerProvider::Linear(linear) => (linear::HOST, linear.mcp_server.as_str()),
                };
                let active = timed(&mut timings.workers, async {
                    crate::project::worker_item_ids(workspace.source())
                        .map_err(|e| TrackerError::Workers(e.to_string()))
                })
                .await?;
                let secret = timed(
                    &mut timings.credential,
                    credential::resolve(context, &workspace, &trust.filter(), &servers, server, host),
                )
                .await?;
                let client = http::Client::new(secret, http::Endpoints::default())?;
                Ok(Connection {
                    tracker,
                    client,
                    active,
                })
            }
            .await,
        ),
    };
    let forge = match forge {
        None => None,
        Some(forge) => Some(
            async {
                let secret = timed(
                    &mut timings.credential,
                    credential::resolve(
                        context,
                        &workspace,
                        &trust.filter(),
                        &servers,
                        forge.mcp_server.as_str(),
                        github::HOST,
                    ),
                )
                .await?;
                let client = http::Client::new(secret, http::Endpoints::default())?;
                Ok(ForgeConnection { forge, client })
            }
            .await,
        ),
    };
    Ok(Target::Roles(Box::new(Roles { tracker, forge })))
}

/// The tracker's part and the forge's part of a reply, each read on its own: a role that fails is a problem next to
/// the other's items; both failing is the tracker's error.
async fn read_roles(
    tracker: Option<Result<Connection, TrackerError>>,
    forge: Option<Result<ForgeConnection, TrackerError>>,
    timings: &mut Timings,
    read_tracker: impl AsyncFnOnce(&Connection) -> Result<Vec<Item>, TrackerError>,
    read_forge: impl AsyncFnOnce(&ForgeConnection) -> Result<Vec<Item>, TrackerError>,
) -> Result<Listing, TrackerError> {
    let provider = match &tracker {
        Some(Ok(Connection {
            tracker: TrackerProvider::GitHub(_),
            ..
        })) => Some(Provider::Github),
        Some(Ok(Connection {
            tracker: TrackerProvider::Linear(_),
            ..
        })) => Some(Provider::Linear),
        Some(Err(_)) | None => None,
    };
    let tracked = match tracker {
        None => None,
        Some(Ok(connection)) => Some(timed(&mut timings.tracker, read_tracker(&connection)).await),
        Some(Err(e)) => Some(Err(e)),
    };
    let pulled = match forge {
        None => None,
        Some(Ok(connection)) => Some(timed(&mut timings.tracker, read_forge(&connection)).await),
        Some(Err(e)) => Some(Err(e)),
    };
    let mut items = Vec::new();
    let mut problems = Vec::new();
    let mut failed = None;
    let mut read = false;
    for (role, part) in [(ListedRole::Tracker, tracked), (ListedRole::Forge, pulled)] {
        match part {
            None => {}
            Some(Ok(part)) => {
                read = true;
                items.extend(part);
            }
            Some(Err(e)) => {
                problems.push(RoleProblem {
                    role,
                    message: e.to_string(),
                });
                failed.get_or_insert(e);
            }
        }
    }
    match (read, failed) {
        // Every role that's on failed: the first one's error.
        (false, Some(e)) => Err(e),
        (true, Some(_) | None) | (false, None) => Ok(Listing::Ready {
            provider,
            items,
            problems,
        }),
    }
}

/// One list of `workspace`'s tracker's open items, and on Recent its forge's incoming pull requests, with the time each
/// step took (also when it failed).
pub async fn list(
    context: &Context<'_>,
    workspace: &std::path::Path,
    list: List,
) -> (Result<Listing, TrackerError>, Timings) {
    let mut timings = Timings::default();
    let result = async {
        let (tracker, forge) = match target(context, workspace, &mut timings).await? {
            Target::WorkflowsOff(path) => return Ok(Listing::WorkflowsOff { path }),
            Target::NoTracker(off) => return Ok(Listing::NoTracker(off)),
            Target::Roles(roles) => (roles.tracker, roles.forge),
        };
        // Pull requests are newest first: they join the Recent list.
        let forge = match list {
            List::Recent => forge,
            List::Priority => None,
        };
        read_roles(
            tracker,
            forge,
            &mut timings,
            async |c: &Connection| match &c.tracker {
                TrackerProvider::GitHub(config) => github::list(&c.client, config, list, &c.active).await,
                TrackerProvider::Linear(config) => linear::list(&c.client, config, list, &c.active).await,
            },
            async |c: &ForgeConnection| forge::recent(&c.client, &c.forge).await,
        )
        .await
    }
    .await;
    (result, timings)
}

/// The open items of `workspace`'s tracker and the incoming pull requests of its forge that `query` finds: the item a
/// reference names, or a text search; with the time each step took.
pub async fn search(
    context: &Context<'_>,
    workspace: &std::path::Path,
    query: &str,
) -> (Result<Listing, TrackerError>, Timings) {
    let mut timings = Timings::default();
    let result = async {
        let (tracker, forge) = match target(context, workspace, &mut timings).await? {
            Target::WorkflowsOff(path) => return Ok(Listing::WorkflowsOff { path }),
            Target::NoTracker(off) => return Ok(Listing::NoTracker(off)),
            Target::Roles(roles) => (roles.tracker, roles.forge),
        };
        let query = query.trim();
        read_roles(
            tracker,
            forge,
            &mut timings,
            async |c: &Connection| match &c.tracker {
                TrackerProvider::GitHub(config) => github::search(&c.client, config, query, &c.active).await,
                TrackerProvider::Linear(config) => linear::search(&c.client, config, query, &c.active).await,
            },
            async |c: &ForgeConnection| forge::search(&c.client, &c.forge, query).await,
        )
        .await
    }
    .await;
    (result, timings)
}

#[cfg(test)]
mod tests;
