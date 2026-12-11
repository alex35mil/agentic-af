//! The session's widgets: the parts the task knows (pi's stats, its watchers, how it runs), the facts the daemon
//! reads for it (`ContextFacts`) and its account's limits (`ContextLimits`), and sending watchers a `context` line
//! whenever what they'd see changed.

use super::*;

impl SessionTask {
    /// A watcher joined: it gets the context it would see now (its own device now among the clients), and the daemon
    /// reads the facts again.
    pub(super) fn watched(&mut self, watcher: ClientId) {
        self.refresh_clients();
        self.context_sent = None;
        self.publish_context();
        // pi's stats now, not at the next settled run: a session resumed after a restart has had no run yet.
        self.internal(Internal::SessionStats);
        self.want_context();
        let _ = watcher;
    }

    /// Something the context's facts or stats follow changed (a run settled, the conversation moved): pi's stats are
    /// asked again, and the daemon reads the facts again. Nothing while no app watches.
    pub(super) fn context_moved(&mut self) {
        if self.watchers.is_empty() {
            return;
        }
        self.internal(Internal::SessionStats);
        self.want_context();
    }

    /// Tells the daemon what the context needs: whether anyone watches, and the provider for the limits.
    pub(super) fn want_context(&self) {
        let wanted = crate::session::ContextWanted {
            watched: !self.watchers.is_empty(),
            provider: self.view.provider().map(str::to_string),
        };
        // The key first: the hook takes the daemon's locks, which mustn't wait while this session's is held.
        let key = lock(&self.shared).key;
        (self.hooks.context_wanted)(key, wanted);
    }

    /// pi's `get_session_stats` answered.
    pub(super) fn on_session_stats(&mut self, data: &Value) {
        self.context.stats = crate::session::context::ContextUse::from_stats(data, self.window_zones);
        self.publish_context();
    }

    /// The clients the Environment widget lists: each watching app by its device, then each attached RPC client.
    pub(super) fn refresh_clients(&mut self) {
        use crate::session::context::ClientKind;
        let mut clients: Vec<ClientKind> = self
            .watchers
            .values()
            .map(|w| ClientKind::App {
                device: w.device,
                name: w.name.clone().filter(|n| !n.trim().is_empty()),
            })
            .collect();
        clients.extend(self.clients.keys().map(|_| ClientKind::Attached));
        self.context.environment.clients = clients;
    }

    /// Sends watchers the context when it differs from what they were last sent.
    pub(super) fn publish_context(&mut self) {
        self.refresh_clients();
        if self.watchers.is_empty() {
            self.context_sent = None;
            return;
        }
        let key = lock(&self.shared).key;
        let context = self.context.context();
        let line: Arc<str> = json!({"type": "context", "session": key, "context": context})
            .to_string()
            .into();
        if self.context_sent.as_ref() == Some(&line) {
            return;
        }
        // Only to watchers that have their snapshot: one waiting for the view's rebuild (every session right after a
        // daemon restart) gets it with its snapshot (`send_waiting_snapshots`), after the session view it belongs to.
        for w in self.watchers.values().filter(|w| !w.awaiting_snapshot) {
            let _ = w.tx.send(line.clone());
        }
        self.context_sent = Some(line);
    }

    /// The context as it is now, to a watcher that just got its snapshot.
    pub(super) fn context_line(&mut self) -> Arc<str> {
        self.refresh_clients();
        let key = lock(&self.shared).key;
        json!({"type": "context", "session": key, "context": self.context.context()})
            .to_string()
            .into()
    }
}
