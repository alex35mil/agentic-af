//! Bringing a checkout to its remote's default branch around workers: a new worker, cloned from its source's working
//! tree, is checked out at the remote's commit ([`reset_worker`]); the source is fast-forwarded after a worker is deleted
//! ([`plan`], [`apply`]). Creating a worker never changes the source.
//!
//! Both checkouts are ones a sandboxed agent may have worked in, so whatever Git runs there (hooks, `core.fsmonitor`,
//! and the files they read) may be the agent's. The fetch, the checkout, and the fast-forward run inside the sandbox a
//! launch in that checkout gets, with every hook on, so the user's hooks keep running, contained. Read-only Git commands
//! and index bookkeeping run on the host with hooks and fsmonitor off. Nothing here ever runs Git on the host with hooks
//! on.
//!
//! An update that changes protected files (`.piton/` in the source, `.pi/` and fnox's files in the checkout) can't be
//! done by that sandbox, which can't write them. The operation is refused before anything changes, with what the client
//! needs to ask the user. When the user approves that exact commit, the daemon writes those files itself, from the
//! commit, by hash and without following a symlink, then the Git step runs in the sandbox with every rule in place, so
//! hooks can't write any protected file (`.piton/config.local.toml` included). The commit is the one the remote reports,
//! never a remote-tracking ref an agent could have rewritten. `[workers.permissions] protected_files_update` answers the
//! question before anyone is asked. See "Workers" in docs/design.md.

use std::{
    path::{Path, PathBuf},
    process::Command,
};

use serde::{Deserialize, Serialize};

use crate::agent::{FileMode, ProtectedRoots, Removable, Removed, remove_entry, write_file};

/// A full commit SHA, validated where it enters (a request, Git's output).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Sha(String);

impl TryFrom<String> for Sha {
    type Error = String;

    fn try_from(value: String) -> Result<Self, String> {
        let valid = matches!(value.len(), 40 | 64) && value.bytes().all(|b| b.is_ascii_hexdigit());
        match valid {
            true => Ok(Self(value.to_ascii_lowercase())),
            false => Err(format!("{value:?} isn't a full commit SHA")),
        }
    }
}

impl From<Sha> for String {
    fn from(sha: Sha) -> Self {
        sha.0
    }
}

impl std::fmt::Display for Sha {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl Sha {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// What a create request says about a new worker whose protected files differ from the remote's default branch.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CreateUpdate {
    /// Refuse with [`Blocked`] so the client can ask.
    #[default]
    Ask,
    /// The user approved this commit's changes to protected files.
    Approve { target: Sha },
}

/// What a delete request says about the source update after the worker is gone.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum DeleteUpdate {
    /// Refuse with [`Blocked`] so the client can ask.
    #[default]
    Ask,
    /// The user approved this commit's changes to protected files.
    Approve { target: Sha },
    /// Leave the source as it is: it may stay behind its upstream.
    Skip,
}

/// The checkout a protected-files update changes, which the question names.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum UpdateTarget {
    /// A worker being created, cloned from `source`'s working tree: it gets the remote's files, the source keeps its own.
    NewWorker { source: PathBuf, worker: PathBuf },
    /// The source checkout, fast-forwarded after one of its workers is deleted.
    Source { checkout: PathBuf },
}

impl std::fmt::Display for UpdateTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            UpdateTarget::NewWorker { worker, .. } => write!(f, "the new worker {}", worker.display()),
            UpdateTarget::Source { checkout } => write!(f, "{}", checkout.display()),
        }
    }
}

/// An update that changes protected files and waits for the user: nothing has changed yet (a new worker is removed).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[error(
    "updating {into} to {upstream} ({target}) changes protected files, which the sandbox can't write: {}",
    files.join(", ")
)]
pub struct Blocked {
    pub into: UpdateTarget,
    /// `origin/<default branch>`.
    pub upstream: String,
    /// The commit the remote reported, which an approval names.
    pub target: Sha,
    /// The protected files the update changes, relative to the checkout.
    pub files: Vec<String>,
}

/// How Git runs on a checkout for an update: contained by the sandbox a launch there gets, hooks on.
pub trait GitRunner {
    fn sandboxed(&self, checkout: &Path, args: &[&str]) -> Result<String, String>;
}

/// Git for an update, or why the sandbox a launch in the source gets couldn't be built (its configuration or
/// environment tools failed): then the source can't be updated, only left as it is.
pub enum SourceGit<'a> {
    Ready(&'a dyn GitRunner),
    Unavailable(String),
}

/// Why a checkout couldn't be fetched, checked out, or fast-forwarded.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum UpdateError {
    #[error(
        "can't fetch {checkout} inside the sandbox: {stderr}. Sandboxed Git authenticates the way an agent's does: over \
         SSH, through the SSH agent (`\"$SSH_AUTH_SOCK\" = \"allow\"` in [sandbox.network.unix_socket_connections]), \
         with `~/.ssh/config`, `~/.ssh/known_hosts`, and the public keys readable, which the standard profile grants; \
         over HTTPS through the keychain, `\"~/Library/Keychains\" = \"read\"` in [sandbox.filesystem]"
    )]
    Fetch { checkout: PathBuf, stderr: String },
    #[error("origin has no branch {branch} for {checkout}")]
    NoBranch { checkout: PathBuf, branch: String },
    /// Waits for the user, also when an approval names a commit the remote has since moved past.
    #[error(transparent)]
    Blocked(Box<Blocked>),
    /// The user's `protected_files_update = "deny"` refuses an update that changes protected files.
    #[error(
        "updating {into} changes protected files ({}), and `protected_files_update = \"deny\"` in \
         [workers.permissions] refuses it",
        files.join(", ")
    )]
    Denied { into: UpdateTarget, files: Vec<String> },
    /// The approved files can't be written as Git has them (a symlink or submodule, a folder swapped for a link).
    #[error("can't apply the approved change to {checkout}: {reason}")]
    Apply { checkout: PathBuf, reason: String },
    #[error("can't fast-forward {checkout}: {stderr}")]
    Merge { checkout: PathBuf, stderr: String },
    /// A new worker's checkout, branch cleanup, or clean failed.
    #[error("can't check out the base branch in {checkout}: {stderr}")]
    Checkout { checkout: PathBuf, stderr: String },
    /// Moving or creating the base branch's ref in the source failed.
    #[error("can't update {branch} in {checkout}: {stderr}")]
    Ref {
        checkout: PathBuf,
        branch: String,
        stderr: String,
    },
}

