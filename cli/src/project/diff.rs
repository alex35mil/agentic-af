//! A checkout's diff: the total of what its work would ship, against the merge base of `HEAD` and the remote's
//! base branch, with the checkout's uncommitted and untracked (not ignored) files counted in; and how far its branch is
//! ahead of and behind that base. Read with the daemon's read-only Git ([`super::git`]), on the host, so the checkout's
//! hooks and fsmonitor never run, and nothing in it changes.

use std::path::Path;

use serde::Serialize;

use super::git;

/// How many files a summary lists, biggest change first.
const FILES_LISTED: usize = 20;

/// The change against the base.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Diff {
    /// The branch it's measured against (`main`), as `origin/<base>`'s name.
    pub base: String,
    pub added: u64,
    pub removed: u64,
    /// Files changed in all.
    pub files: u64,
    /// Of those, changed in the working tree or index (not committed yet), or untracked.
    pub uncommitted: u64,
    /// The biggest changes first, at most [`FILES_LISTED`].
    pub listed: Vec<FileDiff>,
    /// The branch's commits the base lacks, and the base's commits the branch lacks.
    pub ahead: u64,
    pub behind: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct FileDiff {
    /// Relative to the checkout.
    pub path: String,
    pub added: u64,
    pub removed: u64,
}

/// Why changes couldn't be read.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum DiffError {
    /// The checkout has no `origin/<base>` to measure against (no remote, never fetched).
    #[error("no origin/{base} to compare with")]
    NoBase { base: String },
    #[error("git: {0}")]
    Git(String),
}

/// The changes in `checkout` against `origin/<base>`.
pub fn read(checkout: &Path, base: &str) -> Result<Diff, DiffError> {
    let remote = format!("origin/{base}");
    let merge_base = git::read(checkout, &["merge-base", "HEAD", &remote])
        .map_err(|_| DiffError::NoBase { base: base.to_string() })?;
    // The working tree (staged and unstaged together) against the merge base: what's committed and what isn't.
    let numstat = git::read(checkout, &["diff", "--numstat", "--no-renames", &merge_base]).map_err(DiffError::Git)?;
    let mut files = parse_numstat(&numstat);
    let uncommitted_tracked =
        git::read(checkout, &["diff", "--name-only", "--no-renames", "HEAD"]).map_err(DiffError::Git)?;
    let mut uncommitted: std::collections::BTreeSet<String> = uncommitted_tracked.lines().map(str::to_string).collect();
    // Untracked files aren't in a diff: each counts its lines as added.
    let untracked = git::read(checkout, &["ls-files", "--others", "--exclude-standard"]).map_err(DiffError::Git)?;
    for path in untracked.lines().filter(|l| !l.is_empty()) {
        let added = std::fs::read(checkout.join(path))
            .map(|bytes| match bytes.contains(&0) {
                // Binary: changed, no lines.
                true => 0,
                false => bytes.split(|b| *b == b'\n').filter(|l| !l.is_empty()).count() as u64,
            })
            .unwrap_or(0);
        files.push(FileDiff {
            path: path.to_string(),
            added,
            removed: 0,
        });
        uncommitted.insert(path.to_string());
    }
    let counts = git::read(
        checkout,
        &["rev-list", "--left-right", "--count", &format!("HEAD...{remote}")],
    )
    .map_err(DiffError::Git)?;
    let (ahead, behind) = parse_counts(&counts);
    let added = files.iter().map(|f| f.added).sum();
    let removed = files.iter().map(|f| f.removed).sum();
    let total = files.len() as u64;
    let uncommitted = files.iter().filter(|f| uncommitted.contains(&f.path)).count() as u64;
    files.sort_by(|a, b| {
        (b.added + b.removed)
            .cmp(&(a.added + a.removed))
            .then(a.path.cmp(&b.path))
    });
    files.truncate(FILES_LISTED);
    Ok(Diff {
        base: base.to_string(),
        added,
        removed,
        files: total,
        uncommitted,
        listed: files,
        ahead,
        behind,
    })
}

/// The branch `checkout` has checked out, or `None` when `HEAD` is detached.
pub fn branch(checkout: &Path) -> Option<String> {
    git::read(checkout, &["symbolic-ref", "--quiet", "--short", "HEAD"]).ok()
}

/// Where `checkout`'s diff and branch come from in Git: its Git directory (`HEAD`, the index) and the common directory
/// (refs), both absolute. They differ in a linked worktree, whose `.git` is a file.
pub fn git_dirs(checkout: &Path) -> Option<(std::path::PathBuf, std::path::PathBuf)> {
    let out = git::read(checkout, &["rev-parse", "--absolute-git-dir", "--git-common-dir"]).ok()?;
    let mut lines = out.lines();
    let git_dir = std::path::PathBuf::from(lines.next()?);
    let common = std::path::PathBuf::from(lines.next()?);
    let common = match common.is_absolute() {
        true => common,
        false => checkout.join(common),
    };
    Some((git_dir, common.canonicalize().ok()?))
}

