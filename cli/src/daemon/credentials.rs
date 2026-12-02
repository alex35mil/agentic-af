//! Refreshing credentials behind fnox's proxy: the proxy reads each secret once when a session starts, and fnox's daemon
//! (when the user turns it on) keeps serving a value until it's cleared. A refresh clears the chosen secrets from fnox's
//! daemon, then restarts the live sessions whose proxy rules use them, each on its file (the conversation stays).
//!
//! Restarts never cut a turn: when any affected session is busy (working, waiting for an answer, stopping), the client
//! asks the user first, and the refresh then waits until every one of them is idle at the same moment. The wait is the
//! daemon's ([`Refresh`]), pushed in the daemon state, so any client sees it and can cancel it. One refresh at a time.

use std::{collections::BTreeMap, sync::Arc};

use serde::{Deserialize, Serialize};

use super::Daemon;
use crate::{
    launch::fnox::{Clear, Cleared, Runner},
    session::{Lifecycle, SessionKey, SessionStatus, StopReason, lock},
};

/// How long a restarted session may take to be live again: a launch behind fnox reads every secret (seconds), and a
/// session whose launch hangs is reported as failed rather than holding the refresh.
const RESTART_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// Why one session's restart didn't bring it back.
#[derive(Debug, thiserror::Error)]
enum RestartError {
    #[error("it isn't running")]
    NotLive,
    #[error("it was stopped or removed while it restarted")]
    Gone,
    #[error("{0}")]
    Failed(String),
    #[error("it didn't come back within {}s", RESTART_TIMEOUT.as_secs())]
    TimedOut,
}

/// Which secrets a refresh is for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Secrets {
    /// Every secret: the whole cache, and every session behind the proxy.
    All,
    /// These, and the sessions whose rules use any of them.
    Named { names: Vec<String> },
}

impl Secrets {
    fn covers(&self, secrets: &[String]) -> bool {
        match self {
            Secrets::All => true,
            Secrets::Named { names } => secrets.iter().any(|s| names.contains(s)),
        }
    }

    fn clear(&self) -> Clear {
        match self {
            Secrets::All => Clear::All,
            Secrets::Named { names } => Clear::Secrets(names.clone()),
        }
    }
}

/// A live session behind the proxy, as a refresh sees it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Affected {
    pub session: SessionKey,
    pub title: Option<String>,
    pub status: SessionStatus,
}

/// One secret the live sessions' proxies use, and the sessions that use it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct InUse {
    pub secret: String,
    pub sessions: Vec<SessionKey>,
}

/// What `credentials.list` answers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Listing {
    /// No live session runs behind fnox's proxy: nothing to refresh.
    FnoxOff,
    Ready {
        secrets: Vec<InUse>,
        /// The live sessions behind the proxy, for the titles.
        sessions: Vec<Affected>,
    },
}

/// The daemon's credential refresh, as `daemon.state` carries it (`credential_refresh`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Shown {
    /// None has waited since the daemon started.
    None,
    /// One waits for its sessions to be idle.
    Waiting {
        secrets: Secrets,
        /// The sessions it restarts, with their status now.
        sessions: Vec<Affected>,
    },
    /// The last one that waited ended so: shown until the next refresh starts.
    Ended(Outcome),
    /// Its sessions are restarting.
    Restarting,
    /// The last one that waited was canceled.
    Canceled,
}

/// How a refresh ended: what the reply (when it didn't wait) and the `credentials_refreshed` field carry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Outcome {
    pub restarted: Vec<SessionKey>,
    /// Sessions whose restart failed, each with why.
    pub failed: Vec<Failed>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Failed {
    pub session: SessionKey,
    pub message: String,
}

/// What `credentials.refresh` answers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Reply {
    /// Some sessions are busy and the request didn't say to wait: nothing changed. Ask the user, then send again with
    /// `wait`.
    Busy { sessions: Vec<Affected> },
    /// The refresh waits for these sessions; the daemon state shows it until it ends.
    Waiting { sessions: Vec<Affected> },
    /// Done now.
    Done(Outcome),
}

