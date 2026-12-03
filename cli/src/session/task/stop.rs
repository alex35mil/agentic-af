//! The session task's stop sequence: close stdin, then SIGTERM, then SIGKILL, each after its deadline.

use super::*;

impl SessionTask {
    /// Starts stopping pi for `reason`; a later stop only waits for the first.
    pub(super) fn begin_stop(&mut self, reason: StopReason, done: Option<oneshot::Sender<StopOutcome>>) {
        self.stop_waiters.extend(done);
        if self.stopping.is_some() {
            return;
        }
        self.pi_tx = None; // closes pi's stdin once the writer drains
        self.stopping = Some(Stopping {
            reason,
            phase: StopPhase::Closing,
            deadline: Instant::now() + self.config.stop.terminate_after.get(),
        });
        self.sync_shared();
    }

    /// Whether the daemon is restarting this session: prompts are refused until the new pi runs.
    pub(super) fn restarting(&self) -> bool {
        match self.stopping.as_ref().map(|s| s.reason) {
            Some(StopReason::Restart) => true,
            Some(StopReason::Requested | StopReason::DaemonShutdown) | None => false,
        }
    }

    pub(super) fn advance_stop(&mut self) {
        let Some(stopping) = &mut self.stopping else {
            return;
        };
        let key = lock(&self.shared).key;
        let (signal, next, after) = match stopping.phase {
            StopPhase::Closing => {
                crate::log!("session {key}: pi didn't exit after stdin closed; sending SIGTERM");
                (
                    Signal::SIGTERM,
                    StopPhase::Terminating,
                    self.config.stop.kill_after.get(),
                )
            }
            StopPhase::Terminating => {
                crate::log!("session {key}: pi didn't exit after SIGTERM; sending SIGKILL");
                (Signal::SIGKILL, StopPhase::Killed, Duration::from_secs(3600))
            }
            StopPhase::Killed => return,
        };
        stopping.phase = next;
        stopping.deadline = Instant::now() + after;
        self.signal(signal);
    }

    pub(super) fn signal(&self, signal: Signal) {
        if let Some(pgid) = self.pgid {
            let _ = killpg(pgid, signal);
        }
    }
}
