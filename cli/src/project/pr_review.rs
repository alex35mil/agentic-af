//! An incoming-PR review the pi package's `/pr` tools recorded for a checkout ([`pr_review`]), which a worker's
//! deletion reads to tell a pristine review from leftover work. A contract with the pi package; see "Workers" in
//! docs/design.md. Reading is forgiving: a missing, unreadable, or unknown record means "no review", never a refusal.

use std::path::{Path, PathBuf};

use serde::Deserialize;

use super::SHARED_PATH;

/// An incoming-PR review the pi package's `/pr` tools recorded for this checkout. The record is
/// `.piton/.local/pull-requests/<number>/checkout.json`; the fields read here are a contract with
/// `pi/workflows/extensions/pr/state.ts` (see "Workers" in docs/design.md).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PrReview {
    /// Review or fixes, with HEAD, index, and files on disk exactly as the tool left them and nothing untracked.
    Pristine { number: u64 },
    /// Review or fixes that the maintainer changed since; Git status reports the changes.
    Changed { number: u64 },
    /// A rebase in progress or unpublished, or a fix commit not yet published: commits or progress on no branch.
    Unpublished { number: u64, phase: &'static str },
}

/// The review recorded for this checkout, if any. Records for other checkouts, finished (`prepared`, `restored`)
/// reviews, and unreadable records don't count.
pub fn pr_review(checkout: &Path) -> Option<PrReview> {
    let records = checkout.join(SHARED_PATH).join("pull-requests");
    let canonical = std::fs::canonicalize(checkout).ok()?;
    std::fs::read_dir(&records).ok()?.flatten().find_map(|entry| {
        let number: u64 = entry.file_name().to_str()?.parse().ok()?;
        let record: ReviewRecord =
            serde_json::from_slice(&std::fs::read(entry.path().join("checkout.json")).ok()?).ok()?;
        if std::fs::canonicalize(&record.location.root).ok()? != canonical {
            return None;
        }
        match record.phase {
            ReviewPhase::Prepared | ReviewPhase::Restored => None,
            ReviewPhase::ContributorReview | ReviewPhase::Fixes => {
                let state = record.workspace?;
                Some(match matches_review(&canonical, &state) {
                    true => PrReview::Pristine { number },
                    false => PrReview::Changed { number },
                })
            }
            ReviewPhase::Rebasing => Some(PrReview::Unpublished {
                number,
                phase: "rebase",
            }),
            ReviewPhase::Rebased => Some(PrReview::Unpublished {
                number,
                phase: "rebase result",
            }),
            ReviewPhase::CommittingFixes | ReviewPhase::CommittedFixes => Some(PrReview::Unpublished {
                number,
                phase: "fix commit",
            }),
        }
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum ReviewPhase {
    Prepared,
    ContributorReview,
    Fixes,
    Rebasing,
    Rebased,
    CommittingFixes,
    CommittedFixes,
    Restored,
}

#[derive(Deserialize)]
struct ReviewRecord {
    phase: ReviewPhase,
    location: ReviewLocation,
    workspace: Option<ReviewWorkspace>,
}

#[derive(Deserialize)]
struct ReviewLocation {
    root: PathBuf,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReviewWorkspace {
    head_sha: String,
    index_tree: String,
    disk_commit: String,
}

fn matches_review(checkout: &Path, state: &ReviewWorkspace) -> bool {
    let sha = |s: &str| s.len() >= 40 && s.bytes().all(|b| b.is_ascii_hexdigit());
    if ![&state.head_sha, &state.index_tree, &state.disk_commit]
        .iter()
        .all(|s| sha(s))
    {
        return false;
    }
    let head = git_ok(checkout, &["rev-parse", "--verify", "HEAD"]);
    let detached = git_ok(checkout, &["symbolic-ref", "--quiet", "HEAD"]).is_err();
    let index = git_ok(checkout, &["write-tree"]);
    if head.as_deref() != Ok(state.head_sha.as_str()) || !detached || index.as_deref() != Ok(state.index_tree.as_str())
    {
        return false;
    }
    // The files on disk against the recorded disk commit, through a throwaway index so the real one is untouched.
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default();
    let scratch = std::env::temp_dir().join(format!("piton-pr-review-{}-{nanos}.index", std::process::id()));
    let with_index = |args: &[&str]| {
        super::git::command(checkout, args)
            .env("GIT_INDEX_FILE", &scratch)
            .output()
            .ok()
    };
    let ok = |out: Option<std::process::Output>| out.filter(|o| o.status.success());
    let clean = ok(with_index(&["read-tree", &state.disk_commit])).is_some()
        && ok(with_index(&["update-index", "-q", "--refresh"])).is_some()
        && ok(with_index(&["diff-files", "--quiet", "--ignore-submodules=all"])).is_some()
        && ok(with_index(&["ls-files", "--others", "--exclude-standard", "-z"])).is_some_and(|o| o.stdout.is_empty());
    let _ = std::fs::remove_file(&scratch);
    clean
}

use super::git::read as git_ok;
