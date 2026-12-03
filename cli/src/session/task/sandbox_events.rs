//! The session task's sandbox events: the filtered network's questions (`network.rs`), the kernel's refusals, the
//! questions about blocked processes, and pi's live lifts (`lifts.rs`).

use super::*;

impl SessionTask {
    /// A connection the gate holds: allowed or refused at once when the sandbox's entries, pi's hosts, or the session's
    /// answers decide it; otherwise it waits for the user, joining the question about the same destination when one is
    /// showing or waiting.
    pub(super) fn network_ask(
        &mut self,
        user: crate::launch::sandbox::network::User,
        to: crate::launch::sandbox::Destination,
        reply: oneshot::Sender<crate::launch::sandbox::network::Verdict>,
    ) {
        let Some(network) = &mut self.network else {
            let _ = reply.send(network::refused(&to, "this session has no gate"));
            return;
        };
        let Some(waiting) = network.decide(user, to, reply) else {
            return;
        };
        self.enqueue(Question::Network(network::NetworkQuestion::new(waiting)));
    }

    /// Who a proxy user is, as the network question names it: pi, or the call's command.
    pub(super) fn who(&self, user: &crate::launch::sandbox::network::User) -> String {
        match self.calls.owner(&user.0) {
            commands::TagOwner::Call(id) => self
                .calls
                .command_of(&id)
                .map_or_else(|| "A command".to_string(), |c| format!("`{c}`")),
            commands::TagOwner::PiRun => "A run from pi's process (an extension or a workflow tool)".to_string(),
            commands::TagOwner::Session
            | commands::TagOwner::GoneCall
            | commands::TagOwner::Typed
            | commands::TagOwner::Other => "pi (an MCP server, an extension, or pi itself)".to_string(),
        }
    }

    /// The user's answer to a network question.
    pub(super) fn answer_network(
        &mut self,
        question: network::NetworkQuestion,
        deadline: Option<Instant>,
        answer: &Map<String, Value>,
    ) {
        use crate::agent::block::NetworkAnswer;
        let key = lock(&self.shared).key;
        let to = question.to.clone();
        let Some(network) = &mut self.network else {
            question.settle(&network::refused(&to, "this session has no gate"));
            return;
        };
        let verdict = match crate::agent::block::read_network_answer(answer) {
            NetworkAnswer::AskAgain => {
                // Shown again: the connections keep waiting under a new dialog.
                self.show(Question::Network(question), deadline);
                return;
            }
            NetworkAnswer::Session => {
                crate::log!("session {key}: the user allowed {to} for this session");
                network.allow_for_session(to.clone());
                crate::launch::sandbox::network::Verdict::Allow { literal: false }
            }
            NetworkAnswer::Persist(scope) => {
                let entry = crate::config::NetworkTarget::Host {
                    host: to.host.clone(),
                    port: Some(to.port),
                };
                let saved = self
                    .commands
                    .as_ref()
                    .map(|c| c.persist_lift(scope, &crate::launch::sandbox::grant::Lift::Network(entry.clone())));
                match saved {
                    Some(Ok(file)) => {
                        crate::log!(
                            "session {key}: saved `{}` in {}",
                            crate::launch::sandbox::grant::Lift::Network(entry.clone()).entry(),
                            file.display()
                        );
                        // Every live session that reads this file takes it (this one included), and new calls inherit it.
                        (self.hooks.network_entry_saved)(entry, file);
                        crate::launch::sandbox::network::Verdict::Allow { literal: false }
                    }
                    Some(Err(e)) => {
                        crate::log!("session {key}: couldn't save the entry: {e}");
                        self.show_notice(format!(
                            "Couldn't save the sandbox entry: {e}; allowed for this session"
                        ));
                        if let Some(network) = &mut self.network {
                            network.allow_for_session(to.clone());
                        }
                        crate::launch::sandbox::network::Verdict::Allow { literal: false }
                    }
                    None => network::refused(&to, "no configuration to save to"),
                }
            }
            NetworkAnswer::NotNow => network::refused(&to, "the user didn't allow it"),
        };
        question.settle(&verdict);
    }

    /// A connection the gate refused: recorded for the call that made it (its block list shows it), else logged.
    pub(super) fn gate_refused(&mut self, refused: crate::launch::sandbox::network::Refused) {
        let key = lock(&self.shared).key;
        crate::log!("session {key}: the gate refused {} ({})", refused.to, refused.user.0);
        if let commands::TagOwner::Call(id) = self.calls.owner(&refused.user.0) {
            self.calls.note(
                &id,
                commands::CallRefusal {
                    process: commands::GATE_PROCESS.into(),
                    operation: "network-outbound".into(),
                    target: refused.to.to_string(),
                },
            );
        }
    }

