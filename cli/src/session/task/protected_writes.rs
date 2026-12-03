//! The session task's protected-file changes (`crate::agent::protected`): a write, delete, or rename the agent asks
//! for, shown for the user's review, and applied on approval.

use super::*;

impl SessionTask {
    /// A change to a protected file the agent asked for: refused unless the paths are this session's protected files
    /// (and, for a delete or rename, the entries are as it needs); otherwise asked of the user with a dialog every client
    /// shows. Every change asks.
    pub(super) fn protected(&mut self, ask: crate::agent::ProtectedAsk) {
        use crate::agent::{ChangeOutcome, ProtectedAsk};
        match ask {
            ProtectedAsk::Write { request, reply } => self.protected_write(request, reply),
            ProtectedAsk::Delete { request, reply } => match crate::agent::check_delete(&self.protected, &request.path)
            {
                Ok(entry) => self.enqueue(Question::Protected(PendingChange::Delete(PendingDelete {
                    root: entry.root,
                    path: entry.path,
                    controls: entry.controls,
                    reply,
                }))),
                Err(reason) => {
                    let _ = reply.send(ChangeOutcome::Refused { reason });
                }
            },
            ProtectedAsk::Rename { request, reply } => {
                match crate::agent::check_rename(&self.protected, &request.from, &request.to) {
                    Ok((from, to)) => self.enqueue(Question::Protected(PendingChange::Rename(PendingRename {
                        from_root: from.root,
                        from: from.path,
                        from_controls: from.controls,
                        to_root: to.root,
                        to: to.path,
                        to_controls: to.controls,
                        reply,
                    }))),
                    Err(reason) => {
                        let _ = reply.send(ChangeOutcome::Refused { reason });
                    }
                }
            }
        }
    }

    pub(super) fn protected_write(
        &mut self,
        request: crate::agent::WriteRequest,
        reply: oneshot::Sender<crate::agent::WriteOutcome>,
    ) {
        use crate::agent::WriteOutcome;
        // The path as the file system will resolve it: the existing parent's canonical path and the name.
        let path = crate::agent::canonical_target(&request.path);
        let Some(file) = self.protected.check(&path) else {
            let _ = reply.send(WriteOutcome::Refused {
                reason: format!(
                    "{} isn't a protected file of this session; write it with the write or edit tool",
                    request.path.display()
                ),
            });
            return;
        };
        self.enqueue(Question::Protected(PendingChange::Write(PendingWrite {
            root: file.root,
            path,
            controls: file.controls,
            content: request.content,
            reply,
        })));
    }

    /// A client's answer to a protected change's dialog.
    pub(super) fn answer_protected(
        &mut self,
        change: PendingChange,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        match change {
            PendingChange::Write(write) => self.answer_protected_write(write, answer),
            PendingChange::Delete(delete) => self.answer_protected_delete(delete, deadline, answer),
            PendingChange::Rename(rename) => self.answer_protected_rename(rename, deadline, answer),
        }
    }

    /// Delete or not, and tell the agent; the first option asks again.
    pub(super) fn answer_protected_delete(
        &mut self,
        pending: PendingDelete,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::{
            ChangeAnswer, ChangeOutcome, Removable, Removed, answer::Once, read_change_answer, remove_entry,
        };
        let key = lock(&self.shared).key;
        let outcome = match read_change_answer(answer) {
            None => return self.show(Question::Protected(PendingChange::Delete(pending)), deadline),
            Some(ChangeAnswer::Narrowest(Once(()))) => {
                match remove_entry(&pending.root, &pending.path, Removable::FileOrLink) {
                    Ok(Removed::Removed) => {
                        crate::log!("session {key}: protected delete of {} approved", pending.path.display());
                        ChangeOutcome::Done
                    }
                    Ok(Removed::Missing) => ChangeOutcome::Refused {
                        reason: format!("approved, but {} no longer exists", pending.path.display()),
                    },
                    Err(e) => ChangeOutcome::Refused {
                        reason: format!("approved, but can't delete {}: {e}", pending.path.display()),
                    },
                }
            }
            Some(ChangeAnswer::Deny(())) => {
                crate::log!("session {key}: protected delete of {} denied", pending.path.display());
                ChangeOutcome::Denied
            }
            Some(ChangeAnswer::Session(never) | ChangeAnswer::Always(never)) => match never {},
        };
        let _ = pending.reply.send(outcome);
    }

    /// Rename or not, and tell the agent; the first option asks again.
    pub(super) fn answer_protected_rename(
        &mut self,
        pending: PendingRename,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::{ChangeAnswer, ChangeOutcome, answer::Once, read_change_answer, rename_entry};
        let key = lock(&self.shared).key;
        let outcome = match read_change_answer(answer) {
            None => return self.show(Question::Protected(PendingChange::Rename(pending)), deadline),
            Some(ChangeAnswer::Narrowest(Once(()))) => {
                match rename_entry(&pending.from_root, &pending.from, &pending.to_root, &pending.to) {
                    Ok(()) => {
                        crate::log!(
                            "session {key}: protected rename of {} to {} approved",
                            pending.from.display(),
                            pending.to.display()
                        );
                        ChangeOutcome::Done
                    }
                    Err(e) => ChangeOutcome::Refused {
                        reason: format!("approved, but can't rename {}: {e}", pending.from.display()),
                    },
                }
            }
            Some(ChangeAnswer::Deny(())) => {
                crate::log!("session {key}: protected rename of {} denied", pending.from.display());
                ChangeOutcome::Denied
            }
            Some(ChangeAnswer::Session(never) | ChangeAnswer::Always(never)) => match never {},
        };
        let _ = pending.reply.send(outcome);
    }

    /// A client's answer to a protected write's dialog: write or not, and tell the agent.
    pub(super) fn answer_protected_write(&mut self, pending: PendingWrite, answer: &Map<String, Value>) {
        use crate::agent::{WriteAnswer, WriteApproval, WriteOutcome, answer::Once, read_write_answer, write_approved};
        let key = lock(&self.shared).key;
        let outcome = match read_write_answer(answer) {
            WriteAnswer::Narrowest(Once(WriteApproval { content, notes })) => {
                let modified = content.as_ref().is_some_and(|c| *c != pending.content);
                let content = content.unwrap_or(pending.content);
                match write_approved(&pending.root, &pending.path, &content) {
                    Ok(()) => {
                        crate::log!("session {key}: protected write to {} approved", pending.path.display());
                        WriteOutcome::Approved {
                            modified,
                            content,
                            notes,
                        }
                    }
                    Err(e) => WriteOutcome::Refused {
                        reason: format!("approved, but can't write {}: {e}", pending.path.display()),
                    },
                }
            }
            WriteAnswer::Deny(notes) => {
                crate::log!("session {key}: protected write to {} rejected", pending.path.display());
                WriteOutcome::Rejected { notes }
            }
            WriteAnswer::Session(never) | WriteAnswer::Always(never) => match never {},
        };
        let _ = pending.reply.send(outcome);
    }
}