/// The default branch of `checkout`'s remote, from `refs/remotes/origin/HEAD`.
pub fn default_branch(checkout: &Path) -> Option<String> {
    let head = git::read(
        checkout,
        &["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"],
    )
    .ok()?;
    Some(head.trim_start_matches("origin/").to_string())
}

/// `git diff --numstat` lines: `<added>\t<removed>\t<path>`, `-` for a binary file's counts.
fn parse_numstat(text: &str) -> Vec<FileDiff> {
    text.lines()
        .filter_map(|line| {
            let mut parts = line.splitn(3, '\t');
            let added = parts.next()?;
            let removed = parts.next()?;
            let path = parts.next()?;
            let count = |n: &str| n.parse().unwrap_or(0);
            Some(FileDiff {
                path: path.to_string(),
                added: count(added),
                removed: count(removed),
            })
        })
        .collect()
}

/// `git rev-list --left-right --count A...B`: `<A only>\t<B only>`.
fn parse_counts(text: &str) -> (u64, u64) {
    let mut parts = text.split_whitespace().map(|n| n.parse().unwrap_or(0));
    (parts.next().unwrap_or(0), parts.next().unwrap_or(0))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(dir: &Path, args: &[&str]) {
        let out = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args([
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@t",
                "-c",
                "commit.gpgsign=false",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    /// A remote with `main`, and a clone whose branch committed, staged, edited, and created files, while `main` moved.
    #[test]
    fn counts_everything_that_would_ship_against_the_merge_base() {
        let dir = tempfile::tempdir().unwrap();
        let remote = dir.path().join("remote.git");
        let seed = dir.path().join("seed");
        std::fs::create_dir_all(&seed).unwrap();
        run(&seed, &["init", "-q", "-b", "main"]);
        std::fs::write(seed.join("a.txt"), "1\n2\n3\n").unwrap();
        std::fs::write(seed.join("b.txt"), "x\n").unwrap();
        run(&seed, &["add", "."]);
        run(&seed, &["commit", "-qm", "seed"]);
        run(
            dir.path(),
            &[
                "clone",
                "-q",
                "--bare",
                seed.to_str().unwrap(),
                remote.to_str().unwrap(),
            ],
        );
        let work = dir.path().join("work");
        run(
            dir.path(),
            &["clone", "-q", remote.to_str().unwrap(), work.to_str().unwrap()],
        );
        run(&work, &["checkout", "-qb", "feature"]);
        // Committed: two lines added to a.txt.
        std::fs::write(work.join("a.txt"), "1\n2\n3\n4\n5\n").unwrap();
        run(&work, &["commit", "-qam", "more"]);
        // Staged: b.txt rewritten. Unstaged: a.txt loses a line.
        std::fs::write(work.join("b.txt"), "y\nz\n").unwrap();
        run(&work, &["add", "b.txt"]);
        std::fs::write(work.join("a.txt"), "1\n2\n3\n4\n").unwrap();
        // Untracked, and ignored.
        std::fs::write(work.join("new.txt"), "n1\nn2\nn3\nn4\n").unwrap();
        std::fs::write(work.join(".gitignore"), "build/\n").unwrap();
        std::fs::create_dir_all(work.join("build")).unwrap();
        std::fs::write(work.join("build/out"), "ignored\n").unwrap();
        // main moves on the remote: one commit the branch lacks.
        std::fs::write(seed.join("c.txt"), "c\n").unwrap();
        run(&seed, &["add", "."]);
        run(&seed, &["commit", "-qm", "upstream"]);
        run(&seed, &["push", "-q", remote.to_str().unwrap(), "main"]);
        run(&work, &["fetch", "-q"]);

        let diff = read(&work, "main").unwrap();
        // a.txt: +1 (3 -> 4 lines); b.txt: +2 -1; new.txt: +4; .gitignore: +1. c.txt is main's, not the branch's.
        assert_eq!((diff.added, diff.removed), (8, 1));
        assert_eq!(diff.files, 4);
        assert_eq!(
            diff.uncommitted, 4,
            "a.txt, b.txt, and the untracked new.txt and .gitignore"
        );
        assert_eq!((diff.ahead, diff.behind), (1, 1));
        assert_eq!(diff.listed[0].path, "new.txt");
        assert!(!diff.listed.iter().any(|f| f.path.starts_with("build")));
    }

    #[test]
    fn no_remote_base_is_typed() {
        let dir = tempfile::tempdir().unwrap();
        run(dir.path(), &["init", "-q", "-b", "main"]);
        std::fs::write(dir.path().join("a"), "a\n").unwrap();
        run(dir.path(), &["add", "."]);
        run(dir.path(), &["commit", "-qm", "a"]);
        assert_eq!(read(dir.path(), "main"), Err(DiffError::NoBase { base: "main".into() }));
    }

    #[test]
    fn parses_numstat_and_counts() {
        assert_eq!(
            parse_numstat("3\t1\tsrc/a.rs\n-\t-\timg.png\n"),
            [
                FileDiff {
                    path: "src/a.rs".into(),
                    added: 3,
                    removed: 1
                },
                FileDiff {
                    path: "img.png".into(),
                    added: 0,
                    removed: 0
                },
            ]
        );
        assert_eq!(parse_counts("4\t2\n"), (4, 2));
    }
}
