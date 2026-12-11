//! The session task's traffic with pi: writing commands, reading its lines, announcing how it started, and routing its
//! responses to whoever asked.

use super::*;

/// The status key the pi package's status extension publishes its provider's rate limits under.
const LIMITS_STATUS: &str = "status:limits";

impl SessionTask {
    /// Writes a command to pi. A `prompt` waits until pi answered the one before it ([`PromptQueue`]).
    pub(super) fn send_to_pi(&mut self, value: &Value) {
        let prompt_id = match (
            value.get("type").and_then(Value::as_str),
            value.get("id").and_then(Value::as_str),
        ) {
            (Some("prompt"), Some(id)) => Some(id.to_string()),
            (Some(_) | None, Some(_) | None) => None,
        };
        match prompt_id {
            Some(id) => {
                if let Some(prompt) = self.prompts.submit(id, value.clone()) {
                    self.write_to_pi(&prompt);
                }
            }
            None => self.write_to_pi(value),
        }
    }

    pub(super) fn write_to_pi(&mut self, value: &Value) {
        if let Some(tx) = &self.pi_tx {
            let _ = tx.send(value.to_string());
        }
    }

    /// fnox named another secret it couldn't read: the conversation's notice and the status entry show the list.
    pub(super) fn on_unresolved_secrets(&mut self) {
        let Some(status) = self.startup.fnox.as_ref().and_then(launch::fnox::StartupLog::status) else {
            return;
        };
        if let Some(notice) = self.startup.notice() {
            let changes = self.view.set_startup_notice(notice);
            self.broadcast(changes);
        }
        let record = json!({
            "type": "extension_ui_request",
            "id": STARTUP_UI_ID,
            "method": "setStatus",
            "statusKey": "piton-fnox",
            "statusText": status,
        });
        self.emit_record(record);
        // A warning read after pi's first record: tell the clients again, with the whole notice.
        if let Some(notify) = Some(&self.startup).filter(|s| s.announced).and_then(startup_notify) {
            for tx in self.clients.values() {
                let _ = tx.send(Frame::Record(notify.clone()));
            }
        }
    }

    /// pi is up, so fnox has printed its startup warnings: show the startup notice and tell the attached clients once.
    pub(super) fn announce_startup(&mut self) {
        if self.startup.announced {
            return;
        }
        self.startup.announced = true;
        if !self.startup.warnings.is_empty()
            && let Some(notice) = self.startup.notice()
        {
            let changes = self.view.set_startup_notice(notice);
            self.broadcast(changes);
        }
        if let Some(notify) = startup_notify(&self.startup) {
            for tx in self.clients.values() {
                let _ = tx.send(Frame::Record(notify.clone()));
            }
        }
    }

