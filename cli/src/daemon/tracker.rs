//! A workspace's tracker for the apps' creation route (`crate::tracker`): read with the credential a session there
//! would send, under the trust the user decided (never a new question).

use std::path::Path;

use super::Daemon;
use crate::tracker::{self, List, Listing, Timings, TrackerError};

impl Daemon {
    fn tracker_context<'a>(
        &'a self,
        config: &'a crate::config::DaemonConfig,
        trust: &'a (
                dyn Fn(&crate::project::Workspace) -> Result<crate::trust::TrustState, crate::launch::LaunchError>
                    + Send
                    + Sync
            ),
    ) -> tracker::Context<'a> {
        tracker::Context {
            config,
            integrations: &self.integrations,
            base_env: &self.base_env,
            trust,
        }
    }

    /// One list of `workspace`'s tracker's open items that no worker is for yet.
    pub async fn tracker_issues(&self, workspace: &Path, list: List) -> Result<Listing, TrackerError> {
        let config = self.config();
        let trust = |workspace: &crate::project::Workspace| self.trust_state(workspace);
        let started = std::time::Instant::now();
        let (result, timings) = tracker::list(&self.tracker_context(&config, &trust), workspace, list).await;
        let what = match list {
            List::Priority => "priority list",
            List::Recent => "recent list",
        };
        log(what, workspace, started, &timings, &result);
        result
    }

    /// The open items of `workspace`'s tracker that `query` finds.
    pub async fn tracker_search(&self, workspace: &Path, query: &str) -> Result<Listing, TrackerError> {
        let config = self.config();
        let trust = |workspace: &crate::project::Workspace| self.trust_state(workspace);
        let started = std::time::Instant::now();
        let (result, timings) = tracker::search(&self.tracker_context(&config, &trust), workspace, query).await;
        log("search", workspace, started, &timings, &result);
        result
    }
}

/// The outcome with each step's time, never the query or any credential: errors name variables and hosts, never
/// values.
fn log(
    what: &str,
    workspace: &Path,
    started: std::time::Instant,
    timings: &Timings,
    result: &Result<Listing, TrackerError>,
) {
    let ms = started.elapsed().as_millis();
    let place = workspace.display();
    match result {
        Ok(Listing::Ready { items, .. }) => {
            crate::log!("tracker {what} in {place}: {} items in {ms}ms ({timings})", items.len())
        }
        Ok(Listing::WorkflowsOff { .. }) => crate::log!("tracker {what} in {place}: workflows off ({ms}ms)"),
        Ok(Listing::NoTracker(_)) => crate::log!("tracker {what} in {place}: no tracker ({ms}ms)"),
        Err(e) => crate::log!("tracker {what} in {place} failed after {ms}ms ({timings}): {e}"),
    }
}