/// What a worker's deletion does to its base branch in the source, checked and decided: what [`apply`] does.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SourcePlan {
    /// Nothing to do: the source's branch already has the commit.
    Current,
    /// The source is on the branch, clean: the fast-forward runs in the sandbox; `approved` are the protected files the
    /// daemon writes first, from the commit, because the user approved them (empty when the update touches none).
    FastForward { target: Sha, approved: Vec<String> },
    /// The source is on another branch: the base's ref moves forward from `from`; no file changes.
    MoveRef { branch: String, from: Sha, target: Sha },
    /// The source doesn't have the branch: it's created at the remote's commit, tracking it; no file changes.
    Create { branch: String, target: Sha },
    /// The remote no longer has the branch (it shipped and was deleted): nothing to update.
    Gone { branch: String },
    /// The branch can't be updated without losing or touching the user's work: left as it is, with this reason.
    Stale { reason: String },
    /// The delete request leaves the source as it is.
    Skipped,
}

use crate::config::PermissionMode;

/// Decides an update that changes `files` (protected) on the way to `target`, for a request that asks (`approved` is
/// `None`) or approves a commit: the files the daemon writes first (empty when the update changes none). An approval
/// covers only the commit the user saw; the user's rule (`[workers.permissions] protected_files_update`) decides before
/// anyone is asked: `Allow` writes them, `Deny` refuses, `Ask` asks the client.
fn decide(
    approved: Option<&Sha>,
    rule: PermissionMode,
    into: UpdateTarget,
    branch: &str,
    target: &Sha,
    files: Vec<String>,
) -> Result<Vec<String>, UpdateError> {
    if files.is_empty() {
        return Ok(files);
    }
    match (approved, rule) {
        (_, PermissionMode::Allow) => Ok(files),
        (_, PermissionMode::Deny) => Err(UpdateError::Denied { into, files }),
        (Some(approved), PermissionMode::Ask) if approved == target => Ok(files),
        (Some(_) | None, PermissionMode::Ask) => Err(UpdateError::Blocked(Box::new(Blocked {
            into,
            upstream: format!("origin/{branch}"),
            target: target.clone(),
            files,
        }))),
    }
}

/// Fetches `branch` into `checkout` inside the sandbox and returns the commit the remote has for it, never what an agent
/// may have written in `refs/remotes/`.
fn fetch_tip(runner: &dyn GitRunner, checkout: &Path, branch: &str) -> Result<Sha, UpdateError> {
    let fetch_failed = |stderr: String| UpdateError::Fetch {
        checkout: checkout.to_path_buf(),
        stderr,
    };
    let refspec = format!("+refs/heads/{branch}:refs/remotes/origin/{branch}");
    let remote_ref = format!("refs/heads/{branch}");
    let fetch = || {
        runner
            .sandboxed(checkout, &["fetch", "origin", &refspec])
            .map_err(fetch_failed)
    };
    // The remote's commit first: a branch it doesn't have is `NoBranch`, not a failed fetch.
    let target = remote_tip(runner, checkout, &remote_ref, branch)?;
    fetch()?;
    if !has_commit(checkout, &target) {
        // The remote moved between the fetch and the read: fetch once more.
        fetch()?;
        if !has_commit(checkout, &target) {
            return Err(fetch_failed(format!("the fetch didn't bring {target}")));
        }
    }
    Ok(target)
}

/// Fetches `branch` (a deleted worker's base) inside the sandbox and decides how the source's branch gets to the
/// remote's commit, whatever the source has checked out. Changes nothing but the fetched objects and refs.
pub fn plan_source(
    runner: &dyn GitRunner,
    checkout: &Path,
    branch: &str,
    requested: &DeleteUpdate,
    // `[workers.permissions] protected_files_update`: `Deny` leaves the source as it is when deleting a worker.
    rule: PermissionMode,
) -> Result<SourcePlan, UpdateError> {
    let approved = match requested {
        DeleteUpdate::Skip => return Ok(SourcePlan::Skipped),
        DeleteUpdate::Ask => None,
        DeleteUpdate::Approve { target } => Some(target),
    };
    let target = match fetch_tip(runner, checkout, branch) {
        Ok(target) => target,
        Err(UpdateError::NoBranch { .. }) => return Ok(SourcePlan::Gone { branch: branch.into() }),
        Err(e) => return Err(e),
    };
    let stale = |reason: String| Ok(SourcePlan::Stale { reason });
    let local_ref = format!("refs/heads/{branch}");
    let on_branch = host_read(checkout, &["symbolic-ref", "--quiet", "HEAD"]).is_ok_and(|head| head == local_ref);
    if !on_branch {
        let Some(from) = host_read(
            checkout,
            &["rev-parse", "--verify", "--quiet", &format!("{local_ref}^{{commit}}")],
        )
        .ok()
        .and_then(|sha| Sha::try_from(sha).ok()) else {
            return Ok(SourcePlan::Create {
                branch: branch.into(),
                target,
            });
        };
        if from == target {
            return Ok(SourcePlan::Current);
        }
        // Ahead or diverged: commits the remote lacks, which the user should know stayed unshipped.
        if !is_ancestor(checkout, &from, target.as_str()) {
            return stale(format!("{branch} has commits origin/{branch} doesn't"));
        }
        // Git won't move a branch another worktree has checked out, and that worktree's files would fall behind it.
        if checked_out_elsewhere(checkout, &local_ref) {
            return stale(format!("{branch} is checked out in another worktree"));
        }
        return Ok(SourcePlan::MoveRef {
            branch: branch.into(),
            from,
            target,
        });
    }
    let head = host_read(checkout, &["rev-parse", "--verify", "HEAD^{commit}"]).ok();
    if head.as_deref() == Some(target.as_str()) {
        return Ok(SourcePlan::Current);
    }
    if host_read(checkout, &["merge-base", "--is-ancestor", "HEAD", target.as_str()]).is_err() {
        return stale(format!("{branch} has commits origin/{branch} doesn't"));
    }
    match host_read(checkout, &["status", "--porcelain"]) {
        Ok(status) if status.is_empty() => {}
        Ok(_) => return stale(format!("{} has uncommitted changes", checkout.display())),
        Err(e) => return stale(e),
    }
    let roots = roots(checkout, checkout);
    let changed = host_read(
        checkout,
        &[
            "diff",
            "--no-renames",
            "--name-only",
            "-z",
            "HEAD",
            target.as_str(),
            "--",
        ],
    )
    .map_err(|stderr| UpdateError::Merge {
        checkout: checkout.to_path_buf(),
        stderr,
    })?;
    let files = protected(&roots, [changed.as_str()]);
    let into = UpdateTarget::Source {
        checkout: checkout.to_path_buf(),
    };
    let approved = decide(approved, rule, into, branch, &target, files)?;
    Ok(SourcePlan::FastForward { target, approved })
}