    /// A connection entry saved from a network question: when this session's configuration reads `file`, every sandbox
    /// it has and every call it starts from now on reaches the destination, as after a restart.
    pub(super) fn network_entry_saved(&mut self, target: crate::config::NetworkTarget, file: PathBuf) {
        let Some(network) = &mut self.network else { return };
        let Some(commands) = &mut self.commands else { return };
        if !commands.reads(&file) {
            return;
        }
        let source = crate::launch::sandbox::Source::Config {
            key: format!("sandbox.network.connections.\"{target}\""),
            from: crate::launch::sandbox::Provenance::File { path: file },
        };
        network.add_entry(target.clone(), source.clone());
        commands.add_network_entry(target, source);
        crate::log!("session {}: took a saved connection entry", lock(&self.shared).key);
    }

    /// fnox's proxy URL: the gate forwards every allowed connection through it from now on.
    pub(super) fn gate_upstream(&mut self, url: &str) {
        let key = lock(&self.shared).key;
        match (&self.network, crate::launch::sandbox::network::parse_upstream(url)) {
            (Some(network), Some(route)) => {
                network.gate.set_route(route);
                crate::log!("session {key}: the gate forwards through fnox's proxy");
            }
            (Some(_), None) => crate::log!("session {key}: fnox's proxy URL isn't one the gate can use"),
            (None, _) => {}
        }
    }

