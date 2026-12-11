//! The daemon's rate limits: the newest report per account ([`crate::session::limits`]), and which account each live
//! session's providers use ([`crate::session::scope`]), decided at its launch. A session's report goes to its scope for
//! the report's provider; Limits widgets read the scope's newest, whichever session reported it.

use std::collections::BTreeMap;

use crate::session::{
    SessionKey,
    limits::{Kept, Limits, Report},
    scope::LimitsScope,
};

#[derive(Default)]
pub struct Store {
    limits: Limits,
    /// Each live session's scopes, one per provider that reports limits.
    scopes: BTreeMap<SessionKey, Vec<LimitsScope>>,
}

impl Store {
    pub fn launched(&mut self, session: SessionKey, scopes: Vec<LimitsScope>) {
        self.scopes.insert(session, scopes);
    }

    /// A session ended: its scopes go; reports it made stay with their scope until a newer one replaces them.
    pub fn ended(&mut self, session: SessionKey) {
        self.scopes.remove(&session);
    }

    /// A session's report: kept when it's its scope's newest. Says whether it changed. A provider the session has no
    /// scope for (one the daemon doesn't know reports limits) is dropped.
    pub fn report(&mut self, session: SessionKey, report: Report) -> bool {
        let Some(scope) = self.scope(session, &report.provider).cloned() else {
            crate::debug!(
                "session {session}: limits for {} with no scope, dropped",
                report.provider
            );
            return false;
        };
        self.limits.offer(scope, session, report)
    }

    fn scope(&self, session: SessionKey, provider: &str) -> Option<&LimitsScope> {
        self.scopes
            .get(&session)?
            .iter()
            .find(|scope| scope.provider() == provider)
    }

    /// What a session's Limits widget shows for `provider` (its current model's): the scope's newest report, and the scope
    /// itself when the provider has more than one with a report.
    pub fn for_session(&self, session: SessionKey, provider: &str) -> Option<(&Kept, Option<&LimitsScope>)> {
        let scope = self.scope(session, provider)?;
        let kept = self.limits.get(scope)?;
        let named = (self.limits.scopes_of(provider) > 1).then_some(scope);
        Some((kept, named))
    }
}
