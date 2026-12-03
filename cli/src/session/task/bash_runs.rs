//! The session task's bash calls run by the daemon (`commands.rs`): running an approved call, the block question when
//! one is refused, and the user's decision.

use super::*;

impl SessionTask {
    /// A run the agent or pi's process asks the daemon for: a bash call is refused unless it's a sandboxed session's
    /// running call; anything a per-command grant matches runs with it; a rerun, or a widened or host run from pi's
    /// process, is asked of the user.
    pub(super) fn run_command(
        &mut self,
        request: crate::agent::RunRequest,
        reply: oneshot::Sender<crate::agent::RunDecision>,
    ) {
        use crate::agent::RunDecision;
        let key = lock(&self.shared).key;
        let Some(commands) = &self.commands else {
            let _ = reply.send(RunDecision::NotRun {
                reason: "only a sandboxed session runs commands through the daemon".into(),
            });
            return;
        };
        match commands.decide(&mut self.calls, &request) {
            commands::First::Decided(decision) => {
                match &decision {
                    // Every call runs here; only a widened or host one is worth a line in the daemon log.
                    RunDecision::Run(approved) => match &approved.runtime {
                        crate::agent::Runtime::Session(_) => {}
                        crate::agent::Runtime::Widened { .. } => {
                            crate::log!("session {key}: running a command with its per-command grant");
                        }
                        crate::agent::Runtime::Host { .. } => {
                            crate::log!("session {key}: running a command on the host by its per-command entry");
                        }
                    },
                    RunDecision::NotRun { reason } => crate::log!("session {key}: command request refused: {reason}"),
                }
                let decision = self.with_gate_user(decision);
                let _ = reply.send(decision);
            }
            commands::First::Ask {
                refusals,
                tag,
                note,
                widen,
            } => {
                let reason = request.reason.clone();
                let asker = match &request.origin {
                    crate::agent::run::Origin::Pi { .. } => crate::agent::question::Asker::Pi { reason },
                    crate::agent::run::Origin::BashCall { .. } | crate::agent::run::Origin::Typed { .. } => {
                        crate::agent::question::Asker::Agent { reason }
                    }
                };
                self.next_internal += 1;
                let question = commands.question(
                    format!("piton:question:{}", self.next_internal),
                    &request,
                    asker,
                    refusals,
                    note,
                    &widen,
                );
                crate::log!("session {key}: asking to run a command outside the sandbox");
                self.ask_question(question, request, tag, widen, reply);
            }
        }
    }

    /// The block question waits its turn: `rpc` clients get it as pi's dialog, kept for replay until answered; `view`
    /// clients get the typed question in the state instead.
    pub(super) fn ask_question(
        &mut self,
        question: crate::agent::question::Question,
        request: crate::agent::RunRequest,
        tag: String,
        widen: commands::Widen,
        reply: oneshot::Sender<crate::agent::RunDecision>,
    ) {
        self.enqueue(Question::Block(Box::new(commands::PendingQuestion {
            question,
            stage: commands::Stage::Choice,
            request,
            tag,
            widen,
            reply,
        })));
    }

    /// A call that failed in the session's own sandbox: asked about when a block recorded for it is one an approved
    /// rerun lifts, otherwise reported to the agent with its blocks.
    pub(super) fn run_failed(
        &mut self,
        request: crate::agent::RunRequest,
        last: bool,
        reply: oneshot::Sender<crate::agent::Failed>,
    ) {
        use crate::agent::Failed;
        let key = lock(&self.shared).key;
        let Some(commands) = &self.commands else {
            let _ = reply.send(Failed::Report {
                blocks: Vec::new(),
                note: None,
            });
            return;
        };
        match commands.after_failure(&mut self.calls, &request, last) {
            commands::AfterFailure::Wait => {
                let _ = reply.send(Failed::Wait);
            }
            commands::AfterFailure::Report { blocks, note } => {
                if !blocks.is_empty() {
                    crate::log!(
                        "session {key}: a command failed on blocks not asked about: {}",
                        blocks.join("; ")
                    );
                }
                let _ = reply.send(Failed::Report { blocks, note });
            }
            commands::AfterFailure::Ask {
                blocks,
                refusals,
                tag,
                note,
            } => {
                self.next_internal += 1;
                let question = commands.question(
                    format!("piton:question:{}", self.next_internal),
                    &request,
                    crate::agent::question::Asker::Piton,
                    refusals,
                    note,
                    &commands::Widen::All,
                );
                crate::log!(
                    "session {key}: a command failed on a block; asking to run it again: {}",
                    blocks.join("; ")
                );
                let (decided, decision) = oneshot::channel();
                self.ask_question(question, request, tag, commands::Widen::All, decided);
                let _ = reply.send(Failed::Asked { blocks, decision });
            }
        }
    }