/// Why a refresh is refused.
#[derive(Debug, thiserror::Error)]
pub enum RefreshError {
    #[error("no live session runs behind fnox's proxy")]
    FnoxOff,
    #[error("no live session uses those secrets")]
    NoSessions,
    #[error("another credential refresh is waiting or restarting; cancel it, or wait for it to end")]
    AlreadyRunning,
    #[error(transparent)]
    Fnox(#[from] crate::launch::fnox::FnoxError),
}

/// The daemon's one refresh. Changed only by [`Refresh::next`]; restarting is the step between `Waiting` and `Ended`.
#[derive(Debug, Default)]
pub enum Refresh {
    /// None has waited since the daemon started.
    #[default]
    None,
    Waiting {
        secrets: Secrets,
        sessions: Vec<SessionKey>,
    },
    /// Its sessions are restarting.
    Restarting,
    Ended(Outcome),
    Canceled,
}

/// What happens to a refresh.
#[derive(Debug)]
pub enum Event {
    /// A refresh starts waiting for `sessions`.
    Wait {
        secrets: Secrets,
        sessions: Vec<SessionKey>,
    },
    /// The live sessions changed: their statuses now (a session that ended isn't there).
    Statuses(BTreeMap<SessionKey, SessionStatus>),
    /// The restarts finished.
    Restarted(Outcome),
    Cancel,
}

/// What a transition asks the daemon to do.
#[derive(Debug, PartialEq, Eq)]
pub enum Step {
    Nothing,
    /// Every session it waits for is idle (or gone): restart these now.
    Restart(Vec<SessionKey>),
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum TransitionError {
    #[error("another credential refresh is waiting or restarting")]
    AlreadyRunning,
    #[error("no credential refresh is waiting")]
    NotWaiting,
    #[error("no credential refresh is restarting")]
    NotRestarting,
}

/// A transition's result: the next state, or the unchanged one and why the event doesn't apply; and what to do.
pub type Transition = (Result<Refresh, (Refresh, TransitionError)>, Step);

impl Refresh {
    /// The next state after `event`, and what to do.
    pub fn next(self, event: Event) -> Transition {
        let refused = |state: Refresh, e: TransitionError| (Err((state, e)), Step::Nothing);
        match (self, event) {
            (Refresh::None | Refresh::Ended(_) | Refresh::Canceled, Event::Wait { secrets, sessions }) => {
                (Ok(Refresh::Waiting { secrets, sessions }), Step::Nothing)
            }
            (state @ (Refresh::Waiting { .. } | Refresh::Restarting), Event::Wait { .. }) => {
                refused(state, TransitionError::AlreadyRunning)
            }
            (Refresh::Waiting { secrets, sessions }, Event::Statuses(live)) => {
                // A session that ended drops out: it reads the new values when it's resumed.
                let sessions: Vec<SessionKey> = sessions.into_iter().filter(|k| live.contains_key(k)).collect();
                let all_idle = sessions.iter().all(|k| match live.get(k) {
                    Some(SessionStatus::Idle) => true,
                    Some(SessionStatus::Working | SessionStatus::NeedsInput | SessionStatus::Stopping) | None => false,
                });
                match all_idle {
                    true => (Ok(Refresh::Restarting), Step::Restart(sessions)),
                    false => (Ok(Refresh::Waiting { secrets, sessions }), Step::Nothing),
                }
            }
            (
                state @ (Refresh::None | Refresh::Restarting | Refresh::Ended(_) | Refresh::Canceled),
                Event::Statuses(_),
            ) => (Ok(state), Step::Nothing),
            (Refresh::Restarting, Event::Restarted(outcome)) => (Ok(Refresh::Ended(outcome)), Step::Nothing),
            (
                state @ (Refresh::None | Refresh::Waiting { .. } | Refresh::Ended(_) | Refresh::Canceled),
                Event::Restarted(_),
            ) => refused(state, TransitionError::NotRestarting),
            (Refresh::Waiting { .. }, Event::Cancel) => (Ok(Refresh::Canceled), Step::Nothing),
            (state @ (Refresh::None | Refresh::Restarting | Refresh::Ended(_) | Refresh::Canceled), Event::Cancel) => {
                refused(state, TransitionError::NotWaiting)
            }
        }
    }
}

impl Daemon {
    /// The live sessions behind fnox's proxy: each with what it is and the secrets its rules use, and the fnox that runs
    /// its proxy.
    fn behind_proxy(&self) -> Vec<(Affected, Vec<String>, Runner)> {
        lock(&self.sessions)
            .values()
            .filter_map(|handle| {
                let proxy = handle.proxy.as_ref()?;
                let shared = handle.snapshot();
                let affected = Affected {
                    session: handle.key,
                    title: shared.title.clone(),
                    status: shared.status,
                };
                let secrets = proxy.secrets().into_iter().map(str::to_string).collect();
                Some((affected, secrets, proxy.runner()))
            })
            .collect()
    }