    /// A record the daemon makes in pi's format: tracked for replay like pi's own, and sent to attached clients.
    pub(super) fn emit_record(&mut self, record: Value) {
        let Value::Object(map) = record else { return };
        let kind = map.get("type").and_then(Value::as_str).unwrap_or_default().to_string();
        let line: Arc<str> = Value::Object(map.clone()).to_string().into();
        self.replay.track(&kind, &map, &line);
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(line.clone()));
        }
    }

    pub(super) fn on_pi_line(&mut self, line: String) {
        self.announce_startup();
        let Ok(Value::Object(record)) = serde_json::from_str::<Value>(&line) else {
            return;
        };
        let kind = record
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if kind == "response" || kind == "bash_execution_update" {
            self.route_response(kind == "response", record);
            return;
        }
        if kind == "queue_update" {
            // pi's queue holds only what the queue extension handed it at a boundary, for a moment: the queue clients see
            // is the daemon's (`handover.rs`).
            return;
        }
        let line: Arc<str> = line.into();
        for ended in self.calls.track(&kind, &record) {
            if let Some(network) = &mut self.network {
                network.forget(&ended);
            }
        }
        self.track(&kind, &record, &line);
        for tx in self.clients.values() {
            let _ = tx.send(Frame::Record(line.clone()));
        }
        let queued = self.view.queue_mut().messages().len();
        let doing = self.view.run_activity();
        let changes = self.view.apply(&kind, &record);
        self.broadcast(changes);
        if self.view.run_activity() != doing {
            // What the run is doing changed (thinking, writing, a tool): the state says it.
            self.publish_view_state();
        }
        if self.view.queue_mut().messages().len() != queued {
            // pi delivered a hand-off.
            self.queue_changed();
        }
        if kind == "message_end" {
            // A message joined the conversation: its time is the session's last activity.
            self.report_identity();
        }
        if kind == "extension_ui_request"
            && record.get("method").and_then(Value::as_str) == Some("setStatus")
            && record.get("statusKey").and_then(Value::as_str) == Some(LIMITS_STATUS)
            && let Some(report) = record
                .get("statusText")
                .and_then(Value::as_str)
                .and_then(crate::session::limits::Report::parse)
        {
            // The key first: the hook takes the daemon's locks, which mustn't wait while this session's is held.
            let key = lock(&self.shared).key;
            (self.hooks.limits)(key, report);
        }
        match kind.as_str() {
            // The name changed: the title follows, and a kept session saves it. The thinking level is the state's too.
            "session_info_changed" | "thinking_level_changed" => self.publish_view_state(),
            _ => {}
        }
        if kind == "compaction_end" && record.get("result").is_some() {
            // The conversation was rewritten: rebuild the view from entries.
            self.internal(Internal::Entries);
        }
        // A question whose dialog left with the run, or a dialog of pi's that closed, frees the slot.
        self.settle();
    }

    /// pi's temporary state now, as records for the view's rebuild: the in-progress message and running tools.
    pub(super) fn live_records(&self) -> Vec<Map<String, Value>> {
        self.replay
            .live_lines()
            .into_iter()
            .filter_map(|l| match serde_json::from_str::<Value>(&l) {
                Ok(Value::Object(map)) => Some(map),
                Ok(_) | Err(_) => None,
            })
            .collect()
    }

    pub(super) fn route_response(&mut self, is_response: bool, mut record: Map<String, Value>) {
        let Some(id) = record.get("id").and_then(Value::as_str).map(str::to_string) else {
            return;
        };
        if is_response && let Some(next) = self.prompts.answered(&id) {
            self.write_to_pi(&next);
        }
        let pending = if is_response { self.pending.remove(&id) } else { None };
        let route = match pending {
            Some(p) => Some(p),
            // `bash_execution_update` repeats the command id while the command is still pending.
            None if !is_response => self.pending.get(&id).and_then(|p| match p {
                Pending::Client { client, outstanding } => Some(Pending::Client {
                    client: *client,
                    outstanding: outstanding.clone(),
                }),
                Pending::Internal(command) => Some(Pending::Internal(command.clone())),
                // Native clients don't send `bash`; nothing streams to a view reply.
                Pending::View { .. } | Pending::Send { .. } => None,
            }),
            None => None,
        };
        match route {
            Some(Pending::Client { client, outstanding }) => {
                if is_response {
                    self.after_response(&outstanding.command, &record);
                }
                match outstanding.original_id {
                    Some(original) => record.insert("id".into(), original),
                    None => record.remove("id"),
                };
                if let Some(tx) = self.clients.get(&client) {
                    let _ = tx.send(Frame::Record(Value::Object(record).to_string().into()));
                }
            }
            Some(Pending::Internal(command)) if is_response => self.after_response(command.kind(), &record),
            Some(Pending::View { command, reply }) if is_response => {
                self.after_response(&command, &record);
                let result = match command.as_str() {
                    // The list as the apps take it, with the session's current model and level as its default.
                    "get_available_models" => view_result(&record).map(|data| self.view.model_list(&data)),
                    // Its reply carries the whole model; the view state says what changed.
                    "set_model" | "set_thinking_level" => view_result(&record).map(|_| json!({})),
                    _ => view_result(&record),
                };
                let _ = reply.send(result);
            }
            Some(Pending::Send { command, message }) if is_response => {
                self.after_response(&command, &record);
                self.answer_sent(&message, view_result(&record));
            }
            Some(Pending::Internal(_) | Pending::View { .. } | Pending::Send { .. }) | None => {}
        }
    }

    /// Keeps the session's id and file current after commands that change the conversation.
    pub(super) fn after_response(&mut self, command: &str, record: &Map<String, Value>) {
        let success = record.get("success").and_then(Value::as_bool).unwrap_or(false);
        if !success {
            if command == "get_entries" {
                let key = lock(&self.shared).key;
                crate::log!("session {key}: get_entries failed; the view keeps its previous items");
                let changes = self.view.cancel_reset();
                self.broadcast(changes);
                // Watchers that waited for the rebuild get the view as it is, instead of waiting forever.
                self.send_waiting_snapshots();
            }
            return;
        }
        match command {
            "get_session_stats" => {
                if let Some(data) = record.get("data") {
                    self.on_session_stats(data);
                }
            }
            "get_state" => {
                if let Some(Value::Object(data)) = record.get("data") {
                    let mut shared = lock(&self.shared);
                    shared.id = data.get("sessionId").and_then(Value::as_str).map(str::to_string);
                    shared.file = data.get("sessionFile").and_then(Value::as_str).map(str::to_string);
                    drop(shared);
                    let provider = self.view.provider().map(str::to_string);
                    self.view.on_state_data(data);
                    // The model's provider decides which account's limits the Limits widget shows.
                    if self.view.provider() != provider.as_deref() && !self.watchers.is_empty() {
                        self.want_context();
                    }
                }
                self.publish_view_state();
            }
            "get_entries" => {
                if let Some(Value::Object(data)) = record.get("data") {
                    let live = self.live_records();
                    let reset = self.view.finish_reset(data, &live);
                    self.broadcast(vec![reset]);
                    self.publish_view_state();
                }
            }
            "switch_session" | "new_session" | "fork" | "clone" => {
                // The conversation changed: forget the old one's temporary state, ask for the new identity, and
                // rebuild the view.
                self.replay.forget_conversation();
                self.view.forget_conversation();
                self.internal(Internal::State);
                self.internal(Internal::Entries);
                // Another conversation: its window use and the context's facts are read again.
                self.context_moved();
            }
            // pi emits no event for its own name change, or a model change, over RPC: read it back. (A thinking change
            // emits `thinking_level_changed`, but a model change clamps the level without one.)
            "set_session_name" | "set_model" | "set_thinking_level" => self.internal(Internal::State),
            _ => {}
        }
    }
}
