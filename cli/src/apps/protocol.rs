//! The native apps' `view` protocol: the requests a connection takes and the daemon-wide state it pushes. Carried over
//! the Unix socket (after a `view` hello) or the tailnet WebSocket.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

/// A request on a `view` connection. Replies echo `id`: `{"type":"reply","id":..,"ok":true,"data":..}` or
/// `{"type":"reply","id":..,"ok":false,"error":..}`. Pushed lines have no id: `sessions` (the session list, after
/// `sessions.subscribe` and on every change), `snapshot`, and `change` (see crate::session's view). A `conversation.history` page is a reply's `data`, not a pushed line.
#[derive(Debug, Deserialize)]
pub struct ViewEnvelope {
    pub id: serde_json::Value,
    #[serde(flatten)]
    pub request: ViewRequest,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type")]
pub enum ViewRequest {
    #[serde(rename = "sessions.list")]
    SessionsList,
    /// Daemon-wide state (keep-awake, settings). Also pushed as `daemon` lines after `sessions.subscribe`, on change.
    #[serde(rename = "daemon.state")]
    DaemonState,
    /// Change one setting: `key` (as written in its file) in the global file of `scope`. `value: null` returns it to
    /// the default. For `host` and `project`, `local` moves the key to the scope's `.local` file (`true`) or the shared
    /// one (`false`); omitted, it stays in the file that sets it. For `client`, `section` (required) is the device
    /// section to set or, with `null`, remove; setting one also removes the narrower sections that apply to this
    /// connection's device, so the chosen one is in effect there.
    #[serde(rename = "settings.set")]
    SettingsSet {
        scope: crate::config::Scope,
        key: String,
        value: serde_json::Value,
        #[serde(default)]
        local: Option<bool>,
        #[serde(default)]
        section: Option<crate::config::DeviceSection>,
    },
    /// Change bindings in the client file's block for `context` and `device` (the last with exactly those and no
    /// `override`, or a new one; with `new_block`, always a new one at the end): each change sets a sequence to an
    /// action, to `false`, or removes it (`null`). Replies with the new daemon state.
    #[serde(rename = "keyboard.edit")]
    KeyboardEdit {
        #[serde(default)]
        context: Vec<crate::config::ContextName>,
        #[serde(default)]
        device: Option<crate::config::BlockDevice>,
        #[serde(default)]
        new_block: bool,
        changes: Vec<KeyboardChangeWire>,
    },
    /// Switch host logging until the policy expires or the daemon restarts (`[debugging] log_level` in `config.host.toml`
    /// is the default).
    #[serde(rename = "daemon.logging")]
    DaemonLogging { policy: crate::logging::Policy },
    /// Push the session list now and whenever it changes.
    #[serde(rename = "sessions.subscribe")]
    SessionsSubscribe,
    /// Every project under the configured roots, in their folders (`workspaces::Tree`).
    #[serde(rename = "workspaces.tree")]
    WorkspacesTree,
    /// Favorites and recent projects, each with whether sessions can start there.
    #[serde(rename = "projects.list")]
    ProjectsList,
    /// Adds a project to the host file's favorites, or removes it.
    #[serde(rename = "project.favorite")]
    ProjectFavorite { project: PathBuf, favorite: bool },
    /// A project's workers, for the new-session sheet's checkout choice.
    #[serde(rename = "project.workers")]
    ProjectWorkers { project: PathBuf },
    /// A page of a project's stopped sessions, newest first: recorded ones, and pi's files no record has.
    #[serde(rename = "project.sessions")]
    ProjectSessions {
        project: PathBuf,
        /// Unix ms: only sessions older than this (the previous page's oldest `updated_at`).
        #[serde(default)]
        before: Option<u64>,
        #[serde(default)]
        limit: Option<usize>,
    },
    /// Opens a draft session in a project under the configured roots: replies with its list entry, or the
    /// repository's trust question first.
    #[serde(rename = "session.create")]
    SessionCreate(crate::daemon::SessionCreate),
    /// Saves a prompt box's text under the client's draft id: creates the draft, saves it, or (empty) deletes it. `at`
    /// is when the text was typed (Unix ms): an older save loses and the reply carries the kept draft.
    #[serde(rename = "draft.save")]
    DraftSave {
        draft: crate::session::DraftKey,
        target: crate::daemon::DraftTargetRequest,
        text: String,
        at: u64,
    },
    /// Adds an image to a draft (`data` base64) as `image`, the client's id for it, creating the draft for `target` when
    /// needed: replies with the draft. Sent again with the same id, it adds nothing.
    #[serde(rename = "draft.attach")]
    DraftAttach {
        draft: crate::session::DraftKey,
        image: crate::session::attachments::ImageId,
        target: crate::daemon::DraftTargetRequest,
        mime_type: String,
        data: String,
        at: u64,
    },
    /// Removes one image from a draft: replies `{draft?}`, absent when the draft is gone (no text, no images left). An
    /// image or draft already gone is done: the draft as kept, or none.
    #[serde(rename = "draft.detach")]
    DraftDetach {
        draft: crate::session::DraftKey,
        image: String,
    },
    /// One image of a draft: `{mime_type, data}` (base64).
    #[serde(rename = "draft.image")]
    DraftImage {
        draft: crate::session::DraftKey,
        image: String,
    },
    /// Changes what a new session's draft is for: where it runs, sandbox or host.
    #[serde(rename = "draft.retarget")]
    DraftRetarget {
        draft: crate::session::DraftKey,
        target: crate::daemon::DraftTargetRequest,
    },
    /// A project chosen for a new session: its trust question first, else what the new-session flow does next.
    #[serde(rename = "project.open")]
    ProjectOpen { project: PathBuf },
    /// Runs a failed session's steps again from the failed one, with the answers it needs.
    #[serde(rename = "session.retry")]
    SessionRetry {
        session: u64,
        #[serde(default, flatten)]
        answers: crate::daemon::RetryAnswers,
    },
    /// Resumes a stopped session by key, or a pi session file of a project that no record has.
    #[serde(rename = "session.resume")]
    SessionResume(ResumeTarget),
    /// Discards a draft or a failed first run; cancels a failed resume.
    #[serde(rename = "session.discard")]
    SessionDiscard { session: u64 },
    /// The models a session can use and what it starts with (`pi::models::ModelList`): a live session's from its pi,
    /// otherwise a new session's project (`target`, as a draft's) or a failed first run's (`session`), from pi's SDK
    /// where its sessions run.
    #[serde(rename = "models.list")]
    ModelsList(ModelsFor),
    /// A failed first run's model and thinking level: its retry launches with them.
    #[serde(rename = "session.choose")]
    SessionChoose {
        session: u64,
        #[serde(flatten)]
        choice: crate::pi::models::ModelChoice,
    },
    /// The model a live session's pi answers with from its next turn. pi records it in the session, never its settings.
    /// The model is its own object: its `id` would be the request's at the top level.
    #[serde(rename = "session.set_model")]
    SessionSetModel {
        session: u64,
        model: crate::pi::models::ModelRef,
    },
    /// The thinking level a live session's pi uses from its next turn, clamped to what the model supports.
    #[serde(rename = "session.set_thinking")]
    SessionSetThinking {
        session: u64,
        level: crate::pi::models::ThinkingLevel,
    },
    /// Renames a session in any state.
    #[serde(rename = "session.rename")]
    SessionRename { session: u64, title: String },
    /// Deletes a session for good (its record and pi's file), or a pi session file of a project that no record has.
    #[serde(rename = "session.delete")]
    SessionDelete(ResumeTarget),
    /// What deleting a worker would do: its sessions and the work it would lose, for the confirmation.
    #[serde(rename = "worker.delete_check")]
    WorkerDeleteCheck { path: PathBuf },
    /// Deletes a worker the user confirmed: `seen` is the check's, refused with `changed` when the worker differs.
    #[serde(rename = "worker.delete")]
    WorkerDelete {
        path: PathBuf,
        seen: crate::daemon::DeleteSeen,
        /// Delete the worker's sessions too, with their pi files; otherwise their conversations are archived.
        #[serde(default)]
        delete_sessions: bool,
        /// The user's answer to the source checkout's protected-files update, as for `piton worker rm`.
        #[serde(default)]
        update: crate::project::update::DeleteUpdate,
    },
    /// One list of the workspace's tracker's open items that no worker is for yet, for the creation route's tabs:
    /// `priority` or `recent`. Replies `workflows_off`, `no_tracker`, or `ready` with the items.
    #[serde(rename = "tracker.issues")]
    TrackerIssues {
        workspace: PathBuf,
        list: crate::tracker::List,
    },
    /// The open items of the workspace's tracker that `query` finds: the item a reference (`#12`, `ENG-12`) names, or
    /// a text search.
    #[serde(rename = "tracker.search")]
    TrackerSearch { workspace: PathBuf, query: String },
    /// The user's answer to a start refused with `trust_needed`: `trusted` or `declined`, for the grants they were shown
    /// (refused when the repository's grants changed since). Replies with the repository's trust state.
    #[serde(rename = "trust.decide")]
    TrustDecide {
        workspace: PathBuf,
        decision: TrustDecisionWire,
        grants: crate::config::Grants,
    },
    #[serde(rename = "session.stop")]
    SessionStop { session: u64 },
    /// Watch one session: a snapshot (or, with `from`, a catch-up from the client's copy), then every change. One watch
    /// per session per connection; watching again replaces it.
    #[serde(rename = "session.watch")]
    SessionWatch {
        session: u64,
        #[serde(default)]
        from: Option<ResumePoint>,
        #[serde(default)]
        limit: Option<usize>,
    },
    #[serde(rename = "session.unwatch")]
    SessionUnwatch { session: u64 },
    #[serde(rename = "conversation.history")]
    ConversationHistory {
        session: u64,
        before: u64,
        #[serde(default)]
        limit: Option<usize>,
    },
    #[serde(rename = "session.tool_output")]
    SessionToolOutput { session: u64, call_id: String },
    /// One image's data, by the id in its reference block (items and tool outputs never carry image data).
    #[serde(rename = "session.image")]
    SessionImage { session: u64, image: u64 },
    /// A pending file review's diff, highlighted (`session::file_change::FileDiff`), by the dialog's id.
    #[serde(rename = "session.file_review")]
    SessionFileReview { session: u64, dialog: String },
    /// An `edit` or `write` call's diff, highlighted (`session::file_change::FileDiff`), by its call id.
    #[serde(rename = "session.tool_diff")]
    SessionToolDiff { session: u64, call_id: String },
    /// `code` highlighted as `language` (a Markdown fence's name, say): `{language?, lines}`, plain when there is no
    /// language or no grammar for it. `language` in the reply is the one it resolved to.
    #[serde(rename = "code.highlight")]
    CodeHighlight {
        #[serde(default)]
        language: Option<String>,
        code: String,
    },
    /// Send a message. `message_id` is the client's id for it: a send repeated with the same id (a retry after the
    /// reply was lost) reaches pi once and gets the first one's reply.
    #[serde(rename = "session.send")]
    SessionSend {
        session: u64,
        message_id: String,
        text: String,
        #[serde(default)]
        mode: SendModeWire,
        /// The prompt box's draft: its images go with the message.
        #[serde(default)]
        draft: Option<crate::session::DraftKey>,
    },
    #[serde(rename = "session.abort")]
    SessionAbort { session: u64 },
    /// Removes a queued message (the state's `queue`). Refused with a `code` (`already_sent`, `sending`,
    /// `being_edited`) when it can't be.
    #[serde(rename = "queue.remove")]
    QueueRemove { session: u64, message: u64 },
    /// Moves a queued message to the other lane (steer or follow-up), at that lane's end.
    #[serde(rename = "queue.switch")]
    QueueSwitch { session: u64, message: u64 },
    /// Opens a queued message in the session's prompt box: the box's draft (`draft`, the box's key) takes its text and
    /// images, and what the box had comes back when the edit ends. It's never sent while it's open; sending the box
    /// (`session.send`) sends it as edited.
    #[serde(rename = "queue.edit")]
    QueueEdit {
        session: u64,
        message: u64,
        draft: crate::session::DraftKey,
    },
    /// Leaves the edit: the message stays as it was, and the box gets back what it had.
    #[serde(rename = "queue.cancel_edit")]
    QueueCancelEdit {
        session: u64,
        draft: crate::session::DraftKey,
    },
    /// Sends a queued message now: first at the next boundary while the agent works, a run of its own when idle.
    #[serde(rename = "queue.send")]
    QueueSend { session: u64, message: u64 },
    /// Answer a pending dialog with pi's `extension_ui_response` fields: `value`, `confirmed`, or `cancelled`.
    #[serde(rename = "session.answer")]
    SessionAnswer {
        session: u64,
        request_id: String,
        answer: serde_json::Value,
    },
    /// Answer a Piton question (the state's `questions`) with its typed answer. For the block question:
    /// `{"once": "sandbox" | "host"}`, `"deny"`, or `{"always": {"runtime", "scope": "project" | "global", "pattern"}}`.
    #[serde(rename = "session.decide")]
    SessionDecide {
        session: u64,
        question: String,
        answer: serde_json::Value,
    },
    /// The secrets the live sessions' fnox proxies use, each with its sessions: `fnox_off`, or `ready`.
    #[serde(rename = "credentials.list")]
    CredentialsList,
    /// Clears `secrets` from fnox's daemon and restarts the sessions that use them: `done` with the outcome when all
    /// are idle; `busy` with the busy ones when `wait` is false (nothing changed: ask, then send with `wait`);
    /// `waiting` when it waits for them (the daemon state shows it).
    #[serde(rename = "credentials.refresh")]
    CredentialsRefresh {
        secrets: crate::daemon::CredentialSecrets,
        #[serde(default)]
        wait: bool,
    },
    /// Cancels the refresh that waits. What was cleared stays cleared.
    #[serde(rename = "credentials.cancel")]
    CredentialsCancel,
}

/// A client's copy of a session view: the view it's of, and the last change it has.
#[derive(Debug, Clone, Copy, Deserialize)]
pub struct ResumePoint {
    pub view: u64,
    pub seq: u64,
}

/// What `models.list` lists for: a session (live: its pi; a first run not launched: its project), or a new session's
/// target.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum ModelsFor {
    Session { session: u64 },
    Target { target: crate::daemon::DraftTargetRequest },
}