    /// A refusal the kernel recorded for this session: kept for the bash call it belongs to, or, for a process that
    /// isn't one, asked about: lifted in pi's running sandbox, or saved as the entry that lifts it, or reported when
    /// neither can.
    pub(super) fn on_refusal(&mut self, refusal: crate::daemon::Refusal) {
        use crate::{
            agent::block::{Live, NoLive},
            launch::sandbox::grant::{self, Refused, Scope},
        };
        let summary = refusal.summary();
        // A call's sandbox: kept for that call, shown when it's asked to run again. A typed command: the user saw it fail
        // and it's never rerun. A run from pi's process: its caller reads the exit and output. pi's own sandbox: lifted
        // live. A call's background job outliving it: it can't take pi's token, so only an entry.
        let blocked = match self.calls.owner(&refusal.tag) {
            commands::TagOwner::Call(id) => {
                self.calls.note(&id, commands::CallRefusal::from(&refusal));
                return;
            }
            commands::TagOwner::Typed | commands::TagOwner::PiRun | commands::TagOwner::Other => return,
            commands::TagOwner::Session => BlockedSandbox::Pi,
            commands::TagOwner::GoneCall => BlockedSandbox::Command,
        };
        let Some(commands) = &self.commands else { return };
        let key = lock(&self.shared).key;
        if !self
            .process
            .first(&refusal.process, &refusal.operation, &refusal.target)
        {
            return;
        }
        // A refusal programs hit and recover from: logged, never a notice or a question.
        if grant::incidental(&refusal.operation, &refusal.target) {
            crate::log!("session {key}: {} was blocked: {summary} (incidental)", refusal.process);
            return;
        }
        if let Some(silenced) = crate::launch::sandbox::silenced(
            &commands.policies.silence,
            &refusal.process,
            &refusal.operation,
            &refusal.target,
        ) {
            crate::log!(
                "session {key}: {} was blocked: {summary} (silenced by {}, {})",
                refusal.process,
                silenced.describe(),
                silenced.source
            );
            return;
        }
        let projects = [commands.source.as_path(), commands.checkout.as_path()];
        let shared = shared_folders(&commands.env);
        // pi's sandbox is judged by pi's policy; a command's (a call's background job) by the command policy, which keeps
        // pi's credentials closed whatever an entry opens.
        let judged = match blocked {
            BlockedSandbox::Pi => &commands.policies.launch,
            BlockedSandbox::Command => &commands.policies.session,
        };
        let widened = |lift: &grant::Lift, scope: Scope| {
            let file = commands
                .scope_file(match scope {
                    Scope::Project => crate::agent::block::PersistScope::Project,
                    Scope::Everywhere => crate::agent::block::PersistScope::Global,
                })
                .ok_or_else(|| "no file for that scope".to_string())?;
            match blocked {
                BlockedSandbox::Pi => commands.policies.resolver.with(&lift.entries(), &file),
                BlockedSandbox::Command => commands.policies.widened_command(&lift.entries(), &file),
            }
        };
        let refused = Refused {
            operation: &refusal.operation,
            target: &refusal.target,
            pid: refusal.pid,
        };
        let bounds = grant::Bounds {
            projects: &projects,
            home: &commands.paths.home,
            shared: &shared,
            credentials: commands.policies.credentials,
        };
        let decided = grant::lift_for(judged, refused, &bounds, widened);
        // What a token opens in pi's own sandbox, checked against every covering deny.
        let live = match (blocked, self.lifts.stream()) {
            (BlockedSandbox::Command, _) => Live::No(NoLive::OtherProcess),
            (BlockedSandbox::Pi, lifts::Stream::Closed) => Live::No(NoLive::NoStream),
            (BlockedSandbox::Pi, lifts::Stream::Open) => {
                match grant::live_lift(&commands.policies.launch, refused, &bounds) {
                    Ok(lift) => Live::Lift(lift),
                    Err(why) => Live::No(NoLive::Refused(why.to_string())),
                }
            }
        };
        let process = &refusal.process;
        let question = |offer: Option<grant::Offer>, live: Live| commands::ProcessQuestion {
            process: process.clone(),
            operation: refusal.operation.clone(),
            target: refusal.target.clone(),
            pid: refusal.pid,
            refusal: summary.clone(),
            live,
            offer,
        };
        let notice = match (decided, live) {
            // An entry the user wrote decides it: only logged.
            (Err(grant::NoLift::Decided(grant::DeniedBy::UserDeny)), _) => {
                crate::log!("session {key}: {process} was blocked: {summary} (your own [sandbox] entry)");
                return;
            }
            // A credential read is a probe programs recover from: a notice, as for bash calls, never a question.
            (
                Err(why @ grant::NoLift::Decided(grant::DeniedBy::Credential(crate::launch::sandbox::Access::Read))),
                _,
            ) => notice::notice(
                &notice::Blocked {
                    process,
                    operation: &refusal.operation,
                    target: &refusal.target,
                    summary: &summary,
                },
                &why,
                &notice::Context {
                    home: &commands.paths.home,
                    claude: notice::ClaudeSignIn::of(commands.policies.claude_login),
                },
            ),
            (Ok(offer), live) => {
                crate::log!("session {key}: {process} was blocked: {summary}");
                let question = question(Some(offer), live);
                self.enqueue(Question::Process(question));
                return;
            }
            // No saved form (Git's control files, the keychain with fnox off), but pi's sandbox can be widened now.
            (Err(_), live @ Live::Lift(_)) => {
                crate::log!("session {key}: {process} was blocked: {summary} (liftable while it runs)");
                let question = question(None, live);
                self.enqueue(Question::Process(question));
                return;
            }
            (Err(why), Live::No(_)) => notice::notice(
                &notice::Blocked {
                    process,
                    operation: &refusal.operation,
                    target: &refusal.target,
                    summary: &summary,
                },
                &why,
                &notice::Context {
                    home: &commands.paths.home,
                    claude: notice::ClaudeSignIn::of(commands.policies.claude_login),
                },
            ),
        };
        crate::log!("session {key}: {notice}");
        self.show_notice(notice);
    }

    /// A queued question's live answer, as of now: a question queued without a stream gets one once pi's opened, and
    /// loses it when it closed.
    pub(super) fn refresh_live(&self, mut question: commands::ProcessQuestion) -> commands::ProcessQuestion {
        use crate::agent::block::{Live, NoLive};
        question.live = match (&question.live, self.lifts.stream()) {
            (Live::No(NoLive::OtherProcess | NoLive::Refused(_)), _) => question.live,
            (Live::Lift(_), lifts::Stream::Closed) => Live::No(NoLive::NoStream),
            (Live::Lift(_), lifts::Stream::Open) | (Live::No(NoLive::NoStream), lifts::Stream::Closed) => question.live,
            (Live::No(NoLive::NoStream), lifts::Stream::Open) => {
                let Some(commands) = &self.commands else {
                    return question;
                };
                let projects = [commands.source.as_path(), commands.checkout.as_path()];
                let shared = shared_folders(&commands.env);
                let bounds = crate::launch::sandbox::grant::Bounds {
                    projects: &projects,
                    home: &commands.paths.home,
                    shared: &shared,
                    credentials: commands.policies.credentials,
                };
                let refused = crate::launch::sandbox::grant::Refused {
                    operation: &question.operation,
                    target: &question.target,
                    pid: question.pid,
                };
                match crate::launch::sandbox::grant::live_lift(&commands.policies.launch, refused, &bounds) {
                    Ok(lift) => Live::Lift(lift),
                    Err(why) => Live::No(NoLive::Refused(why.to_string())),
                }
            }
        };
        question
    }

