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
pub mod live;
mod query;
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
    /// The project's worker for it, when it has one: only an exact lookup (a reference, a link) lists such an item;
    /// the lists and text searches leave it out.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worker: Option<PathBuf>,
    /// Its page on the configured GitHub Project board, when it's on the board: read with the item, so a client shows
    /// it without asking again. None for a Linear item (its `url` is its only page).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub board_url: Option<String>,
}

/// The board page of a GitHub Project item: the Project with the item's pane open.
pub fn board_url(project: &crate::config::tables::tracker::GitHubProject, item_id: u64) -> String {
    let owner = match project.owner_type {
        crate::config::tables::tracker::OwnerType::User => "users",
        crate::config::tables::tracker::OwnerType::Org => "orgs",
    };
    format!(
        "https://github.com/{owner}/{}/projects/{}?pane=issue&itemId={item_id}",
        project.owner.as_str(),
        project.number
    )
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
    /// The workers the daemon recorded for a source checkout: which items already have one.
    pub workers: &'a (dyn Fn(&std::path::Path) -> Vec<crate::relations::WorkerRow> + Send + Sync),
}

/// What a request reads from its workspace: nothing to read, or the roles that are on, each with its credential (or
/// why it can't be read).
enum Target {
    WorkflowsOff(PathBuf),
    NoTracker(RoleOff),
    Roles(Box<Roles>),
}

/// The roles that are on, each ready to read or why it can't be, and the project's workers' items.
struct Roles {
    tracker: Option<Result<Connection, TrackerError>>,
    forge: Option<Result<ForgeConnection, TrackerError>>,
    workers: Vec<crate::project::WorkerItem>,
}

/// A tracker ready to read, and the item IDs of the project's workers, which no reply lists.
struct Connection {
    tracker: TrackerProvider,
    client: http::Client,
    active: Vec<String>,
}

/// A forge ready to read, and the GitHub Project board its pull requests may be on (a GitHub tracker's): a pull
/// request on it gets its board page.
struct ForgeConnection {
    forge: crate::config::tables::forge::GitHubForge,
    board: Option<crate::config::tables::tracker::GitHubProject>,
    client: http::Client,
}

/// The MCP server a tracker is read and written through.
fn tracker_server(tracker: &TrackerProvider) -> &str {
    match tracker {
        TrackerProvider::GitHub(github) => github.mcp_server.as_str(),
        TrackerProvider::Linear(linear) => linear.mcp_server.as_str(),
    }
}

/// The MCP servers the workspace's tracker and forge go through (their `mcp_server`), for the roles that are on: a
/// write through one of them may change its item or pull requests. Empty when workflows are off or neither role is.
pub fn role_servers(context: &Context<'_>, workspace: &std::path::Path) -> Result<Vec<String>, TrackerError> {
    let workspace = crate::launch::resolve_workspace(workspace)?;
    let trust = (context.trust)(&workspace)?;
    let resolved = crate::config::resolve(
        &workspace,
        &context.config.paths,
        crate::config::Runtime::Host,
        &trust.filter(),
    )?;
    match resolved.workflows? {
        Workflows::Off { .. } => return Ok(Vec::new()),
        Workflows::On => {}
    }
    let mut servers = Vec::new();
    match resolved.tracker? {
        Role::On { config, .. } => servers.push(tracker_server(&config).to_string()),
        Role::Off(_) => {}
    }
    match resolved.forge? {
        Role::On {
            config: crate::config::tables::forge::ForgeProvider::GitHub(github),
            ..
        } => servers.push(github.mcp_server.as_str().to_string()),
        Role::Off(_) => {}
    }
    servers.dedup();
    Ok(servers)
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
    let board = match &tracker {
        Some(TrackerProvider::GitHub(github)) => Some(github.project.clone()),
        Some(TrackerProvider::Linear(_)) | None => None,
    };
    let servers = match trust.pi_trusts() {
        true => resolved.mcp?,
        false => resolved.mcp_global?,
    };
    let workers = timed(&mut timings.workers, async {
        Ok::<_, TrackerError>(crate::project::worker_items(&(context.workers)(workspace.source())))
    })
    .await?;
    let mut active: Vec<String> = workers.iter().map(|w| w.item_id.clone()).collect();
    active.sort();
    active.dedup();
    let tracker = match tracker {
        None => None,
        Some(tracker) => Some(
            async {
                let host = match &tracker {
                    TrackerProvider::GitHub(_) => github::HOST,
                    TrackerProvider::Linear(_) => linear::HOST,
                };
                let server = tracker_server(&tracker);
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
                Ok(ForgeConnection { forge, board, client })
            }
            .await,
        ),
    };
    Ok(Target::Roles(Box::new(Roles {
        tracker,
        forge,
        workers,
    })))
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
            async |c: &ForgeConnection| forge::recent(&c.client, &c.forge, c.board.as_ref()).await,
        )
        .await
    }
    .await;
    (result, timings)
}

