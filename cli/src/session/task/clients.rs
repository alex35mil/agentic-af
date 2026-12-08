//! Clients of the session task: attached and watching clients, the view's snapshots and changes, native clients'
//! commands and messages, and notices shown to every client.

use super::*;

impl SessionTask {
    pub(super) fn watch(
        &mut self,
        watcher: ClientId,
        tx: WatchTx,
        from: WatchFrom,
        device: crate::config::Device,
        name: Option<String>,
    ) {
        let limit = match from {
            WatchFrom::Snapshot { limit } | WatchFrom::Resume { limit, .. } => limit,
        };
        let awaiting_snapshot = if self.view.reset_pending() {
            // The list is being rebuilt: neither a catch-up nor a snapshot of it would last. The snapshot comes after.
            crate::log!(
                "session {}: watcher {watcher} waits for the view rebuild to finish",
                lock(&self.shared).key
            );
            true
        } else {
            let line = match from {
                WatchFrom::Resume { view, seq, .. } => match self.view.catch_up(view, seq) {
                    CatchUp::Items(line) => line,
                    CatchUp::Snapshot(reason) => {
                        crate::log!(
                            "session {}: watcher {watcher} gets a snapshot: {reason}",
                            lock(&self.shared).key
                        );
                        self.view.snapshot(limit).to_string().into()
                    }
                },
                WatchFrom::Snapshot { .. } => self.view.snapshot(limit).to_string().into(),
            };
            let _ = tx.send(line);
            false
        };
        self.watchers.insert(
            watcher,
            Watcher {
                tx,
                device,
                name,
                limit,
                awaiting_snapshot,
            },
        );
        self.sync_shared();
        self.watched(watcher);
    }

    pub(super) fn send_waiting_snapshots(&mut self) {
        let context = self.context_line();
        for w in self.watchers.values_mut().filter(|w| w.awaiting_snapshot) {
            let _ = w.tx.send(self.view.snapshot(w.limit).to_string().into());
            // Its context after its snapshot: none was sent while it waited.
            let _ = w.tx.send(context.clone());
            w.awaiting_snapshot = false;
        }
    }

    /// Sends committed view changes to every watcher that has its snapshot.
    pub(super) fn broadcast(&mut self, changes: Vec<Change>) {
        for change in changes {
            let committed = self.view.commit(change);
            for w in self.watchers.values() {
                if !w.awaiting_snapshot {
                    let _ = w.tx.send(committed.line.clone());
                }
            }
            if committed.reset {
                // After a reset every watcher needs a new snapshot.
                for w in self.watchers.values_mut() {
                    let _ = w.tx.send(self.view.snapshot(w.limit).to_string().into());
                    w.awaiting_snapshot = false;
                }
            }
        }
    }

    pub(super) fn publish_view_state(&mut self) {
        // The block question goes to `view` clients typed; its `rpc` rendering is for `piton attach` only.
        let block = self.questions.showing_block();
        let rpc_only = block.map(|(_, dialog)| dialog);
        let dialogs: Vec<Value> = self
            .replay
            .pending_dialogs()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .filter(|d| d.get("id").and_then(Value::as_str) != rpc_only || rpc_only.is_none())
            .map(super::super::file_review::with_review)
            .collect();
        let questions: Vec<Value> = block.iter().map(|(q, _)| q.question.view()).collect();
        let input = {
            let shared = lock(&self.shared);
            StateInput {
                status: shared.status,
                working: self.replay.working(),
                workspace: shared.workspace.clone(),
                mode: shared.mode,
                session_id: shared.id.clone(),
                session_file: shared.file.clone(),
                dialogs,
                questions,
            }
        };
        if let Some(change) = self.view.publish_state(input) {
            lock(&self.shared).title = self.view.title();
            // The id, file, or title may have changed.
            let _ = self.hooks.list_changed.send(());
            self.broadcast(vec![change]);
        }
        self.report_identity();
    }