    /// The user's answer to a process question: lift it in pi's running sandbox until the run settles or for the
    /// session, save the entry (and lift it now), or leave it.
    pub(super) fn answer_process(&mut self, question: commands::ProcessQuestion, answer: &Map<String, Value>) {
        use crate::agent::{
            answer::{Answer, UntilSettled},
            block::Live,
        };
        let key = lock(&self.shared).key;
        // pi's own process takes the grant at once; another (an MCP server pi started) once it's started again.
        let who = match self.pi_pid {
            Some(pi) if pi == question.pid => lifts::Who::Pi,
            Some(_) | None => lifts::Who::Child,
        };
        let block = || lifts::Block {
            process: question.process.clone(),
            operation: question.operation.clone(),
            target: question.target.clone(),
            who,
        };
        let answer = crate::agent::block::read_process_answer(answer, &question.live, question.offer.is_some());
        let live = match &question.live {
            Live::Lift(lift) => Some(lift.clone()),
            Live::No(_) => None,
        };
        match answer {
            // Shown again, under a new dialog.
            None => self.show(Question::Process(question), None),
            Some(Answer::Deny(())) => {
                crate::log!("session {key}: the user left {} blocked for now", question.process);
            }
            Some(Answer::Narrowest(UntilSettled(()))) => {
                if let Some(lift) = live {
                    crate::log!("session {key}: {} lifted until the run settles", lift.describe());
                    self.grant_live(lift, lifts::Scope::UntilSettled, Some(block()));
                }
            }
            Some(Answer::Session(())) => {
                if let Some(lift) = live {
                    crate::log!("session {key}: {} lifted for the session", lift.describe());
                    self.grant_live(lift, lifts::Scope::Session, Some(block()));
                }
            }
            Some(Answer::Always(scope)) => {
                let Some(offer) = &question.offer else { return };
                let Some(commands) = &mut self.commands else { return };
                let entry = offer.at(grant_scope(scope)).clone();
                match commands.persist_lift(scope, &entry) {
                    Ok(path) => {
                        crate::log!("session {key}: saved `{}` in {}", entry.entry(), path.display());
                        // Later bash calls get it now, as after a restart.
                        if let Err(e) = commands.add_saved_entry(&entry, &path) {
                            crate::log!("session {key}: the saved entry doesn't resolve for commands: {e}");
                        }
                        // pi's own sandbox gets it now, for the session; new sessions read the entry. The block isn't
                        // asked about again: the entry covers it from now on.
                        if let Some(lift) = live {
                            let effects = self.lifts.grant(lift, lifts::Scope::Session, Some(block()));
                            self.apply_lifts(effects);
                        }
                    }
                    Err(e) => {
                        crate::log!("session {key}: couldn't save the entry: {e}");
                        self.show_notice(format!("Couldn't save the sandbox entry: {e}"));
                    }
                }
            }
        }
    }

    /// Grants `lift` on pi's stream and applies what that did.
    pub(super) fn grant_live(
        &mut self,
        lift: crate::launch::sandbox::grant::LiveLift,
        scope: lifts::Scope,
        block: Option<lifts::Block>,
    ) {
        let effects = self.lifts.grant(lift, scope, block);
        self.apply_lifts(effects);
    }

    /// Sends what the lifts state machine decided, asks about ended grants' blocks again, and reports failures.
    pub(super) fn apply_lifts(&mut self, effects: lifts::Effects) {
        let lifts::Effects { send, forget, failed } = effects;
        if let Some((_, out)) = &self.lifts_out {
            for line in send {
                let _ = out.send(match line {
                    lifts::Out::Grant { id, lift, for_child } => LiftsOut::Grant { id, lift, for_child },
                    lifts::Out::Revoke { id } => LiftsOut::Revoke { id },
                });
            }
        }
        for block in forget {
            self.process.forget(&block.process, &block.operation, &block.target);
        }
        for (lift, why) in failed {
            let key = lock(&self.shared).key;
            crate::log!(
                "session {key}: couldn't widen pi's sandbox for {}: {why}",
                lift.describe()
            );
            self.show_notice(format!("Couldn't widen pi's sandbox for {}: {why}", lift.describe()));
        }
    }