/// The open items of `workspace`'s tracker and the incoming pull requests of its forge that `query` finds, with the time
/// each step took: the item a reference (`#12`, `ENG-12`) or a pasted link names, or a text search. Naming one item
/// finds it even when a worker is for it (`Item::worker` says which); a text search leaves such items out. A link to
/// another repository or team than the project's tracker and forge is refused, saying so.
pub async fn search(
    context: &Context<'_>,
    workspace: &std::path::Path,
    query: &str,
) -> (Result<Listing, TrackerError>, Timings) {
    let mut timings = Timings::default();
    let result = async {
        let roles = match target(context, workspace, &mut timings).await? {
            Target::WorkflowsOff(path) => return Ok(Listing::WorkflowsOff { path }),
            Target::NoTracker(off) => return Ok(Listing::NoTracker(off)),
            Target::Roles(roles) => *roles,
        };
        let Roles {
            tracker,
            forge,
            workers,
        } = roles;
        let listing = match query::parse(query) {
            query::Query::Text(text) => {
                read_roles(
                    tracker,
                    forge,
                    &mut timings,
                    async |c: &Connection| match &c.tracker {
                        // A reference names one item: found with or without a worker.
                        TrackerProvider::GitHub(config) => {
                            let active = if github::reference(text).is_some() {
                                &[][..]
                            } else {
                                &c.active
                            };
                            github::search(&c.client, config, text, active).await
                        }
                        TrackerProvider::Linear(config) => {
                            let active = if linear::reference(text).is_some() {
                                &[][..]
                            } else {
                                &c.active
                            };
                            linear::search(&c.client, config, text, active).await
                        }
                    },
                    async |c: &ForgeConnection| forge::search(&c.client, &c.forge, c.board.as_ref(), text).await,
                )
                .await?
            }
            query::Query::Link(link) => {
                // A board item's link names the item only: the board says which issue or pull request it is.
                let link = match link {
                    query::Link::GitHubBoardItem(item) => {
                        let resolved = timed(&mut timings.tracker, resolve_board_item(&tracker, &forge, &item)).await?;
                        resolved.ok_or_else(|| {
                            TrackerError::NotFound(format!(
                                "{} isn't an issue or pull request on this project's board",
                                query::Link::GitHubBoardItem(item.clone()).describe()
                            ))
                        })?
                    }
                    query::Link::GitHub { .. } | query::Link::LinearIssue(_) | query::Link::LinearProject(_) => link,
                };
                if !takes(&tracker, &forge, &link) {
                    return Err(TrackerError::NotFound(format!(
                        "{} isn't in this project's tracker or forge",
                        link.describe()
                    )));
                }
                read_roles(
                    tracker,
                    forge,
                    &mut timings,
                    async |c: &Connection| look_up_tracker(c, &link).await,
                    async |c: &ForgeConnection| look_up_forge(c, &link).await,
                )
                .await?
            }
        };
        Ok(with_workers(listing, &workers))
    }
    .await;
    (result, timings)
}

/// The issue or pull request a board item is, read with the role whose board it's on: the GitHub tracker's Project, or
/// the forge's (a GitHub tracker's board). None when neither has that board, or the board has no such item.
async fn resolve_board_item(
    tracker: &Option<Result<Connection, TrackerError>>,
    forge: &Option<Result<ForgeConnection, TrackerError>>,
    item: &query::BoardItem,
) -> Result<Option<query::Link>, TrackerError> {
    let tracker_client = match tracker {
        Some(Ok(Connection {
            tracker: TrackerProvider::GitHub(config),
            client,
            ..
        })) if item.on(&config.project) => Some(client),
        Some(Ok(_)) | Some(Err(_)) | None => None,
    };
    let forge_client = match forge {
        Some(Ok(ForgeConnection {
            board: Some(board),
            client,
            ..
        })) if item.on(board) => Some(client),
        Some(Ok(_)) | Some(Err(_)) | None => None,
    };
    match tracker_client.or(forge_client) {
        Some(client) => github::board_item(client, item).await,
        None => Ok(None),
    }
}