/// Whether a linked worktree of `checkout` has `local_ref` checked out.
fn checked_out_elsewhere(checkout: &Path, local_ref: &str) -> bool {
    let Ok(list) = host_read(checkout, &["worktree", "list", "--porcelain"]) else {
        return false;
    };
    let own = std::fs::canonicalize(checkout).unwrap_or_else(|_| checkout.to_path_buf());
    list.split("\n\n").any(|entry| {
        let path = entry.lines().find_map(|line| line.strip_prefix("worktree "));
        let branch = entry.lines().find_map(|line| line.strip_prefix("branch "));
        let elsewhere = path.is_some_and(|path| std::fs::canonicalize(path).unwrap_or_else(|_| path.into()) != own);
        elsewhere && branch == Some(local_ref)
    })
}

/// Brings a new worker, cloned from `source`'s working tree as it is, to the remote's `branch`: fetches inside the
/// worker's sandbox, writes the protected files the target has differently (asking first, as `rule` and `requested`
/// say), checks out the branch at the remote's commit, keeps no other local branch, and removes untracked files.
/// Ignored files and the shared `.piton/.local` link stay. The source isn't touched. On an error the worker is left as
/// it is, for the caller to remove.
pub fn reset_worker(
    runner: &dyn GitRunner,
    source: &Path,
    worker: &Path,
    branch: &str,
    requested: &CreateUpdate,
    rule: PermissionMode,
) -> Result<(), UpdateError> {
    let failed = |stderr: String| UpdateError::Checkout {
        checkout: worker.to_path_buf(),
        stderr,
    };
    let target = fetch_tip(runner, worker, branch)?;
    // The sandbox can't write these, so the daemon makes each one what the target has, after asking: what differs in
    // the files on disk or in the index (the checkout rewrites a file whose index entry differs), and what's untracked
    // (which the clean would remove). Ignored files stay, as everywhere else.
    let read = |args: &[&str]| host_read(worker, args).map_err(failed);
    let on_disk = read(&["diff", "--no-renames", "--name-only", "-z", target.as_str(), "--"])?;
    let staged = read(&[
        "diff",
        "--cached",
        "--no-renames",
        "--name-only",
        "-z",
        target.as_str(),
        "--",
    ])?;
    let untracked = read(&["ls-files", "--others", "--exclude-standard", "-z"])?;
    let files = protected(
        &roots(source, worker),
        [on_disk.as_str(), staged.as_str(), untracked.as_str()],
    );
    let into = UpdateTarget::NewWorker {
        source: source.to_path_buf(),
        worker: worker.to_path_buf(),
    };
    let approved = match requested {
        CreateUpdate::Ask => None,
        CreateUpdate::Approve { target } => Some(target),
    };
    let approved = decide(approved, rule, into, branch, &target, files)?;
    let apply_failed = |reason: String| UpdateError::Apply {
        checkout: worker.to_path_buf(),
        reason,
    };
    let root = std::fs::canonicalize(worker).map_err(|e| apply_failed(e.to_string()))?;
    let to = entries(worker, target.as_str(), &approved).map_err(apply_failed)?;
    set_entries(worker, &root, &to).map_err(apply_failed)?;
    // Files the daemon just wrote have new stat data: refreshed, the checkout sees them match and leaves them alone.
    // It exits 1 when other files still differ (edits, a conflict), which the checkout then replaces: not a failure.
    let _ = host_read(worker, &["update-index", "-q", "--refresh"]);
    runner
        .sandboxed(worker, &["checkout", "--force", "-B", branch, target.as_str()])
        .map_err(failed)?;
    // The source's other branches stay in the source: in the worker, they'd count as its unpushed work.
    let branches = read(&["for-each-ref", "--format=%(refname)", "refs/heads/"])?;
    let own = format!("refs/heads/{branch}");
    let deletes: String = branches
        .lines()
        .filter(|name| !name.is_empty() && *name != own)
        .map(|name| format!("delete {name}\n"))
        .collect();
    if !deletes.is_empty() {
        host_input(worker, &["update-ref", "--stdin"], deletes.as_bytes()).map_err(failed)?;
    }
    for (key, value) in [("remote", "origin".to_string()), ("merge", own.clone())] {
        read(&["config", "--local", &format!("branch.{branch}.{key}"), &value])?;
    }
    let keep = format!("/{}", super::SHARED_PATH);
    runner
        .sandboxed(worker, &["clean", "-fd", "-e", &keep])
        .map_err(failed)?;
    Ok(())
}

/// Updates the source's branch as `plan` decided. A fast-forward writes the approved protected files first, from the
/// commit, then merges in the sandbox; when the merge fails, the approved files go back to `HEAD`. Moving or creating
/// a branch that isn't checked out changes only its ref, on the host with hooks off, compare-and-swap against what
/// the plan saw; no file changes, so nothing runs in the sandbox.
pub fn apply(runner: &dyn GitRunner, checkout: &Path, plan: &SourcePlan) -> Result<(), UpdateError> {
    let (target, approved) = match plan {
        SourcePlan::Current | SourcePlan::Skipped | SourcePlan::Gone { .. } | SourcePlan::Stale { .. } => {
            return Ok(());
        }
        SourcePlan::MoveRef { branch, from, target } => {
            return set_ref(checkout, branch, target, from.as_str());
        }
        SourcePlan::Create { branch, target } => {
            // The empty old value creates the ref only when it doesn't exist yet.
            set_ref(checkout, branch, target, "")?;
            let ref_failed = |stderr: String| UpdateError::Ref {
                checkout: checkout.to_path_buf(),
                branch: branch.clone(),
                stderr,
            };
            for (key, value) in [
                ("remote", "origin".to_string()),
                ("merge", format!("refs/heads/{branch}")),
            ] {
                host_read(
                    checkout,
                    &["config", "--local", &format!("branch.{branch}.{key}"), &value],
                )
                .map_err(ref_failed)?;
            }
            return Ok(());
        }
        SourcePlan::FastForward { target, approved } => (target, approved),
    };
    let apply_failed = |reason: String| UpdateError::Apply {
        checkout: checkout.to_path_buf(),
        reason,
    };
    let root = std::fs::canonicalize(checkout).map_err(|e| apply_failed(e.to_string()))?;
    let head = host_read(checkout, &["rev-parse", "--verify", "HEAD^{commit}"]).map_err(apply_failed)?;
    // Both sides read up front, so a refusal (a symlink, a submodule) comes before anything is written.
    let to = entries(checkout, target.as_str(), approved).map_err(apply_failed)?;
    let back = entries(checkout, &head, approved).map_err(apply_failed)?;
    if let Err(reason) = set_entries(checkout, &root, &to) {
        let _ = set_entries(checkout, &root, &back);
        return Err(apply_failed(reason));
    }
    match runner.sandboxed(checkout, &["merge", "--ff-only", target.as_str()]) {
        Ok(_) => Ok(()),
        Err(stderr) => {
            let _ = set_entries(checkout, &root, &back);
            Err(UpdateError::Merge {
                checkout: checkout.to_path_buf(),
                stderr,
            })
        }
    }
}