    /// `credentials.list`: the secrets the live sessions' proxies use, each with its sessions.
    pub fn credentials(&self) -> Listing {
        let behind = self.behind_proxy();
        if behind.is_empty() {
            return Listing::FnoxOff;
        }
        let mut secrets: BTreeMap<String, Vec<SessionKey>> = BTreeMap::new();
        for (affected, names, _) in &behind {
            for name in names {
                secrets.entry(name.clone()).or_default().push(affected.session);
            }
        }
        Listing::Ready {
            secrets: secrets
                .into_iter()
                .map(|(secret, sessions)| InUse { secret, sessions })
                .collect(),
            sessions: behind.into_iter().map(|(affected, _, _)| affected).collect(),
        }
    }

    /// The refresh, for the daemon state. Restarting shows as still waiting, on its sessions: the dialog closes when
    /// they're back.
    pub fn credential_refresh(&self) -> Shown {
        let refresh = lock(&self.refresh);
        let live = lock(&self.sessions);
        let shown = |key: &SessionKey| {
            let shared = live.get(key)?.snapshot();
            Some(Affected {
                session: *key,
                title: shared.title,
                status: shared.status,
            })
        };
        match &*refresh {
            Refresh::None => Shown::None,
            Refresh::Waiting { secrets, sessions } => Shown::Waiting {
                secrets: secrets.clone(),
                sessions: sessions.iter().filter_map(shown).collect(),
            },
            Refresh::Restarting => Shown::Restarting,
            Refresh::Ended(outcome) => Shown::Ended(outcome.clone()),
            Refresh::Canceled => Shown::Canceled,
        }
    }

    /// Applies `event` to the refresh, under its lock, and pushes the change: what to do next, or why it doesn't apply.
    fn refresh_event(&self, event: Event) -> Result<Step, TransitionError> {
        let mut refresh = lock(&self.refresh);
        let current = std::mem::take(&mut *refresh);
        let (next, step) = current.next(event);
        let result = match next {
            Ok(next) => {
                *refresh = next;
                Ok(step)
            }
            Err((kept, e)) => {
                *refresh = kept;
                Err(e)
            }
        };
        drop(refresh);
        let _ = self.list_changed.send(());
        result
    }