/// What `session.resume` resumes and `session.delete` deletes: a session by key, or a project's pi session file that
/// no record has.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum ResumeTarget {
    Session { session: u64 },
    File { project: PathBuf, file: PathBuf },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TrustDecisionWire {
    Trusted,
    Declined,
}

/// One change of `keyboard.edit`: `binding` is the key's whole new value, as the file takes it (an action's name,
/// `false`, or an object of row kinds), or `null` (remove the key).
#[derive(Debug, Deserialize)]
pub struct KeyboardChangeWire {
    pub sequence: crate::config::KeySequence,
    pub binding: Option<crate::config::Binding>,
}

impl From<KeyboardChangeWire> for crate::config::BindingChange {
    fn from(wire: KeyboardChangeWire) -> Self {
        let value = match wire.binding {
            Some(binding) => crate::config::BindingEdit::Set(binding),
            None => crate::config::BindingEdit::Remove,
        };
        crate::config::BindingChange {
            sequence: wire.sequence,
            value,
        }
    }
}

impl From<TrustDecisionWire> for crate::state::Decision {
    fn from(wire: TrustDecisionWire) -> Self {
        match wire {
            TrustDecisionWire::Trusted => crate::state::Decision::Trusted,
            TrustDecisionWire::Declined => crate::state::Decision::Declined,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SendModeWire {
    /// A prompt when idle; a follow-up when the agent is working.
    #[default]
    Prompt,
    Steer,
    FollowUp,
}

/// Daemon-wide state for the apps.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct DaemonState {
    /// `<package version> (<git commit>[-dirty])` of the running daemon.
    pub version: String,
    /// This host's identity, stable across restarts and kept by `piton state export|import`.
    pub host_id: String,
    /// Keep-awake is enabled (`keep_awake` in the host file): the Mac is held awake while sessions are live.
    pub keep_awake: bool,
    /// The assertion is held right now (enabled and at least one live session).
    pub awake: bool,
    pub sessions: usize,
    /// Host logging (this Mac's app, the daemon, and the phone-log collector).
    pub logging: crate::logging::State,
    /// Every setting the apps show: its value, where it lives, and whether it waits for a restart.
    pub settings: Vec<crate::apps::SettingInfo>,
    /// The client file's `[[keyboard.shortcuts]]` blocks as written, every device's (the apps resolve them and check a
    /// write for the devices it covers): the last good read's when the file can't be used.
    pub keyboard_shortcuts: Vec<crate::config::KeymapBlock>,
    /// The theme this device draws with (or why its selection can't be used), and every theme for the selects.
    pub theme: crate::apps::ThemeState,
    /// Why the global files' latest version can't be used (the settings are the last good values).
    pub settings_error: Option<String>,
    /// The credential refresh: none, waiting for its sessions to be idle, restarting them, or how the last one ended.
    pub credential_refresh: crate::daemon::CredentialRefresh,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(json: serde_json::Value) -> ViewRequest {
        serde_json::from_value::<ViewEnvelope>(json).unwrap().request
    }

    #[test]
    fn model_requests_parse() {
        let request = parse(serde_json::json!({
            "id": "r1", "type": "session.set_model", "session": 3, "model": {"provider": "faux", "id": "faux-2"}
        }));
        assert!(
            matches!(&request, ViewRequest::SessionSetModel { session: 3, model } if model.pattern() == "faux/faux-2"),
            "{request:?}"
        );
        let request = parse(serde_json::json!({
            "id": "r2", "type": "session.choose", "session": 3, "model": {"provider": "faux", "id": "faux-2"},
            "thinking": "xhigh"
        }));
        assert!(
            matches!(&request, ViewRequest::SessionChoose { choice, .. }
                if choice.thinking == Some(crate::pi::models::ThinkingLevel::Xhigh) && choice.model.is_some()),
            "{request:?}"
        );
        let request = parse(serde_json::json!({"id": "r3", "type": "models.list", "session": 3}));
        assert!(
            matches!(request, ViewRequest::ModelsList(ModelsFor::Session { session: 3 })),
            "{request:?}"
        );
        let request = parse(serde_json::json!({
            "id": "r4", "type": "models.list",
            "target": {"kind": "new_session", "project": "/p", "checkout": {"kind": "new_worker"}}
        }));
        assert!(
            matches!(request, ViewRequest::ModelsList(ModelsFor::Target { .. })),
            "{request:?}"
        );
        let unknown = serde_json::from_value::<ViewEnvelope>(serde_json::json!({
            "id": "r5", "type": "session.set_thinking", "session": 3, "level": "extreme"
        }));
        assert!(unknown.is_err(), "a level pi doesn't have is refused at the boundary");
    }

    #[test]
    fn code_requests_parse() {
        let request = parse(serde_json::json!({"id": 1, "type": "code.highlight", "language": "rs", "code": "x"}));
        assert!(
            matches!(&request, ViewRequest::CodeHighlight { language: Some(l), code } if l == "rs" && code == "x"),
            "{request:?}"
        );
        let request = parse(serde_json::json!({"id": 2, "type": "code.highlight", "code": "x"}));
        assert!(
            matches!(request, ViewRequest::CodeHighlight { language: None, .. }),
            "{request:?}"
        );
        let request = parse(serde_json::json!({"id": 3, "type": "session.file_review", "session": 4, "dialog": "d1"}));
        assert!(
            matches!(&request, ViewRequest::SessionFileReview { session: 4, dialog } if dialog == "d1"),
            "{request:?}"
        );
        let request = parse(serde_json::json!({"id": 4, "type": "session.tool_diff", "session": 4, "call_id": "c1"}));
        assert!(
            matches!(&request, ViewRequest::SessionToolDiff { session: 4, call_id } if call_id == "c1"),
            "{request:?}"
        );
    }

    #[test]
    fn keyboard_edits_carry_names_false_tables_of_kinds_and_removals() {
        use crate::config::{Binding, BindingChange, BindingEdit};
        let request = parse(serde_json::json!({
            "id": 1, "type": "keyboard.edit", "context": ["picker", "projects"],
            "changes": [
                {"sequence": "return", "binding": {"project": "project_choose", "folder": false}},
                {"sequence": "command+c", "binding": "copy_absolute_path"},
                {"sequence": "command+x", "binding": false},
                {"sequence": "command+y", "binding": null},
            ]
        }));
        let ViewRequest::KeyboardEdit { changes, .. } = request else {
            panic!("{request:?}");
        };
        let changes: Vec<BindingChange> = changes.into_iter().map(Into::into).collect();
        assert!(matches!(&changes[0].value, BindingEdit::Set(Binding::PerKind(kinds)) if kinds.len() == 2));
        assert!(matches!(&changes[1].value, BindingEdit::Set(Binding::Every(_))));
        assert!(matches!(&changes[2].value, BindingEdit::Set(Binding::Every(_))));
        assert!(matches!(&changes[3].value, BindingEdit::Remove));
        let bad = serde_json::from_value::<ViewEnvelope>(serde_json::json!({
            "id": 2, "type": "keyboard.edit", "changes": [{"sequence": "return", "binding": "fly"}]
        }));
        assert!(bad.is_err());
    }
}
