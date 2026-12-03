//! The session task's question slot (`questions.rs`): showing a question as a dialog, queueing the rest, and what an
//! answer or an expiry frees.

use super::*;

impl SessionTask {
    /// One of the session's questions as a dialog: to every client like a dialog of pi's, and kept for replay until
    /// it's answered, as the session's own (it never holds the slot against itself).
    pub(super) fn show_dialog(&mut self, record: Value) {
        let Value::Object(map) = record else { return };
        let line: Arc<str> = Value::Object(map.clone()).to_string().into();
        self.replay
            .track_as("extension_ui_request", &map, &line, replay::Owner::Piton);
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(line.clone()));
        }
    }

    /// A question waits its turn, and shows at once when the slot is free.
    pub(super) fn enqueue(&mut self, question: Question) {
        crate::log!(
            "session {}: asking a {} question",
            lock(&self.shared).key,
            question.kind()
        );
        self.questions.enqueue(question);
        self.ask_next();
        self.sync_shared();
        self.publish_view_state();
    }

    /// Shows the next question when the slot is free: nothing showing, and no dialog of pi's pending. Called after
    /// everything that can free it.
    pub(super) fn ask_next(&mut self) {
        let pi_dialog = self.replay.pi_dialog_pending();
        while let Some((question, deadline)) =
            self.questions
                .next(pi_dialog, Instant::now(), self.config.approval_timeout)
        {
            let question = match question {
                // The user allowed this operation for the session while it waited: answered without asking.
                Question::Worker(asked) => match asked.operation() {
                    Some(op) if self.workers_allowed.contains(&op) => {
                        asked.approve_for_session();
                        continue;
                    }
                    Some(_) | None => Question::Worker(asked),
                },
                // The stream may have opened or closed since it was queued: decide liftability now.
                Question::Process(process) => Question::Process(self.refresh_live(process)),
                question @ (Question::Protected(_) | Question::Block(_) | Question::Network(_) | Question::Lift(_)) => {
                    question
                }
            };
            self.show(question, deadline);
            return;
        }
    }

    /// Shows `question` under a fresh dialog: from the queue, or again after an answer that decided nothing yet (its
    /// next stage, "Choose an answer below"), keeping the deadline it had.
    pub(super) fn show(&mut self, question: Question, deadline: Option<Instant>) {
        self.next_internal += 1;
        let id = format!("piton:{}:{}", question.kind(), self.next_internal);
        let record = match &question {
            Question::Protected(PendingChange::Write(write)) => {
                // The file as it is now, so the diff is against what the write replaces.
                let before = std::fs::read_to_string(&write.path).ok();
                crate::agent::write_dialog(&id, &write.path, write.controls, before.as_deref(), &write.content)
            }
            Question::Protected(PendingChange::Delete(delete)) => crate::agent::delete_dialog(
                &id,
                &delete.path,
                delete.controls,
                crate::agent::Entry::at(&delete.path).as_ref(),
            ),
            Question::Protected(PendingChange::Rename(rename)) => {
                crate::agent::rename_dialog(&id, &rename.from, rename.from_controls, &rename.to, rename.to_controls)
            }
            Question::Block(block) => match block.stage {
                commands::Stage::Choice => crate::agent::question::rpc_dialog(&id, &block.question),
                commands::Stage::Pattern(target, scope) => {
                    crate::agent::question::rpc_pattern_dialog(&id, &block.question.command, target, scope)
                }
            },
            Question::Process(process) => crate::agent::block::process_dialog(
                &id,
                &process.process,
                &process.refusal,
                &process.live,
                process.offer.as_ref(),
            ),
            Question::Network(network) => {
                let who = match network.waiting.first() {
                    Some(first) => self.who(&first.user),
                    None => "A connection".to_string(),
                };
                crate::agent::block::network_dialog(&id, &who, &network.to.to_string())
            }
            Question::Worker(asked) => asked.dialog(&id),
            Question::Lift(lift) => crate::agent::lift::dialog(
                &id,
                &crate::agent::lift::LiftRequest {
                    targets: lift.targets.clone(),
                    reason: lift.reason.clone(),
                },
            ),
        };
        self.questions.show(question, id, deadline);
        self.show_dialog(record);
    }

    /// A client answered the showing question's dialog: its kind reads the answer.
    pub(super) fn answer(&mut self, showing: Showing, answer: &Map<String, Value>) {
        let Showing { question, deadline, .. } = showing;
        match question {
            Question::Protected(change) => self.answer_protected(change, deadline, answer),
            Question::Block(block) => self.answer_question(block, deadline, answer),
            Question::Process(process) => self.answer_process(process, answer),
            Question::Network(network) => self.answer_network(network, deadline, answer),
            Question::Worker(asked) => self.answer_worker_question(asked, deadline, answer),
            Question::Lift(lift) => self.answer_lift(lift, deadline, answer),
        }
    }

    /// Drops questions whose asker stopped waiting, and ends the showing one when it can't be answered any more; then
    /// the next shows.
    pub(super) fn settle(&mut self) {
        let replay = &self.replay;
        let ended = self.questions.settle(|dialog| replay.has_dialog(dialog));
        self.after_ended(ended);
    }

    /// A question ended unanswered (its kind told its asker): its dialog closes in every client, and the next shows.
    pub(super) fn after_ended(&mut self, ended: Option<Ended>) {
        if let Some(Ended { dialog, kind, why }) = ended {
            let key = lock(&self.shared).key;
            match why {
                Unanswered::RunEnded => crate::log!("session {key}: a {kind} question ended with the run"),
                Unanswered::TimedOut => {
                    crate::log!("session {key}: a {kind} question timed out");
                    self.replay.answer_dialog(&dialog);
                }
                Unanswered::AskerLeft => {
                    crate::log!("session {key}: a {kind} question was withdrawn");
                    self.replay.answer_dialog(&dialog);
                }
            }
        }
        self.ask_next();
        self.sync_shared();
        self.publish_view_state();
    }

    /// A worker operation's question: answered "for this session" at once when the user allowed the operation earlier
    /// in this session; otherwise asked in its turn, with a dialog every client shows.
    pub(super) fn worker_question(&mut self, asked: crate::agent::workers::Asked) {
        if asked.operation().is_some_and(|op| self.workers_allowed.contains(&op)) {
            asked.approve_for_session();
            return;
        }
        self.enqueue(Question::Worker(asked));
    }

    /// A client's answer to a worker question: answered, or shown again.
    pub(super) fn answer_worker_question(
        &mut self,
        asked: crate::agent::workers::Asked,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::workers::Answered;
        match asked.answer(answer) {
            Answered::AskAgain(asked) => self.show(Question::Worker(asked), deadline),
            Answered::Done { for_session } => {
                if let Some(op) = for_session {
                    self.workers_allowed.insert(op);
                }
            }
        }
    }
}