    /// An `rpc` client's answer to the block question's dialog: show it again, switch the runtime, ask for the
    /// pattern, or decide.
    pub(super) fn answer_question(
        &mut self,
        pending: Box<commands::PendingQuestion>,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        let next = commands::rpc_answer(pending.stage, &pending.question, answer);
        let mut pending = pending;
        match next {
            commands::Next::Decided(answer) => return self.decide_question(*pending, answer),
            commands::Next::AskAgain => pending.stage = commands::Stage::Choice,
            commands::Next::Switch => {
                pending.question = pending.question.switched();
                pending.stage = commands::Stage::Choice;
            }
            commands::Next::AskPattern(target, scope) => pending.stage = commands::Stage::Pattern(target, scope),
        }
        self.show(Question::Block(pending), deadline);
    }

    /// A `view` client's typed answer to the block question (`session.decide`).
    pub(super) fn decide(&mut self, question: &str, answer: &Value) -> Result<(), String> {
        let gone = || "that question was already answered or expired".to_string();
        match self.questions.showing_block() {
            Some((block, _)) if block.question.id == question => {}
            Some(_) | None => return Err(gone()),
        }
        let answer = crate::agent::question::parse_decision(answer)?;
        let (pending, dialog) = self.questions.take_decided(question).ok_or_else(gone)?;
        // The `rpc` rendering's dialog closes in every attached client.
        self.replay.answer_dialog(&dialog);
        self.decide_question(*pending, answer);
        self.ask_next();
        Ok(())
    }

    /// The user's decision, from either rendering: save the entry when asked, then run or refuse.
    pub(super) fn decide_question(
        &mut self,
        pending: commands::PendingQuestion,
        answer: crate::agent::question::Answer,
    ) {
        use crate::agent::{
            RunDecision,
            question::{Answer, Target},
        };
        let key = lock(&self.shared).key;
        let where_ = |target: Target| match target {
            Target::Sandbox => "in the sandbox",
            Target::Host => "on the host",
        };
        let decision = match answer {
            Answer::Deny(()) => {
                crate::log!("session {key}: the user denied running a command outside the sandbox");
                // The agent mustn't ask again in this run for what the user just declined.
                match &pending.request.origin {
                    crate::agent::run::Origin::BashCall { call_id, .. } => self.calls.decline(call_id),
                    crate::agent::run::Origin::Typed { .. } | crate::agent::run::Origin::Pi { .. } => {}
                }
                RunDecision::NotRun {
                    reason: "the user declined to run it outside the sandbox; don't ask again for this command".into(),
                }
            }
            Answer::Narrowest(crate::agent::answer::Once(target)) => match &self.commands {
                Some(commands) => {
                    crate::log!("session {key}: the user approved running a command {}", where_(target));
                    RunDecision::Run(Box::new(commands.approved_rerun(
                        &pending.request,
                        &pending.tag,
                        target,
                        &pending.widen,
                    )))
                }
                None => return,
            },
            Answer::Session(target) => match &mut self.commands {
                Some(commands) => {
                    crate::log!(
                        "session {key}: the user approved running a command {} for this session",
                        where_(target)
                    );
                    commands.allow_for_session(&pending.question.command, &pending.widen, target);
                    RunDecision::Run(Box::new(commands.approved_rerun(
                        &pending.request,
                        &pending.tag,
                        target,
                        &pending.widen,
                    )))
                }
                None => return,
            },
            Answer::Always(always) => match &mut self.commands {
                Some(commands) => {
                    let target = always.target;
                    let shown = always.pattern.pattern().to_string();
                    let note = match commands.persist(always, &pending.widen) {
                        Ok(path) => format!(" (saved `bash({shown})` in {}; new sessions use it)", path.display()),
                        Err(e) => format!(" (couldn't save the entry for `{shown}`: {e})"),
                    };
                    // The session read its saved entries at launch: the exact command stays approved until it ends.
                    commands.allow_for_session(&pending.question.command, &pending.widen, target);
                    crate::log!(
                        "session {key}: the user approved running a command {}{note}",
                        where_(target)
                    );
                    RunDecision::Run(Box::new(commands.approved_rerun(
                        &pending.request,
                        &pending.tag,
                        target,
                        &pending.widen,
                    )))
                }
                None => return,
            },
        };
        let decision = self.with_gate_user(decision);
        let _ = pending.reply.send(decision);
    }

    /// A command run in a sandbox with a filtered network gets the gate as its own proxy user, named by its tag, so the
    /// gate decides its connections under its policy and the question names its command. Forgotten when its call ends.
    pub(super) fn with_gate_user(&mut self, decision: crate::agent::RunDecision) -> crate::agent::RunDecision {
        use crate::agent::{RunDecision, Runtime};
        let Some(network) = &mut self.network else {
            return decision;
        };
        match decision {
            RunDecision::Run(mut approved) => {
                match &mut approved.runtime {
                    Runtime::Session(policy) | Runtime::Widened { policy, .. } => {
                        let user = policy.tag.clone();
                        network.issue(&user, policy);
                    }
                    Runtime::Host { .. } => {}
                }
                RunDecision::Run(approved)
            }
            not_run @ RunDecision::NotRun { .. } => not_run,
        }
    }
}