    /// `credentials.refresh`: clears `secrets` from fnox's daemon and restarts the sessions that use them, now when all
    /// are idle; otherwise `busy` (without `wait`) or a waiting refresh.
    pub async fn refresh_credentials(self: &Arc<Self>, secrets: Secrets, wait: bool) -> Result<Reply, RefreshError> {
        let behind = self.behind_proxy();
        if behind.is_empty() {
            return Err(RefreshError::FnoxOff);
        }
        let affected: Vec<(Affected, Runner)> = behind
            .into_iter()
            .filter(|(_, names, _)| secrets.covers(names))
            .map(|(affected, _, runner)| (affected, runner))
            .collect();
        if affected.is_empty() {
            return Err(RefreshError::NoSessions);
        }
        let busy: Vec<Affected> = affected
            .iter()
            .map(|(a, _)| a)
            .filter(|a| match a.status {
                SessionStatus::Idle => false,
                SessionStatus::Working | SessionStatus::NeedsInput | SessionStatus::Stopping => true,
            })
            .cloned()
            .collect();
        if !busy.is_empty() && !wait {
            return Ok(Reply::Busy { sessions: busy });
        }
        match &*lock(&self.refresh) {
            Refresh::Waiting { .. } | Refresh::Restarting => return Err(RefreshError::AlreadyRunning),
            Refresh::None | Refresh::Ended(_) | Refresh::Canceled => {}
        }
        // Cleared first: a session started while the refresh waits reads the new values, and a failed clear changes
        // nothing.
        let mut runners: Vec<Runner> = Vec::new();
        for (_, runner) in &affected {
            if !runners.contains(runner) {
                runners.push(runner.clone());
            }
        }
        let clear = secrets.clear();
        for runner in &runners {
            match runner.clear(&clear).await? {
                Cleared::NotRunning => crate::log!("credentials: fnox's daemon isn't running; nothing to clear"),
                Cleared::Cleared => crate::log!("credentials: cleared {clear:?} from fnox's daemon"),
            }
        }
        let keys: Vec<SessionKey> = affected.iter().map(|(a, _)| a.session).collect();
        let sessions: Vec<Affected> = affected.into_iter().map(|(a, _)| a).collect();
        self.refresh_event(Event::Wait {
            secrets,
            sessions: keys,
        })
        .map_err(|_| RefreshError::AlreadyRunning)?;
        // Decided at once: all idle restarts now, and the reply waits for it.
        match self.refresh_event(Event::Statuses(self.live_statuses())) {
            Ok(Step::Restart(keys)) => Ok(Reply::Done(self.restart_and_end(keys).await)),
            Ok(Step::Nothing) | Err(_) => {
                crate::log!("credentials: waiting for {} busy session(s)", busy.len());
                Ok(Reply::Waiting { sessions })
            }
        }
    }

    /// `credentials.cancel`: drops the waiting refresh. What was cleared stays cleared.
    pub fn cancel_credential_refresh(&self) -> Result<(), TransitionError> {
        self.refresh_event(Event::Cancel)?;
        crate::log!("credentials: refresh canceled");
        Ok(())
    }

    fn live_statuses(&self) -> BTreeMap<SessionKey, SessionStatus> {
        lock(&self.sessions)
            .iter()
            .map(|(key, handle)| (*key, handle.snapshot().status))
            .collect()
    }

    /// Moves a waiting refresh on after the live sessions changed: restarts its sessions once all are idle. Run on
    /// every session-list change.
    pub(super) fn credential_refresh_tick(self: &Arc<Self>) {
        match &*lock(&self.refresh) {
            Refresh::Waiting { .. } => {}
            Refresh::None | Refresh::Restarting | Refresh::Ended(_) | Refresh::Canceled => return,
        }
        match self.refresh_event(Event::Statuses(self.live_statuses())) {
            Ok(Step::Restart(keys)) => {
                let daemon = self.clone();
                tokio::spawn(async move {
                    daemon.restart_and_end(keys).await;
                });
            }
            Ok(Step::Nothing) | Err(_) => {}
        }
    }

    /// Restarts `keys`, then ends the refresh with the outcome.
    async fn restart_and_end(self: &Arc<Self>, keys: Vec<SessionKey>) -> Outcome {
        let outcome = self.restart_all(keys).await;
        if let Err(e) = self.refresh_event(Event::Restarted(outcome.clone())) {
            crate::log!("credentials: {e}");
        }
        outcome
    }