    /// pi's `lifts` stream.
    pub(super) fn lifts_event(&mut self, event: LiftsEvent) {
        let key = lock(&self.shared).key;
        match event {
            LiftsEvent::Opened { out, id, pi } => {
                self.pi_pid = Some(pi);
                let stream = self.next_stream;
                self.next_stream += 1;
                let effects = self.lifts.opened();
                self.apply_lifts(effects);
                self.lifts_out = Some((stream, out));
                let _ = id.send(stream);
                crate::log!("session {key}: pi's sandbox can be widened while it runs");
            }
            LiftsEvent::Consumed { id } => {
                let effects = self.lifts.reply(id, lifts::Reply::Consumed);
                self.apply_lifts(effects);
            }
            LiftsEvent::Failed { id, message } => {
                let effects = self.lifts.reply(id, lifts::Reply::Failed(message));
                self.apply_lifts(effects);
            }
            LiftsEvent::Closed { stream } => {
                // Only the open stream's closing ends the grants: a replaced one's already did.
                if self.lifts_out.as_ref().is_some_and(|(open, _)| *open == stream) {
                    self.lifts_out = None;
                    let effects = self.lifts.closed();
                    self.apply_lifts(effects);
                    crate::log!("session {key}: pi's lift stream closed");
                }
            }
        }
    }

    /// pi's run settled: every "until the run settles" grant ends.
    pub(super) fn lifts_settled(&mut self) {
        let effects = self.lifts.settled();
        self.apply_lifts(effects);
    }

    /// An explicit lift from code in pi's process: answered from a session approval when one covers every target,
    /// refused when a target is floor, otherwise asked in its turn.
    pub(super) fn lift(
        &mut self,
        request: crate::agent::lift::LiftRequest,
        reply: oneshot::Sender<crate::agent::lift::LiftDecision>,
    ) {
        use crate::agent::lift::LiftDecision;
        let key = lock(&self.shared).key;
        let Some(commands) = &self.commands else {
            let _ = reply.send(LiftDecision::Refused {
                reason: "only a sandboxed session has a sandbox to widen".into(),
            });
            return;
        };
        if request.targets.is_empty() {
            let _ = reply.send(LiftDecision::Refused {
                reason: "nothing to lift".into(),
            });
            return;
        }
        let mut targets = Vec::with_capacity(request.targets.len());
        for target in &request.targets {
            let resolved = resolve_live(target);
            if let Err(why) = crate::launch::sandbox::grant::check_live(
                &commands.policies.launch,
                &resolved,
                commands.policies.credentials,
            ) {
                crate::log!("session {key}: lift of {} refused: {why}", resolved.describe());
                let _ = reply.send(LiftDecision::Refused {
                    reason: format!("{}: {why}", resolved.describe()),
                });
                return;
            }
            targets.push(resolved);
        }
        if targets.iter().all(|t| self.lifts.covers(t)) {
            let _ = reply.send(LiftDecision::Granted(targets));
            return;
        }
        crate::log!("session {key}: asking about a lift: {}", request.reason);
        self.enqueue(Question::Lift(PendingLift {
            targets,
            reason: request.reason,
            reply,
        }));
    }

    /// The user's answer to an explicit lift.
    pub(super) fn answer_lift(&mut self, pending: PendingLift, deadline: Option<Instant>, answer: &Map<String, Value>) {
        use crate::agent::{
            answer::{Answer, Once},
            lift::LiftDecision,
        };
        let key = lock(&self.shared).key;
        match crate::agent::lift::read_answer(answer) {
            // Asks again, under a new dialog.
            None => self.show(Question::Lift(pending), deadline),
            Some(Answer::Narrowest(Once(()))) => {
                crate::log!("session {key}: lift approved once");
                let _ = pending.reply.send(LiftDecision::Granted(pending.targets));
            }
            Some(Answer::Session(())) => {
                crate::log!("session {key}: lift approved for the session");
                // Later requests and blocks for these are answered without asking; pi's sandbox is widened for them.
                for target in &pending.targets {
                    self.grant_live(target.clone(), lifts::Scope::Session, None);
                }
                let _ = pending.reply.send(LiftDecision::Granted(pending.targets));
            }
            Some(Answer::Always(never)) => match never {},
            Some(Answer::Deny(())) => {
                crate::log!("session {key}: lift denied");
                let _ = pending.reply.send(LiftDecision::Denied);
            }
        }
    }
}