    /// A native client's command: steering commands make it the writer, like pi RPC from an rpc client.
    pub(super) fn view_command(&mut self, watcher: ClientId, command: ViewCommand, reply: ViewReply) {
        let (rpc, pending) = match command {
            ViewCommand::Send {
                message,
                text,
                images,
                mode,
            } => {
                if self.restarting() {
                    let _ = reply.send(Err(RESTARTING.into()));
                    return;
                }
                match self.sent.get_mut(&message) {
                    Some(Sent::Waiting(replies)) => {
                        replies.push(reply);
                        return;
                    }
                    Some(Sent::Accepted(data)) => {
                        let _ = reply.send(Ok(data.clone()));
                        return;
                    }
                    None => {}
                }
                // The box held a queued message: it's saved as edited, in its place and lane, whichever key sent it.
                if let Some(data) = self.send_edited(&text, &images) {
                    self.remember_sent(message, Sent::Accepted(data.clone()));
                    let _ = reply.send(Ok(data));
                    return;
                }
                // pi decides whether a run is active: it starts a run when idle and applies `streamingBehavior` only
                // during one. The session's status can't decide it: it follows pi's events, which lag behind (a
                // message sent right after another would find the session still idle, and pi would refuse it).
                let behavior = match mode {
                    SendMode::Prompt | SendMode::FollowUp => "followUp",
                    SendMode::Steer => "steer",
                };
                let mut rpc = json!({"type": "prompt", "message": text, "streamingBehavior": behavior});
                if !images.is_empty() {
                    rpc["images"] = Value::Array(images);
                }
                self.remember_sent(message.clone(), Sent::Waiting(vec![reply]));
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::Send { command, message })
            }
            ViewCommand::Abort => {
                let rpc = json!({"type": "abort"});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::Rename { name } => {
                let rpc = json!({"type": "set_session_name", "name": name});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::Models => {
                let rpc = json!({"type": "get_available_models"});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::SetModel(model) => {
                let rpc = json!({"type": "set_model", "provider": model.provider, "modelId": model.id});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::SetThinking(level) => {
                let rpc = json!({"type": "set_thinking_level", "level": level.as_str()});
                let command = command_type(rpc.as_object().expect("an object"));
                (rpc, Pending::View { command, reply })
            }
            ViewCommand::Decide { question, answer } => {
                let result = self.decide(&question, &answer);
                let _ = reply.send(result.map(|()| json!({})));
                self.sync_shared();
                self.publish_view_state();
                return;
            }
            ViewCommand::Answer { request_id, answer } => {
                let mut response = match answer {
                    Value::Object(map) => map,
                    Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_) => {
                        let _ = reply.send(Err("answer must be an object".into()));
                        return;
                    }
                };
                response.insert("type".into(), json!("extension_ui_response"));
                response.insert("id".into(), json!(request_id));
                let answered = self.replay.has_dialog(&request_id);
                self.handle_client_command(watcher, response);
                let _ = reply.send(match answered {
                    true => Ok(json!({})),
                    false => Err("that question was already answered or expired".into()),
                });
                self.publish_view_state();
                return;
            }
        };
        let Value::Object(mut command) = rpc else { return };
        self.next_internal += 1;
        let id = format!("piton:v{watcher}:{}", self.next_internal);
        self.writer = Some(watcher);
        command.insert("id".into(), Value::String(id.clone()));
        self.pending.insert(id, pending);
        self.send_to_pi(&Value::Object(command));
    }

    pub(super) fn remember_sent(&mut self, message: String, sent: Sent) {
        if self.sent.insert(message.clone(), sent).is_none() {
            self.sent_order.push_back(message);
        }
        while self.sent_order.len() > SENT_KEPT {
            if let Some(oldest) = self.sent_order.pop_front() {
                self.sent.remove(&oldest);
            }
        }
    }

    /// pi answered a native client's message: reply to every send of it, and remember an accepted one for repeats.
    pub(super) fn answer_sent(&mut self, message: &str, result: Result<Value, String>) {
        let waiting = match self.sent.remove(message) {
            Some(Sent::Waiting(replies)) => replies,
            Some(Sent::Accepted(_)) | None => Vec::new(),
        };
        for reply in waiting {
            let _ = reply.send(result.clone());
        }
        match result {
            Ok(data) => {
                self.sent.insert(message.to_string(), Sent::Accepted(data));
            }
            Err(_) => self.sent_order.retain(|m| m != message),
        }
    }

    pub(super) fn handle_client_command(&mut self, client: ClientId, mut command: Map<String, Value>) {
        let kind = command_type(&command);
        match kind.as_str() {
            "extension_ui_response" => {
                let id = command.get("id").and_then(Value::as_str).map(str::to_string);
                let Some(id) = id else { return };
                if !self.replay.answer_dialog(&id) {
                    // Already answered by another client, expired, or unknown: pi would ignore it.
                    return;
                }
                // The session's own questions: answered here, never sent to pi (which didn't ask).
                if let Some(showing) = self.questions.take_answered(&id) {
                    self.answer(showing, &command);
                    self.ask_next();
                    // The status first, then the state with it: the dialog closes in every client.
                    self.sync_shared();
                    self.publish_view_state();
                    return;
                }
                self.writer = Some(client);
                self.send_to_pi(&Value::Object(command));
                // pi's dialog closed: a question waiting for it may show now.
                self.ask_next();
                self.sync_shared();
                self.publish_view_state();
                return;
            }
            "prompt" | "steer" | "follow_up" | "bash" if self.restarting() => {
                // pi.nvim shows the error response; the prompt never reaches a pi that's stopping.
                if let Some(tx) = self.clients.get(&client) {
                    let mut response = json!({
                        "type": "response",
                        "command": kind,
                        "success": false,
                        "error": RESTARTING,
                    });
                    if let Some(id) = command.get("id") {
                        response["id"] = id.clone();
                    }
                    let _ = tx.send(Frame::Record(response.to_string().into()));
                }
                return;
            }
            // The daemon holds the queue: it answers, and pi's (empty but for a hand-off) stays.
            "clear_queue" => {
                self.clear_queue(client, &command);
                return;
            }
            "prompt" | "steer" | "follow_up" => {
                self.writer = Some(client);
                // A send resumes what an abort kept.
                self.view.queue_mut().resume();
                self.queue_changed();
            }
            "abort" | "bash" => self.writer = Some(client),
            _ => {}
        }
        self.next_internal += 1;
        let id = format!("piton:c{client}:{}", self.next_internal);
        let original_id = command.insert("id".into(), Value::String(id.clone()));
        self.pending.insert(
            id,
            Pending::Client {
                client,
                outstanding: Outstanding {
                    original_id,
                    command: kind,
                },
            },
        );
        self.send_to_pi(&Value::Object(command));
    }

    /// A warning in the session view (the apps) and as a notification to attached clients (pi.nvim).
    pub(super) fn show_notice(&mut self, text: String) {
        let changes = self.view.add_notice(text.clone());
        self.broadcast(changes);
        self.next_internal += 1;
        let record: Arc<str> = json!({
            "type": "extension_ui_request",
            "id": format!("piton:notice:{}", self.next_internal),
            "method": "notify",
            "notifyType": "warning",
            "message": text,
        })
        .to_string()
        .into();
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(record.clone()));
        }
    }
}