/// Points `refs/heads/<branch>` at `target` when it's still at `old` (empty: when it doesn't exist).
fn set_ref(checkout: &Path, branch: &str, target: &Sha, old: &str) -> Result<(), UpdateError> {
    let message = "piton: update to origin after a worker's deletion";
    let local_ref = format!("refs/heads/{branch}");
    host_read(
        checkout,
        &["update-ref", "-m", message, &local_ref, target.as_str(), old],
    )
    .map(drop)
    .map_err(|stderr| UpdateError::Ref {
        checkout: checkout.to_path_buf(),
        branch: branch.to_string(),
        stderr,
    })
}

/// A protected path as a commit has it.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Entry {
    File { path: String, blob: String, mode: u32 },
    Missing { path: String },
}

/// Each path as `commit` has it. A symlink or submodule among them refuses: the daemon writes only regular files.
fn entries(checkout: &Path, commit: &str, paths: &[String]) -> Result<Vec<Entry>, String> {
    paths
        .iter()
        .map(|path| {
            let listed = host_read(checkout, &["ls-tree", "-z", commit, "--", path])?;
            let line = listed.split('\0').find(|line| !line.is_empty());
            let Some((meta, name)) = line.and_then(|line| line.split_once('\t')) else {
                return Ok(Entry::Missing { path: path.clone() });
            };
            match (meta.split(' ').collect::<Vec<_>>().as_slice(), name == path) {
                ([mode @ ("100644" | "100755"), "blob", blob], true) => Ok(Entry::File {
                    path: path.clone(),
                    blob: (*blob).to_string(),
                    mode: u32::from_str_radix(&mode[3..], 8).map_err(|e| e.to_string())?,
                }),
                (_, true) => Err(format!(
                    "{path} is a symlink or submodule in {commit}; change it by hand"
                )),
                (_, false) => Err(format!("unexpected `git ls-tree` output for {path}: {line:?}")),
            }
        })
        .collect()
}

/// Writes or removes each entry in the working tree without following a symlink, and stages it, with no hook run.
fn set_entries(checkout: &Path, root: &Path, entries: &[Entry]) -> Result<(), String> {
    for entry in entries {
        match entry {
            Entry::File { path, blob, mode } => {
                let content = host_bytes(checkout, &["cat-file", "blob", blob])?;
                write_file(root, &root.join(path), &content, FileMode::Set(*mode))
                    .map_err(|e| format!("{path}: {e}"))?;
                let cacheinfo = format!("{mode:o},{blob},{path}");
                host_read(checkout, &["update-index", "--add", "--cacheinfo", &cacheinfo])?;
            }
            Entry::Missing { path } => {
                // A symlink there refuses, as for a write: Git's blobs say what's written, and a link is changed by hand.
                match remove_entry(root, &root.join(path), Removable::File).map_err(|e| format!("{path}: {e}"))? {
                    Removed::Removed | Removed::Missing => {}
                }
                host_read(checkout, &["update-index", "--force-remove", "--", path])?;
            }
        }
    }
    Ok(())
}

fn remote_tip(runner: &dyn GitRunner, checkout: &Path, remote_ref: &str, branch: &str) -> Result<Sha, UpdateError> {
    let listed = runner
        .sandboxed(checkout, &["ls-remote", "origin", remote_ref])
        .map_err(|stderr| UpdateError::Fetch {
            checkout: checkout.to_path_buf(),
            stderr,
        })?;
    let sha = listed
        .lines()
        .filter_map(|line| line.split_once('\t'))
        .find(|(_, name)| *name == remote_ref)
        .map(|(sha, _)| sha.to_string());
    match sha {
        Some(sha) => Sha::try_from(sha).map_err(|stderr| UpdateError::Fetch {
            checkout: checkout.to_path_buf(),
            stderr,
        }),
        None => Err(UpdateError::NoBranch {
            checkout: checkout.to_path_buf(),
            branch: branch.to_string(),
        }),
    }
}

/// The protected roots of a launch in `checkout`, a worker of `source` or the source itself: the same definition the
/// sandbox enforces, so this check and the sandbox never disagree.
fn roots(source: &Path, checkout: &Path) -> ProtectedRoots {
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    ProtectedRoots {
        source: canonical(source),
        checkout: canonical(checkout),
    }
}

/// The protected paths among Git's NUL-separated `lists` of paths relative to `roots.checkout`, each once, sorted.
fn protected<'a>(roots: &ProtectedRoots, lists: impl IntoIterator<Item = &'a str>) -> Vec<String> {
    let names: std::collections::BTreeSet<&str> = lists
        .into_iter()
        .flat_map(|list| list.split('\0'))
        .filter(|name| !name.is_empty())
        .filter(|name| roots.protected_root(&roots.checkout.join(name)).is_some())
        .collect();
    names.into_iter().map(str::to_string).collect()
}

fn has_commit(checkout: &Path, sha: &Sha) -> bool {
    host_read(checkout, &["cat-file", "-e", &format!("{sha}^{{commit}}")]).is_ok()
}

fn is_ancestor(checkout: &Path, ancestor: &Sha, of: &str) -> bool {
    host_read(checkout, &["merge-base", "--is-ancestor", ancestor.as_str(), of]).is_ok()
}