/// Whether a role that's on can read `link`: its provider and its repository or team. A role whose connection failed
/// may: its error is the reply.
fn takes(
    tracker: &Option<Result<Connection, TrackerError>>,
    forge: &Option<Result<ForgeConnection, TrackerError>>,
    link: &query::Link,
) -> bool {
    let tracker_takes = match tracker {
        None => false,
        Some(Err(_)) => true,
        Some(Ok(c)) => tracker_takes(&c.tracker, link),
    };
    let forge_takes = match forge {
        None => false,
        Some(Err(_)) => true,
        Some(Ok(c)) => forge_takes(&c.forge, link),
    };
    tracker_takes || forge_takes
}

fn tracker_takes(tracker: &TrackerProvider, link: &query::Link) -> bool {
    match (tracker, link) {
        (
            TrackerProvider::GitHub(config),
            query::Link::GitHub {
                repository,
                kind: query::GitHubKind::Issue | query::GitHubKind::Either,
                ..
            },
        ) => repository.eq_ignore_ascii_case(&github::repository(config)),
        (TrackerProvider::Linear(_), query::Link::LinearIssue(_) | query::Link::LinearProject(_)) => true,
        (
            TrackerProvider::GitHub(_),
            query::Link::GitHub {
                kind: query::GitHubKind::PullRequest,
                ..
            }
            | query::Link::LinearIssue(_)
            | query::Link::LinearProject(_),
        )
        | (TrackerProvider::Linear(_), query::Link::GitHub { .. })
        // Resolved to its issue or pull request before this asks.
        | (_, query::Link::GitHubBoardItem(_)) => false,
    }
}

fn forge_takes(forge: &crate::config::tables::forge::GitHubForge, link: &query::Link) -> bool {
    match link {
        query::Link::GitHub {
            repository,
            kind: query::GitHubKind::PullRequest | query::GitHubKind::Either,
            ..
        } => repository.eq_ignore_ascii_case(&forge::repository(forge)),
        query::Link::GitHub {
            kind: query::GitHubKind::Issue,
            ..
        }
        | query::Link::GitHubBoardItem(_)
        | query::Link::LinearIssue(_)
        | query::Link::LinearProject(_) => false,
    }
}

/// The tracker's item a link names, with or without a worker; none when this tracker doesn't take it.
async fn look_up_tracker(c: &Connection, link: &query::Link) -> Result<Vec<Item>, TrackerError> {
    if !tracker_takes(&c.tracker, link) {
        return Ok(Vec::new());
    }
    match (&c.tracker, link) {
        (TrackerProvider::GitHub(config), query::Link::GitHub { number, .. }) => {
            github::search(&c.client, config, &format!("#{number}"), &[]).await
        }
        (TrackerProvider::Linear(config), query::Link::LinearIssue(identifier)) => {
            linear::issue(&c.client, config, identifier).await
        }
        (TrackerProvider::Linear(config), query::Link::LinearProject(slug)) => {
            linear::project(&c.client, config, slug).await
        }
        (TrackerProvider::GitHub(_), query::Link::LinearIssue(_) | query::Link::LinearProject(_))
        | (TrackerProvider::Linear(_), query::Link::GitHub { .. })
        | (_, query::Link::GitHubBoardItem(_)) => Ok(Vec::new()),
    }
}

/// The forge's pull request a link names; none when this forge doesn't take it.
async fn look_up_forge(c: &ForgeConnection, link: &query::Link) -> Result<Vec<Item>, TrackerError> {
    match link {
        query::Link::GitHub { number, .. } if forge_takes(&c.forge, link) => {
            forge::search(&c.client, &c.forge, c.board.as_ref(), &format!("#{number}")).await
        }
        query::Link::GitHub { .. }
        | query::Link::GitHubBoardItem(_)
        | query::Link::LinearIssue(_)
        | query::Link::LinearProject(_) => Ok(Vec::new()),
    }
}

/// The listing with each item's worker named, when the project has one for it (GitHub's IDs compared ignoring case,
/// as GitHub names repositories).
fn with_workers(listing: Listing, workers: &[crate::project::WorkerItem]) -> Listing {
    match listing {
        Listing::Ready {
            provider,
            items,
            problems,
        } => Listing::Ready {
            provider,
            items: items
                .into_iter()
                .map(|item| Item {
                    worker: workers
                        .iter()
                        .find(|w| w.item_id.eq_ignore_ascii_case(&item.id))
                        .map(|w| w.worker.clone()),
                    ..item
                })
                .collect(),
            problems,
        },
        Listing::WorkflowsOff { .. } | Listing::NoTracker(_) => listing,
    }
}

#[cfg(test)]
mod tests;