    /// Restarts each session, in parallel: stops it, then resumes it on its file.
    async fn restart_all(self: &Arc<Self>, keys: Vec<SessionKey>) -> Outcome {
        let mut restarts = tokio::task::JoinSet::new();
        for key in keys {
            let daemon = self.clone();
            restarts.spawn(async move { (key, daemon.restart_session(key).await) });
        }
        let mut outcome = Outcome {
            restarted: Vec::new(),
            failed: Vec::new(),
        };
        while let Some(joined) = restarts.join_next().await {
            match joined {
                Ok((key, Ok(()))) => outcome.restarted.push(key),
                Ok((session, Err(e))) => outcome.failed.push(Failed {
                    session,
                    message: e.to_string(),
                }),
                Err(e) => crate::log!("credentials: a restart task failed: {e}"),
            }
        }
        outcome.restarted.sort_unstable();
        crate::log!(
            "credentials: restarted {} session(s), {} failed",
            outcome.restarted.len(),
            outcome.failed.len()
        );
        outcome
    }

    /// Stops a live session for a restart (prompts sent meanwhile are refused); its end resumes it on its file at once
    /// (`pi_ended`). Done once it's live again, or failed with its launch's error.
    async fn restart_session(self: &Arc<Self>, key: SessionKey) -> Result<(), RestartError> {
        let Some(handle) = self.session(key) else {
            return Err(RestartError::NotLive);
        };
        crate::log!("session {key}: restarting for new credentials");
        let mut changed = self.list_changed.subscribe();
        handle.stop(StopReason::Restart).await;
        // The stop returns before the ended hook moves the record on: until then the old pi still looks live. Only a
        // handle other than the stopped one counts as the session back.
        let restarted = || {
            self.session(key)
                .is_some_and(|now| !Arc::ptr_eq(&now.shared, &handle.shared))
        };
        let deadline = tokio::time::Instant::now() + RESTART_TIMEOUT;
        loop {
            let record = self.records.get(key).ok_or(RestartError::Gone)?;
            match record.placement.lifecycle() {
                Some(Lifecycle::Live { .. }) if restarted() => return Ok(()),
                Some(Lifecycle::Failed { error, .. }) => return Err(RestartError::Failed(error.to_string())),
                Some(Lifecycle::Stopped { .. }) | None => return Err(RestartError::Gone),
                Some(Lifecycle::Live { .. } | Lifecycle::Creating { .. }) => {}
            }
            match tokio::time::timeout_at(deadline, changed.recv()).await {
                Ok(Ok(()) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => {}
                Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) | Err(_) => {
                    return Err(RestartError::TimedOut);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn statuses(pairs: &[(SessionKey, SessionStatus)]) -> BTreeMap<SessionKey, SessionStatus> {
        pairs.iter().copied().collect()
    }

    fn waiting(sessions: &[SessionKey]) -> Refresh {
        Refresh::Waiting {
            secrets: Secrets::All,
            sessions: sessions.to_vec(),
        }
    }

    #[test]
    fn waits_until_every_session_is_idle_at_once() {
        use SessionStatus::{Idle, NeedsInput, Working};
        let (next, step) = waiting(&[1, 2]).next(Event::Statuses(statuses(&[(1, Idle), (2, Working)])));
        assert_eq!(step, Step::Nothing);
        let next = next.unwrap();
        // One finishes, the other starts asking: still waiting.
        let (next, step) = next.next(Event::Statuses(statuses(&[(1, NeedsInput), (2, Idle)])));
        assert_eq!(step, Step::Nothing);
        let (next, step) = next
            .unwrap()
            .next(Event::Statuses(statuses(&[(1, Idle), (2, Idle), (3, Working)])));
        assert_eq!(step, Step::Restart(vec![1, 2]));
        let restarting = next.unwrap();
        assert!(matches!(restarting, Refresh::Restarting));
        // Status changes while restarting don't restart again; the outcome ends it.
        let (restarting, step) = restarting.next(Event::Statuses(statuses(&[(1, Idle)])));
        assert_eq!(step, Step::Nothing);
        let outcome = Outcome {
            restarted: vec![1, 2],
            failed: vec![],
        };
        let (ended, _) = restarting.unwrap().next(Event::Restarted(outcome.clone()));
        assert!(matches!(ended.unwrap(), Refresh::Ended(o) if o == outcome));
    }

    #[test]
    fn an_ended_session_drops_out() {
        use SessionStatus::{Idle, Working};
        let (next, step) = waiting(&[1, 2]).next(Event::Statuses(statuses(&[(2, Working)])));
        assert_eq!(step, Step::Nothing);
        assert!(matches!(next.as_ref().unwrap(), Refresh::Waiting { sessions, .. } if sessions == &[2]));
        let (_, step) = next.unwrap().next(Event::Statuses(statuses(&[(2, Idle)])));
        assert_eq!(step, Step::Restart(vec![2]));
        // Every one ended: nothing left to restart.
        let (next, step) = waiting(&[1]).next(Event::Statuses(statuses(&[])));
        assert_eq!(step, Step::Restart(vec![]));
        assert!(matches!(next.unwrap(), Refresh::Restarting));
    }

    #[test]
    fn one_refresh_at_a_time_and_cancel() {
        let (next, _) = Refresh::None.next(Event::Wait {
            secrets: Secrets::Named {
                names: vec!["GH".into()],
            },
            sessions: vec![1],
        });
        let next = next.unwrap();
        let (again, _) = next.next(Event::Wait {
            secrets: Secrets::All,
            sessions: vec![2],
        });
        let (kept, e) = again.unwrap_err();
        assert_eq!(e, TransitionError::AlreadyRunning);
        assert!(matches!(&kept, Refresh::Waiting { sessions, .. } if sessions == &[1]));
        let (canceled, step) = kept.next(Event::Cancel);
        assert_eq!(step, Step::Nothing);
        let canceled = canceled.unwrap();
        assert!(matches!(canceled, Refresh::Canceled));
        // A new refresh may start after one was canceled or ended; not while one restarts.
        let (started, _) = canceled.next(Event::Wait {
            secrets: Secrets::All,
            sessions: vec![3],
        });
        assert!(matches!(started.unwrap(), Refresh::Waiting { .. }));
        let (busy, _) = Refresh::Restarting.next(Event::Wait {
            secrets: Secrets::All,
            sessions: vec![3],
        });
        assert_eq!(busy.unwrap_err().1, TransitionError::AlreadyRunning);
        let (none, _) = Refresh::None.next(Event::Cancel);
        assert_eq!(none.unwrap_err().1, TransitionError::NotWaiting);
        let (restarting, _) = Refresh::Restarting.next(Event::Cancel);
        assert_eq!(restarting.unwrap_err().1, TransitionError::NotWaiting);
        let (none, _) = Refresh::None.next(Event::Restarted(Outcome {
            restarted: vec![],
            failed: vec![],
        }));
        assert_eq!(none.unwrap_err().1, TransitionError::NotRestarting);
        // Statuses without a refresh do nothing.
        let (none, step) = Refresh::None.next(Event::Statuses(statuses(&[(1, SessionStatus::Idle)])));
        assert_eq!(step, Step::Nothing);
        assert!(matches!(none.unwrap(), Refresh::None));
    }

    #[test]
    fn secrets_cover_the_sessions_that_use_them() {
        let named = Secrets::Named {
            names: vec!["GH".into()],
        };
        assert!(named.covers(&["A".into(), "GH".into()]));
        assert!(!named.covers(&["A".into()]));
        assert!(Secrets::All.covers(&[]));
        assert_eq!(named.clear(), Clear::Secrets(vec!["GH".into()]));
        assert_eq!(Secrets::All.clear(), Clear::All);
    }
}