/// A Git command on the host that runs nothing the checkout configures (hooks, fsmonitor), nor the user's pager.
fn host_git(checkout: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(checkout)
        .args(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"])
        .args(args)
        .env("GIT_PAGER", "cat")
        .output()
        .map_err(|e| format!("can't run git: {e}"))?;
    match out.status.success() {
        true => Ok(out.stdout),
        false => Err(String::from_utf8_lossy(&out.stderr).trim().to_string()),
    }
}

fn host_read(checkout: &Path, args: &[&str]) -> Result<String, String> {
    host_git(checkout, args).map(|out| String::from_utf8_lossy(&out).trim_end_matches('\n').to_string())
}

fn host_bytes(checkout: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    host_git(checkout, args)
}

/// [`host_git`] with `input` on stdin.
fn host_input(checkout: &Path, args: &[&str], input: &[u8]) -> Result<(), String> {
    use std::io::Write;
    let mut child = Command::new("git")
        .arg("-C")
        .arg(checkout)
        .args(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"])
        .args(args)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|e| format!("can't run git: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input).map_err(|e| format!("can't write to git: {e}"))?;
    }
    let out = child.wait_with_output().map_err(|e| format!("can't run git: {e}"))?;
    match out.status.success() {
        true => Ok(()),
        false => Err(String::from_utf8_lossy(&out.stderr).trim().to_string()),
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// Runs Git without a sandbox (sandboxes don't nest in a sandboxed test run), recording each command; a hook
    /// installed in the source runs, so tests see what it wrote.
    #[derive(Default)]
    pub struct Recorder {
        pub calls: std::sync::Mutex<Vec<String>>,
    }

    impl Recorder {
        pub fn ran(&self, what: &str) -> usize {
            self.calls
                .lock()
                .unwrap()
                .iter()
                .filter(|args| args.starts_with(what))
                .count()
        }
    }

    impl GitRunner for Recorder {
        fn sandboxed(&self, checkout: &Path, args: &[&str]) -> Result<String, String> {
            self.calls.lock().unwrap().push(args.join(" "));
            let out = Command::new("git").arg("-C").arg(checkout).args(args).output().unwrap();
            match out.status.success() {
                true => Ok(String::from_utf8_lossy(&out.stdout).trim().to_string()),
                false => Err(String::from_utf8_lossy(&out.stderr).trim().to_string()),
            }
        }
    }

    fn git(dir: &Path, args: &[&str]) -> String {
        let out = Command::new("git").arg("-C").arg(dir).args(args).output().unwrap();
        assert!(
            out.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    }

    /// A source and a second clone that pushes upstream commits.
    fn repos() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let origin = root.join("origin.git");
        git(&root, &["init", "-q", "--bare", "-b", "main", origin.to_str().unwrap()]);
        let clone = |name: &str| {
            let path = root.join(name);
            git(
                &root,
                &["clone", "-q", origin.to_str().unwrap(), path.to_str().unwrap()],
            );
            git(&path, &["config", "user.email", "t@t"]);
            git(&path, &["config", "user.name", "t"]);
            path
        };
        let source = clone("source");
        std::fs::write(source.join("README"), "1").unwrap();
        std::fs::create_dir_all(source.join(".pi/old")).unwrap();
        std::fs::write(source.join(".pi/old/gone.ts"), "old").unwrap();
        git(&source, &["add", "."]);
        git(&source, &["commit", "-q", "-m", "one"]);
        git(&source, &["push", "-q", "origin", "HEAD:main"]);
        let upstream = clone("upstream");
        (dir, source, upstream)
    }

    /// Commits `changes` upstream (`Some(content)` writes, `None` deletes) and pushes.
    fn push(upstream: &Path, changes: &[(&str, Option<&str>)]) -> Sha {
        git(upstream, &["pull", "-q", "origin", "main"]);
        for (file, content) in changes {
            let path = upstream.join(file);
            match content {
                Some(content) => {
                    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                    std::fs::write(&path, content).unwrap();
                }
                None => std::fs::remove_file(&path).unwrap(),
            }
        }
        git(upstream, &["add", "-A"]);
        git(upstream, &["commit", "-q", "-m", "change"]);
        git(upstream, &["push", "-q", "origin", "HEAD:main"]);
        Sha::try_from(git(upstream, &["rev-parse", "HEAD"])).unwrap()
    }

    fn head(dir: &Path) -> String {
        git(dir, &["rev-parse", "HEAD"])
    }

    #[test]
    fn an_ordinary_update_runs_in_the_sandbox() {
        let (_dir, source, upstream) = repos();
        let target = push(&upstream, &[("src/lib.rs", Some("x"))]);
        let runner = Recorder::default();
        let plan = plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
        assert_eq!(
            plan,
            SourcePlan::FastForward {
                target: target.clone(),
                approved: vec![]
            }
        );
        apply(&runner, &source, &plan).unwrap();
        assert_eq!(head(&source), target.as_str());
        assert_eq!(
            (runner.ran("fetch"), runner.ran("ls-remote"), runner.ran("merge")),
            (1, 1, 1)
        );
        assert_eq!(
            super::plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap(),
            SourcePlan::Current
        );
    }

    /// The approved protected files are written by the daemon from the commit (added, changed, deleted, executable),
    /// and the merge, in the sandbox, finds them done.
    #[test]
    fn an_approved_update_applies_the_approved_files_then_merges() {
        let (_dir, source, upstream) = repos();
        let before = head(&source);
        let target = push(
            &upstream,
            &[
                (".piton/config.toml", Some("[workers]\n")),
                (".pi/old/gone.ts", None),
                ("src/lib.rs", Some("x")),
            ],
        );
        let runner = Recorder::default();
        let blocked = match plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask) {
            Err(UpdateError::Blocked(blocked)) => blocked,
            other => panic!("expected Blocked, got {other:?}"),
        };
        assert_eq!(blocked.target, target);
        assert_eq!(blocked.files, [".pi/old/gone.ts", ".piton/config.toml"]);
        assert_eq!(blocked.upstream, "origin/main");
        assert_eq!(head(&source), before, "nothing changed");

        let plan = plan_source(
            &runner,
            &source,
            "main",
            &DeleteUpdate::Approve { target: target.clone() },
            PermissionMode::Ask,
        )
        .unwrap();
        apply(&runner, &source, &plan).unwrap();
        assert_eq!(head(&source), target.as_str());
        assert_eq!(
            std::fs::read_to_string(source.join(".piton/config.toml")).unwrap(),
            "[workers]\n"
        );
        assert!(
            !source.join(".pi/old").exists(),
            "the deleted file and its emptied folder"
        );
        assert_eq!(std::fs::read_to_string(source.join("src/lib.rs")).unwrap(), "x");
        assert!(git(&source, &["status", "--porcelain"]).is_empty());
        assert_eq!(runner.ran("merge"), 1);
    }

    /// The executable bit travels with an approved file.
    #[test]
    fn approved_files_keep_their_mode() {
        use std::os::unix::fs::PermissionsExt;
        let (_dir, source, upstream) = repos();
        git(&upstream, &["pull", "-q", "origin", "main"]);
        std::fs::create_dir_all(upstream.join(".pi/bin")).unwrap();
        std::fs::write(upstream.join(".pi/bin/run"), "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(upstream.join(".pi/bin/run"), std::fs::Permissions::from_mode(0o755)).unwrap();
        git(&upstream, &["add", "."]);
        git(&upstream, &["commit", "-q", "-m", "exe"]);
        git(&upstream, &["push", "-q", "origin", "HEAD:main"]);
        let target = Sha::try_from(git(&upstream, &["rev-parse", "HEAD"])).unwrap();
        let runner = Recorder::default();
        let plan = plan_source(
            &runner,
            &source,
            "main",
            &DeleteUpdate::Approve { target: target.clone() },
            PermissionMode::Ask,
        )
        .unwrap();
        apply(&runner, &source, &plan).unwrap();
        let mode = std::fs::metadata(source.join(".pi/bin/run"))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o755);
        assert!(git(&source, &["status", "--porcelain"]).is_empty());
    }

    /// A stale approval asks again; skipping leaves the source as it is.
    #[test]
    fn an_approval_covers_only_that_commit() {
        let (_dir, source, upstream) = repos();
        let target = push(&upstream, &[(".piton/config.toml", Some(""))]);
        let newer = push(&upstream, &[(".pi/settings.json", Some("{}"))]);
        let runner = Recorder::default();
        assert!(matches!(
            plan_source(&runner, &source, "main", &DeleteUpdate::Approve { target: target.clone() }, PermissionMode::Ask),
            Err(UpdateError::Blocked(b)) if b.target == newer && b.files == [".pi/settings.json", ".piton/config.toml"]
        ));
        assert_eq!(
            plan_source(&runner, &source, "main", &DeleteUpdate::Skip, PermissionMode::Ask).unwrap(),
            SourcePlan::Skipped
        );
    }

    /// A symlink among the approved paths refuses before anything is written; a merge that fails puts the approved
    /// files back.
    #[test]
    fn what_cant_be_applied_leaves_the_source_as_it_was() {
        let (_dir, source, upstream) = repos();
        git(&upstream, &["pull", "-q", "origin", "main"]);
        std::fs::create_dir_all(upstream.join(".pi")).unwrap();
        std::os::unix::fs::symlink("/etc/hosts", upstream.join(".pi/link")).unwrap();
        git(&upstream, &["add", "."]);
        git(&upstream, &["commit", "-q", "-m", "link"]);
        git(&upstream, &["push", "-q", "origin", "HEAD:main"]);
        let target = Sha::try_from(git(&upstream, &["rev-parse", "HEAD"])).unwrap();
        let runner = Recorder::default();
        let planned = plan_source(
            &runner,
            &source,
            "main",
            &DeleteUpdate::Approve { target: target.clone() },
            PermissionMode::Ask,
        )
        .unwrap();
        assert!(matches!(
            apply(&runner, &source, &planned),
            Err(UpdateError::Apply { .. })
        ));
        assert!(git(&source, &["status", "--porcelain"]).is_empty());
        assert_eq!(runner.ran("merge"), 0);

        // A merge that fails (a hook refusing it in the sandbox): the approved file goes back to HEAD.
        struct FailingMerge(Recorder);
        impl GitRunner for FailingMerge {
            fn sandboxed(&self, checkout: &Path, args: &[&str]) -> Result<String, String> {
                match args.first() {
                    Some(&"merge") => Err("refused".into()),
                    _ => self.0.sandboxed(checkout, args),
                }
            }
        }
        let (_dir, source, upstream) = repos();
        let target = push(&upstream, &[(".piton/config.toml", Some("new"))]);
        let runner = FailingMerge(Recorder::default());
        let planned = plan_source(
            &runner,
            &source,
            "main",
            &DeleteUpdate::Approve { target: target.clone() },
            PermissionMode::Ask,
        )
        .unwrap();
        assert!(matches!(
            apply(&runner, &source, &planned),
            Err(UpdateError::Merge { .. })
        ));
        assert!(!source.join(".piton/config.toml").exists());
        assert!(git(&source, &["status", "--porcelain"]).is_empty());
    }

    /// Pushes a commit on `branch` from `upstream`, creating the branch on the remote when it's new.
    fn push_branch(upstream: &Path, branch: &str, file: &str) -> Sha {
        git(upstream, &["fetch", "-q", "origin"]);
        match git(upstream, &["ls-remote", "origin", &format!("refs/heads/{branch}")]).is_empty() {
            true => git(upstream, &["checkout", "-q", "-B", branch, "origin/main"]),
            false => git(upstream, &["checkout", "-q", "-B", branch, &format!("origin/{branch}")]),
        };
        let path = upstream.join(file);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, branch).unwrap();
        git(upstream, &["add", "."]);
        git(upstream, &["commit", "-q", "-m", file]);
        git(upstream, &["push", "-q", "origin", &format!("HEAD:{branch}")]);
        Sha::try_from(git(upstream, &["rev-parse", "HEAD"])).unwrap()
    }

    fn tip(dir: &Path, branch: &str) -> String {
        git(dir, &["rev-parse", &format!("refs/heads/{branch}")])
    }

    /// A worker's base other than the checked-out branch: its ref moves (or is created) without touching files, and
    /// no protected-files question is asked, since no file changes.
    #[test]
    fn a_base_that_isnt_checked_out_moves_its_ref() {
        let (_dir, source, upstream) = repos();
        let runner = Recorder::default();
        // The source doesn't have the umbrella branch: it's created at the remote's commit, tracking it.
        let first = push_branch(&upstream, "umbrella", ".piton/one.toml");
        let plan = plan_source(&runner, &source, "umbrella", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
        assert_eq!(
            plan,
            SourcePlan::Create {
                branch: "umbrella".into(),
                target: first.clone()
            }
        );
        let before = (head(&source), status(&source));
        apply(&runner, &source, &plan).unwrap();
        assert_eq!(tip(&source, "umbrella"), first.as_str());
        assert_eq!(
            git(&source, &["rev-parse", "--abbrev-ref", "umbrella@{upstream}"]),
            "origin/umbrella"
        );
        assert_eq!(
            (head(&source), status(&source)),
            before,
            "the working tree is untouched"
        );

        // Behind the remote, on another branch: the ref moves forward.
        let second = push_branch(&upstream, "umbrella", ".pi/two.json");
        let plan = plan_source(&runner, &source, "umbrella", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
        assert_eq!(
            plan,
            SourcePlan::MoveRef {
                branch: "umbrella".into(),
                from: first.clone(),
                target: second.clone()
            }
        );
        apply(&runner, &source, &plan).unwrap();
        assert_eq!(tip(&source, "umbrella"), second.as_str());
        assert_eq!((head(&source), status(&source)), before);
        assert_eq!(
            plan_source(&runner, &source, "umbrella", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap(),
            SourcePlan::Current
        );
        assert_eq!(runner.ran("merge"), 0);

        // Local commits the remote doesn't have, ahead or diverged: left as they are, with a warning.
        let tree = git(&source, &["rev-parse", "HEAD^{tree}"]);
        for parent in [&second, &first] {
            let local = git(&source, &["commit-tree", &tree, "-p", parent.as_str(), "-m", "local"]);
            git(&source, &["branch", "-f", "umbrella", &local]);
            let plan = plan_source(&runner, &source, "umbrella", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
            assert!(
                matches!(&plan, SourcePlan::Stale { reason } if reason.contains("has commits")),
                "{plan:?}"
            );
        }

        // Checked out in another worktree: Git won't move it there, so it's left with a warning.
        git(&source, &["branch", "-f", "umbrella", first.as_str()]);
        let linked = source.parent().unwrap().join("linked");
        git(
            &source,
            &["worktree", "add", "-q", linked.to_str().unwrap(), "umbrella"],
        );
        let plan = plan_source(&runner, &source, "umbrella", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
        assert!(
            matches!(&plan, SourcePlan::Stale { reason } if reason.contains("another worktree")),
            "{plan:?}"
        );
        git(&source, &["worktree", "remove", "--force", linked.to_str().unwrap()]);

        // A branch the remote no longer has (shipped and deleted): nothing to update.
        git(&upstream, &["push", "-q", "origin", "--delete", "umbrella"]);
        assert_eq!(
            plan_source(&runner, &source, "umbrella", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap(),
            SourcePlan::Gone {
                branch: "umbrella".into()
            }
        );
    }

    /// On the base with uncommitted changes, or with commits the remote lacks: the source is left as it is.
    #[test]
    fn a_checked_out_base_with_work_stays() {
        let (_dir, source, upstream) = repos();
        push(&upstream, &[("src/lib.rs", Some("x"))]);
        let runner = Recorder::default();
        std::fs::write(source.join("README"), "edited").unwrap();
        let dirty = plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
        assert!(
            matches!(&dirty, SourcePlan::Stale { reason } if reason.contains("uncommitted")),
            "{dirty:?}"
        );
        git(&source, &["commit", "-q", "-am", "local"]);
        let ahead = plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap();
        assert!(
            matches!(&ahead, SourcePlan::Stale { reason } if reason.contains("has commits")),
            "{ahead:?}"
        );
        apply(&runner, &source, &ahead).unwrap();
        assert_eq!(runner.ran("merge"), 0);
    }

    /// A remote-tracking ref an agent rewrote doesn't decide what the source moves to.
    #[test]
    fn the_target_is_what_the_remote_has() {
        let (_dir, source, upstream) = repos();
        let real = push(&upstream, &[("src/lib.rs", Some("x"))]);
        std::fs::write(source.join(".piton-forged"), "x").unwrap();
        git(&source, &["add", "."]);
        git(&source, &["commit", "-q", "-m", "forged"]);
        let forged = head(&source);
        git(&source, &["reset", "-q", "--hard", "HEAD~1"]);
        git(&source, &["update-ref", "refs/remotes/origin/main", &forged]);
        let runner = Recorder::default();
        assert_eq!(
            plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap(),
            SourcePlan::FastForward {
                target: real,
                approved: vec![]
            }
        );
    }

    #[test]
    fn a_missing_branch_or_remote_is_typed() {
        let (_dir, source, _upstream) = repos();
        let runner = Recorder::default();
        let worker = clone_of(&source);
        assert!(matches!(
            reset_worker(&runner, &source, &worker, "nope", &CreateUpdate::Ask, PermissionMode::Ask),
            Err(UpdateError::NoBranch { branch, .. }) if branch == "nope"
        ));
        git(&source, &["remote", "set-url", "origin", "/nonexistent/origin.git"]);
        let failed = plan_source(&runner, &source, "main", &DeleteUpdate::Ask, PermissionMode::Ask).unwrap_err();
        assert!(matches!(failed, UpdateError::Fetch { .. }));
        assert!(failed.to_string().contains("~/.ssh/known_hosts"), "{failed}");
        assert!(
            failed
                .to_string()
                .contains("`\"$SSH_AUTH_SOCK\" = \"allow\"` in [sandbox.network.unix_socket_connections]"),
            "names the socket entry: {failed}"
        );
    }

    /// A worker as `create` makes it: an APFS clone of `source` as it is, next to it.
    fn clone_of(source: &Path) -> PathBuf {
        let worker = source.parent().unwrap().join("worker");
        let out = Command::new("cp")
            .args(["-cR", source.to_str().unwrap(), worker.to_str().unwrap()])
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        worker
    }

    fn status(dir: &Path) -> String {
        git(dir, &["status", "--porcelain", "--ignored"])
    }

    /// A source with work in progress on a feature branch: the worker is clean at the remote's default branch, with
    /// only that branch, ignored files kept; the source is exactly as it was.
    #[test]
    fn a_worker_is_reset_and_the_source_is_untouched() {
        let (_dir, source, upstream) = repos();
        push(&upstream, &[(".gitignore", Some("/build\n"))]);
        git(&source, &["pull", "-q", "origin", "main"]);
        let target = push(&upstream, &[("src/lib.rs", Some("x"))]);
        git(&source, &["checkout", "-q", "-b", "feature"]);
        std::fs::write(source.join("feature.rs"), "f").unwrap();
        git(&source, &["add", "."]);
        git(&source, &["commit", "-q", "-m", "feature"]);
        std::fs::write(source.join("README"), "edited").unwrap();
        std::fs::write(source.join("untracked"), "u").unwrap();
        std::fs::create_dir_all(source.join("build")).unwrap();
        std::fs::write(source.join("build/cache"), "c").unwrap();
        let before = (head(&source), status(&source), git(&source, &["branch", "--list"]));

        let worker = clone_of(&source);
        let runner = Recorder::default();
        reset_worker(
            &runner,
            &source,
            &worker,
            "main",
            &CreateUpdate::Ask,
            PermissionMode::Ask,
        )
        .unwrap();
        assert_eq!(head(&worker), target.as_str());
        assert_eq!(git(&worker, &["branch", "--show-current"]), "main");
        assert_eq!(git(&worker, &["branch", "--list", "--format=%(refname:short)"]), "main");
        assert_eq!(
            git(&worker, &["rev-parse", "--abbrev-ref", "main@{upstream}"]),
            "origin/main"
        );
        assert_eq!(git(&worker, &["status", "--porcelain"]), "");
        assert_eq!(
            std::fs::read_to_string(worker.join("build/cache")).unwrap(),
            "c",
            "ignored files stay"
        );
        assert!(!worker.join("untracked").exists());
        assert_eq!(
            (head(&source), status(&source), git(&source, &["branch", "--list"])),
            before,
            "the source is untouched"
        );
        assert_eq!(
            (runner.ran("fetch"), runner.ran("checkout"), runner.ran("clean")),
            (1, 1, 1)
        );
        assert_eq!(runner.ran("merge"), 0);
    }

    /// Protected files that would change in the worker (on disk, in the index, or untracked) ask before anything is
    /// written; approved, the daemon writes them and the checkout leaves them as written.
    #[test]
    fn a_workers_protected_files_ask_first() {
        let (_dir, source, upstream) = repos();
        let target = push(&upstream, &[(".pi/settings.json", Some("{}"))]);
        // On disk: an edit. In the index only: staged, then the file put back as the target has nothing (it's new).
        std::fs::write(source.join(".pi/old/gone.ts"), "edited").unwrap();
        std::fs::create_dir_all(source.join(".pi/ext")).unwrap();
        std::fs::write(source.join(".pi/ext/new.ts"), "untracked").unwrap();
        let worker = clone_of(&source);
        let runner = Recorder::default();
        let blocked = match reset_worker(
            &runner,
            &source,
            &worker,
            "main",
            &CreateUpdate::Ask,
            PermissionMode::Ask,
        ) {
            Err(UpdateError::Blocked(blocked)) => blocked,
            other => panic!("expected Blocked, got {other:?}"),
        };
        assert_eq!(
            blocked.files,
            [".pi/ext/new.ts", ".pi/old/gone.ts", ".pi/settings.json"]
        );
        assert_eq!(blocked.target, target);
        assert!(matches!(&blocked.into, UpdateTarget::NewWorker { worker: w, .. } if *w == worker));
        assert_eq!(runner.ran("checkout"), 0, "nothing checked out before the answer");
        assert_eq!(
            std::fs::read_to_string(worker.join(".pi/old/gone.ts")).unwrap(),
            "edited",
            "nothing written before the answer"
        );

        let approved = CreateUpdate::Approve { target: target.clone() };
        reset_worker(&runner, &source, &worker, "main", &approved, PermissionMode::Ask).unwrap();
        assert_eq!(head(&worker), target.as_str());
        assert_eq!(std::fs::read_to_string(worker.join(".pi/settings.json")).unwrap(), "{}");
        assert_eq!(std::fs::read_to_string(worker.join(".pi/old/gone.ts")).unwrap(), "old");
        assert!(
            !worker.join(".pi/ext").exists(),
            "the untracked file and its folder are gone"
        );
        assert_eq!(git(&worker, &["status", "--porcelain"]), "");
    }

    /// A protected file whose index entry differs from the target while its contents match counts too: the checkout
    /// would otherwise rewrite it.
    #[test]
    fn a_staged_protected_change_counts() {
        let (_dir, source, _upstream) = repos();
        std::fs::write(source.join(".pi/old/gone.ts"), "staged").unwrap();
        git(&source, &["add", ".pi/old/gone.ts"]);
        std::fs::write(source.join(".pi/old/gone.ts"), "old").unwrap();
        let worker = clone_of(&source);
        assert!(matches!(
            reset_worker(&Recorder::default(), &source, &worker, "main", &CreateUpdate::Ask, PermissionMode::Ask),
            Err(UpdateError::Blocked(b)) if b.files == [".pi/old/gone.ts"]
        ));
    }

    /// The rule answers first; a stale approval asks again.
    #[test]
    fn the_rule_and_a_stale_approval_on_create() {
        let (_dir, source, upstream) = repos();
        let first = push(&upstream, &[(".pi/settings.json", Some("{}"))]);
        let newer = push(&upstream, &[(".pi/other.json", Some("{}"))]);
        let worker = clone_of(&source);
        let runner = Recorder::default();
        let stale = CreateUpdate::Approve { target: first };
        assert!(matches!(
            reset_worker(&runner, &source, &worker, "main", &stale, PermissionMode::Ask),
            Err(UpdateError::Blocked(b)) if b.target == newer
        ));
        assert!(matches!(
            reset_worker(
                &runner,
                &source,
                &worker,
                "main",
                &CreateUpdate::Ask,
                PermissionMode::Deny
            ),
            Err(UpdateError::Denied {
                into: UpdateTarget::NewWorker { .. },
                ..
            })
        ));
        reset_worker(
            &runner,
            &source,
            &worker,
            "main",
            &CreateUpdate::Ask,
            PermissionMode::Allow,
        )
        .unwrap();
        assert_eq!(head(&worker), newer.as_str());
    }

    #[test]
    fn shas_are_validated() {
        assert!(Sha::try_from("abc".to_string()).is_err());
        assert!(Sha::try_from("g".repeat(40)).is_err());
        assert_eq!(Sha::try_from("A".repeat(40)).unwrap().as_str(), "a".repeat(40));
    }
}
