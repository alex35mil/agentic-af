//! Git as the daemon runs it on the host in checkouts agents work in: read-only and bookkeeping commands only, with
//! nothing the checkout configures running (no fsmonitor, no hooks) and no pager. Commands that change a checkout run in
//! its sandbox instead (`project/update.rs`).

use std::{path::Path, process::Command};

/// `git <args>` in `dir`: its trimmed stdout, or its message (stderr, else stdout) when it fails.
pub fn read(dir: &Path, args: &[&str]) -> Result<String, String> {
    let out = command(dir, args).output().map_err(|e| format!("can't run git: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(if out.stderr.is_empty() {
            &out.stdout
        } else {
            &out.stderr
        });
        return Err(err.trim().to_string());
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// The command itself, for callers that need more than stdout (an index of their own, raw bytes).
pub fn command(dir: &Path, args: &[&str]) -> Command {
    let mut command = Command::new("git");
    command
        .arg("-C")
        .arg(dir)
        .args(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"])
        .args(args)
        .env("GIT_PAGER", "cat")
        // A read never takes the index's lock to refresh it, so it never changes the checkout (and never sets off the
        // daemon's own watch of it, `daemon/context.rs`).
        .env("GIT_OPTIONAL_LOCKS", "0");
    command
}
