//! Serving the native apps (the Mac app, the iPhone and iPad apps): their `view` protocol ([`protocol`]) over any line
//! transport, the Unix socket or the tailnet WebSocket ([`websocket`], admitting only the owner's devices through
//! [`tailnet`]); browsing the workspace roots ([`workspaces`]); and the Settings list ([`settings`]).
//!
//! This file is one connection. Requests carry an `id` and get one `reply`; session lists and session views are
//! pushed. Requests are taken in order: whatever a request does to a session (queue a message for pi, watch, unwatch) happens
//! before the next request is read, so a client's messages reach pi in the order it sent them. Waiting for the outcome
//! (pi's response, a launch, a stop) happens off the connection's loop, so a slow request never holds up the others or
//! the pushed session list.

mod protocol;
mod settings;
mod tailnet;
mod websocket;
mod workspaces;

use std::{collections::BTreeMap, sync::Arc};

use futures_util::{FutureExt, future::BoxFuture};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};

#[cfg(test)]
pub use self::settings::{AppliesInfo, CODE_FONT, Location as SettingLocation, TEXT_FONT, ValueType};
pub use self::{
    protocol::{DaemonState, ModelsFor, ResumeTarget, SendModeWire, TrustDecisionWire, ViewEnvelope, ViewRequest},
    settings::{
        Change as SettingChange, Destination as SettingDestination, SetError as SettingError, SettingInfo,
        Snapshot as SettingsSnapshot, ThemeState, validate as validate_setting, write as write_setting,
    },
    tailnet::{SelfNode, TailnetError, self_node as tailnet_self_node},
    websocket::serve_tailnet,
    workspaces::{check_start as check_workspace, roots as workspace_roots},
};
use crate::{
    daemon::Daemon,
    session::{
        ClientId, DEFAULT_VIEW_WINDOW, QueueCommand, QueueOutcome, SendMode, SessionCmd, SessionHandle, StopReason,
        ViewCommand, ViewId, WatchFrom,
    },
};

/// Serves one view connection from a client on `device`, named `name` in its hello (the device's own name: the
/// Environment widget lists watchers by it): `lines` are its requests, `out` its outgoing lines. Returns when `lines` ends.
pub async fn serve(
    daemon: Arc<Daemon>,
    device: crate::config::Device,
    name: Option<String>,
    mut lines: mpsc::UnboundedReceiver<String>,
    out: mpsc::UnboundedSender<Arc<str>>,
) {
    let watcher: ClientId = daemon.next_client_id();
    let mut watching: BTreeMap<u64, SessionHandle> = BTreeMap::new();
    let mut subscribed = false;
    let mut last_list: Option<String> = None;
    let mut last_state: Option<String> = None;
    let changed = daemon.status_changed_broadcast();
    let mut changed = changed.subscribe();
    loop {
        tokio::select! {
            line = lines.recv() => {
                let Some(line) = line else { break };
                let envelope: ViewEnvelope = match serde_json::from_str(&line) {
                    Ok(e) => e,
                    Err(e) => {
                        let id = serde_json::from_str::<Value>(&line).ok().and_then(|v| v.get("id").cloned()).unwrap_or(Value::Null);
                        let _ = out.send(reply(&id, Err(format!("invalid request: {e}"))));
                        continue;
                    }
                };
                let id = envelope.id.clone();
                let subscribes = matches!(envelope.request, ViewRequest::SessionsSubscribe);
                match handle(&daemon, device, name.as_deref(), watcher, &mut watching, &out, envelope.request) {
                    Handled::Now(result) => {
                        let _ = out.send(reply(&id, result));
                    }
                    Handled::Later(outcome) => {
                        let out = out.clone();
                        tokio::spawn(async move {
                            let _ = out.send(reply(&id, outcome.await));
                        });
                    }
                }
                if subscribes {
                    subscribed = true;
                    last_list = None;
                    last_state = None;
                }
            }
            _ = changed.recv() => {}
        }
        if subscribed {
            let list = sessions_line(&daemon);
            if last_list.as_deref() != Some(list.as_str()) {
                let _ = out.send(list.clone().into());
                last_list = Some(list);
            }
            let state = json!({"type": "daemon", "state": daemon.state(device)}).to_string();
            if last_state.as_deref() != Some(state.as_str()) {
                let _ = out.send(state.clone().into());
                last_state = Some(state);
            }
        }
    }
    for handle in watching.values() {
        let _ = handle.tx.send(SessionCmd::Unwatch { watcher });
    }
}

/// What a request comes to once it's been taken: its reply now, or the outcome to wait for.
enum Handled {
    Now(Result<Value, String>),
    Later(BoxFuture<'static, Result<Value, String>>),
}

impl From<Result<Value, String>> for Handled {
    fn from(result: Result<Value, String>) -> Self {
        Handled::Now(result)
    }
}

fn handle(
    daemon: &Arc<Daemon>,
    device: crate::config::Device,
    name: Option<&str>,
    watcher: ClientId,
    watching: &mut BTreeMap<u64, SessionHandle>,
    out: &mpsc::UnboundedSender<Arc<str>>,
    request: ViewRequest,
) -> Handled {
    let find = |key: u64| daemon.session(key).ok_or_else(|| format!("no live session {key}"));
    match request {
        ViewRequest::SessionsList => Ok(sessions_value(daemon)).into(),
        ViewRequest::DaemonState => Ok(json!({"state": daemon.state(device)})).into(),
        ViewRequest::SettingsSet {
            scope,
            key,
            value,
            local,
            section,
        } => {
            crate::log!("view client {watcher}: set {key} ({scope:?})");
            let daemon = daemon.clone();
            // Writes files: off the connection's loop.
            Handled::Later(
                async move {
                    tokio::task::spawn_blocking(move || {
                        let destination = crate::apps::SettingDestination { local, section, device };
                        crate::apps::validate_setting(scope, &key, &value, destination)
                            .and_then(|change| daemon.set_app_setting(change))
                            .map(|()| json!({"state": daemon.state(device)}))
                            .map_err(|e| e.to_string())
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::KeyboardEdit {
            context,
            device: block_device,
            new_block,
            changes,
        } => {
            let target = match new_block {
                true => crate::config::BlockTarget::New,
                false => crate::config::BlockTarget::Last,
            };
            crate::log!("view client {watcher}: edit keyboard shortcuts");
            let daemon = daemon.clone();
            let changes: Vec<crate::config::BindingChange> = changes.into_iter().map(Into::into).collect();
            // Writes the file: off the connection's loop.
            Handled::Later(
                async move {
                    tokio::task::spawn_blocking(move || {
                        daemon
                            .edit_keymap(&context, block_device, target, &changes)
                            .map(|()| json!({"state": daemon.state(device)}))
                            .map_err(|e| e.to_string())
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::DaemonLogging { policy } => {
            crate::log!("view client {watcher}: logging change");
            daemon.set_logging(policy);
            Ok(json!({"state": daemon.state(device)})).into()
        }
        // The connection pushes the list after the reply (see `serve`).
        ViewRequest::SessionsSubscribe => Ok(json!({})).into(),
        ViewRequest::WorkspacesTree => {
            let daemon = daemon.clone();
            // Walks the roots' folders: off the connection's loop.
            Handled::Later(
                async move {
                    tokio::task::spawn_blocking(move || {
                        let roots = crate::apps::workspaces::roots(&daemon.config().roots);
                        crate::apps::workspaces::tree(&roots)
                            .map_err(|e| e.to_string())
                            .and_then(|tree| serde_json::to_value(tree).map_err(|e| e.to_string()))
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::TrackerIssues { workspace, list } => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let roots = crate::apps::workspaces::roots(&daemon.config().roots);
                    let workspace =
                        crate::apps::workspaces::check_start(&roots, &workspace).map_err(|e| e.to_string())?;
                    let listing = daemon
                        .tracker_issues(&workspace, list)
                        .await
                        .map_err(|e| e.to_string())?;
                    serde_json::to_value(listing).map_err(|e| e.to_string())
                }
                .boxed(),
            )
        }
        ViewRequest::TrackerSearch { workspace, query } => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let roots = crate::apps::workspaces::roots(&daemon.config().roots);
                    let workspace =
                        crate::apps::workspaces::check_start(&roots, &workspace).map_err(|e| e.to_string())?;
                    let found = daemon
                        .tracker_search(&workspace, &query)
                        .await
                        .map_err(|e| e.to_string())?;
                    serde_json::to_value(found).map_err(|e| e.to_string())
                }
                .boxed(),
            )
        }
        ViewRequest::TrustDecide {
            workspace,
            decision,
            grants,
        } => {
            crate::log!("view client {watcher}: trust decision for {}", workspace.display());
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let roots = crate::apps::workspaces::roots(&daemon.config().roots);
                    let workspace =
                        crate::apps::workspaces::check_start(&roots, &workspace).map_err(|e| e.to_string())?;
                    tokio::task::spawn_blocking(move || {
                        daemon
                            .decide_trust(&workspace, decision.into(), &grants)
                            .map(|state| json!({"trust": state}))
                            .map_err(|e| e.to_string())
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::ProjectsList => daemon
            .projects()
            .map(|projects| json!(projects))
            .map_err(|e| e.to_string())
            .into(),
        ViewRequest::ProjectFavorite { project, favorite } => {
            let daemon = daemon.clone();
            // Writes the host file: off the connection's loop. Replies with the projects as they are now.
            Handled::Later(
                async move {
                    tokio::task::spawn_blocking(move || {
                        daemon
                            .set_favorite(&project, favorite)
                            .and_then(|()| daemon.projects())
                            .map(|projects| json!(projects))
                            .map_err(|e| e.to_string())
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::ProjectWorkers { project } => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let workers = daemon.project_workers(&project).await.map_err(|e| e.to_string())?;
                    Ok(json!({"workers": workers}))
                }
                .boxed(),
            )
        }
        ViewRequest::ProjectSessions { project, before, limit } => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let history = daemon
                        .project_history(
                            &project,
                            before,
                            limit.unwrap_or(crate::daemon::PROJECT_HISTORY_PAGE).min(100),
                        )
                        .await
                        .map_err(|e| e.to_string())?;
                    Ok(json!(history))
                }
                .boxed(),
            )
        }
        ViewRequest::SessionCreate(request) => {
            crate::log!("view client {watcher}: create a session");
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    match daemon.create_session(request, crate::daemon::Caller::Apps).await {
                        Ok(crate::daemon::Created::Session(entry)) => Ok(json!({"session": entry})),
                        // Not a failure: the user decides (`trust.decide`), then the app creates it again.
                        Ok(crate::daemon::Created::TrustNeeded(needed)) => Ok(json!({"trust_needed": needed})),
                        Err(e) => Err(e.to_string()),
                    }
                }
                .boxed(),
            )
        }
        ViewRequest::DraftSave {
            draft,
            target,
            text,
            at,
        } => daemon
            .save_draft(draft, target, text, at, crate::daemon::Caller::Apps)
            .map(|saved| json!(saved))
            .map_err(|e| e.to_string())
            .into(),
        ViewRequest::DraftAttach {
            draft,
            image,
            target,
            mime_type,
            data,
            at,
        } => daemon
            .attach_image(
                draft,
                &image,
                target,
                &mime_type,
                &data,
                at,
                crate::daemon::Caller::Apps,
            )
            .map(|draft| json!({"draft": draft}))
            .map_err(|e| e.to_string())
            .into(),
        ViewRequest::DraftDetach { draft, image } => daemon
            .detach_image(&draft, &image)
            .map(|saved| json!(saved))
            .map_err(|e| e.to_string())
            .into(),
        ViewRequest::DraftImage { draft, image } => daemon
            .draft_image(&draft, &image)
            .map(|(kind, data)| json!({"mime_type": kind, "data": data}))
            .map_err(|e| e.to_string())
            .into(),
        ViewRequest::DraftRetarget { draft, target } => daemon
            .retarget_draft(&draft, target, crate::daemon::Caller::Apps)
            .map(|draft| json!({"draft": draft}))
            .map_err(|e| e.to_string())
            .into(),
        ViewRequest::ProjectOpen { project } => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let opened = daemon.open_project(&project).await.map_err(|e| e.to_string())?;
                    Ok(json!(opened))
                }
                .boxed(),
            )
        }
        ViewRequest::SessionRetry { session, answers } => {
            crate::log!("view client {watcher}: retry session {session}");
            let daemon = daemon.clone();
            route(async move { daemon.retry_session(session, answers).await })
        }
        ViewRequest::SessionResume(target) => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let key = match target {
                        ResumeTarget::Session { session } => {
                            crate::log!("view client {watcher}: resume session {session}");
                            daemon
                                .resume_session(session, crate::daemon::Caller::Apps)
                                .await
                                .map(|()| session)
                        }
                        ResumeTarget::File { project, file } => {
                            crate::log!("view client {watcher}: resume a session file of {}", project.display());
                            daemon
                                .resume_file(
                                    &project,
                                    &file,
                                    crate::launch::LaunchMode::Sandbox,
                                    crate::daemon::Caller::Apps,
                                )
                                .await
                        }
                    }
                    .map_err(|e| e.to_string())?;
                    Ok(json!({"session": daemon.session_entry(key)}))
                }
                .boxed(),
            )
        }
        ViewRequest::SessionDiscard { session } => {
            crate::log!("view client {watcher}: discard session {session}");
            let daemon = daemon.clone();
            route(async move { daemon.discard_session(session).await })
        }
        ViewRequest::SessionRename { session, title } => {
            let daemon = daemon.clone();
            route(async move { daemon.rename_session(session, &title).await })
        }
        ViewRequest::ModelsList(ModelsFor::Session { session }) => match daemon.session(session) {
            // A live session's pi knows its models.
            Some(handle) => view_command(Ok(handle), watcher, ViewCommand::Models),
            None => {
                let daemon = daemon.clone();
                Handled::Later(
                    async move {
                        daemon
                            .session_models(session)
                            .await
                            .map(|list| json!(list))
                            .map_err(|e| e.to_string())
                    }
                    .boxed(),
                )
            }
        },
        ViewRequest::ModelsList(ModelsFor::Target { target }) => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    daemon
                        .target_models(target, crate::daemon::Caller::Apps)
                        .await
                        .map(|list| json!(list))
                        .map_err(|e| e.to_string())
                }
                .boxed(),
            )
        }
        ViewRequest::SessionChoose { session, choice } => {
            let daemon = daemon.clone();
            route(async move { daemon.choose_model(session, choice).await })
        }
        ViewRequest::SessionSetModel { session, model } => {
            crate::log!("view client {watcher}: session {session} uses {}", model.pattern());
            view_command(find(session), watcher, ViewCommand::SetModel(model))
        }
        ViewRequest::SessionSetThinking { session, level } => {
            view_command(find(session), watcher, ViewCommand::SetThinking(level))
        }
        ViewRequest::SessionDelete(target) => {
            let daemon = daemon.clone();
            match target {
                ResumeTarget::Session { session } => {
                    crate::log!("view client {watcher}: delete session {session}");
                    route(async move { daemon.delete_session(session).await })
                }
                ResumeTarget::File { project, file } => {
                    crate::log!("view client {watcher}: delete a session file of {}", project.display());
                    route(async move { daemon.delete_file(&project, &file, crate::daemon::Caller::Apps).await })
                }
            }
        }
        ViewRequest::WorkerDeleteCheck { path } => {
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let path = checked_worker(&daemon, &path)?;
                    let check = daemon.worker_delete_check(path).await.map_err(|e| e.to_string())?;
                    Ok(json!(check))
                }
                .boxed(),
            )
        }
        ViewRequest::WorkerDelete {
            path,
            seen,
            delete_sessions,
            update,
        } => {
            crate::log!("view client {watcher}: delete worker {}", path.display());
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    let path = checked_worker(&daemon, &path)?;
                    let sessions = match delete_sessions {
                        true => crate::daemon::WorkerSessions::Delete,
                        false => crate::daemon::WorkerSessions::Archive,
                    };
                    let consent = crate::daemon::DeleteConsent::Confirmed { seen, sessions };
                    match daemon.delete_worker(path, consent, update).await {
                        Ok(crate::daemon::Deleted { stopped, warning }) => {
                            Ok(json!({"stopped": stopped, "warning": warning}))
                        }
                        // A question (protected files) or `changed`: the client asks and sends again.
                        Err(refusal) => Ok(json!({"refused": refusal, "message": refusal.to_string()})),
                    }
                }
                .boxed(),
            )
        }
        ViewRequest::SessionStop { session } => {
            let handle = match find(session) {
                Ok(handle) => handle,
                Err(e) => return Err(e).into(),
            };
            crate::log!("session {session}: stop requested by view client {watcher}");
            Handled::Later(
                async move {
                    let forced = handle.stop(StopReason::Requested).await.is_some_and(|o| o.forced);
                    Ok(json!({"forced": forced}))
                }
                .boxed(),
            )
        }
        ViewRequest::SessionWatch { session, from, limit } => {
            let handle = match find(session) {
                Ok(handle) => handle,
                Err(e) => return Err(e).into(),
            };
            crate::log!(
                "view client {watcher}: watch session {session}{}",
                from.map_or_else(
                    || " (snapshot)".to_string(),
                    |from| format!(" from view {} seq {}", from.view, from.seq)
                )
            );
            if let Some(previous) = watching.remove(&session) {
                let _ = previous.tx.send(SessionCmd::Unwatch { watcher });
            }
            let limit = limit.unwrap_or(DEFAULT_VIEW_WINDOW);
            let from = match from {
                Some(from) => WatchFrom::Resume {
                    view: ViewId::new(from.view),
                    seq: from.seq,
                    limit,
                },
                None => WatchFrom::Snapshot { limit },
            };
            // The session task writes view lines straight to this connection.
            let tx = out.clone();
            if handle
                .tx
                .send(SessionCmd::Watch {
                    watcher,
                    tx,
                    from,
                    device,
                    name: name.map(str::to_string),
                })
                .is_err()
            {
                return Err(format!("session {session} ended")).into();
            }
            watching.insert(session, handle);
            Ok(json!({})).into()
        }
        ViewRequest::SessionUnwatch { session } => {
            crate::log!("view client {watcher}: unwatch session {session}");
            if let Some(handle) = watching.remove(&session) {
                let _ = handle.tx.send(SessionCmd::Unwatch { watcher });
            }
            Ok(json!({})).into()
        }
        ViewRequest::ConversationHistory { session, before, limit } => {
            ask(find(session), |reply| SessionCmd::ConversationHistory {
                before,
                limit: limit.unwrap_or(DEFAULT_VIEW_WINDOW),
                reply,
            })
        }
        ViewRequest::SessionToolOutput { session, call_id } => {
            ask(find(session), |reply| SessionCmd::ToolOutput { call_id, reply })
        }
        ViewRequest::SessionImage { session, image } => ask(find(session), |reply| SessionCmd::Image { image, reply }),
        ViewRequest::SessionFileReview { session, dialog } => {
            let handle = match find(session) {
                Ok(handle) => handle,
                Err(e) => return Err(e).into(),
            };
            let (tx, rx) = oneshot::channel();
            if handle.tx.send(SessionCmd::FileReview { dialog, reply: tx }).is_err() {
                return Err("session ended".to_string()).into();
            }
            // The session hands over the review; reading the file, diffing, and highlighting happen off its task.
            Handled::Later(
                async move {
                    let (review, workspace) = rx.await.map_err(|_| "session ended".to_string())??;
                    tokio::task::spawn_blocking(move || {
                        serde_json::to_value(crate::session::file_review::diff(&review, &workspace))
                            .map_err(|e| e.to_string())
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::SessionToolDiff { session, call_id } => {
            let handle = match find(session) {
                Ok(handle) => handle,
                Err(e) => return Err(e).into(),
            };
            let (tx, rx) = oneshot::channel();
            if handle.tx.send(SessionCmd::ToolDiff { call_id, reply: tx }).is_err() {
                return Err("session ended".to_string()).into();
            }
            // As a review's: reading the file, diffing, and highlighting happen off the session's task.
            Handled::Later(
                async move {
                    let (change, before, workspace) = rx.await.map_err(|_| "session ended".to_string())??;
                    tokio::task::spawn_blocking(move || {
                        serde_json::to_value(crate::session::file_change::diff(&change, &before, &workspace))
                            .map_err(|e| e.to_string())
                    })
                    .await
                    .map_err(|e| e.to_string())?
                }
                .boxed(),
            )
        }
        ViewRequest::CodeHighlight { language, code } => Handled::Later(
            async move {
                tokio::task::spawn_blocking(move || {
                    let language = language.as_deref().and_then(crate::code::Language::from_name);
                    let highlighted = crate::code::highlight(language, &code);
                    let mut reply = serde_json::to_value(&*highlighted).map_err(|e| e.to_string())?;
                    if let (Some(language), Value::Object(map)) = (language, &mut reply) {
                        map.insert("language".into(), json!(language));
                    }
                    Ok(reply)
                })
                .await
                .map_err(|e| e.to_string())?
            }
            .boxed(),
        ),
        ViewRequest::SessionSend {
            session,
            message_id,
            text,
            mode,
            draft,
        } => {
            crate::log!("view client {watcher}: message received for session {session}");
            let mode = match mode {
                SendModeWire::Prompt => SendMode::Prompt,
                SendModeWire::Steer => SendMode::Steer,
                SendModeWire::FollowUp => SendMode::FollowUp,
            };
            // The box's images go with the message. A repeat of a sent message (the same id) is answered by the
            // session before it reads them, and its draft is gone by then.
            let images = match draft.as_ref().map(|key| daemon.images_for_pi(key)).transpose() {
                Ok(images) => images.unwrap_or_default(),
                Err(e) => return Handled::Now(Err(e.to_string())),
            };
            let command = ViewCommand::Send {
                message: message_id,
                text,
                images,
                mode,
            };
            let daemon = daemon.clone();
            match view_command(find(session), watcher, command) {
                Handled::Now(result) => Handled::Now(result),
                Handled::Later(outcome) => Handled::Later(
                    async move {
                        let mut result = outcome.await;
                        match &mut result {
                            Ok(data) => {
                                crate::log!("view client {watcher}: message acknowledged for session {session}");
                                // Sent: the composer's draft is done. A queued message sent as edited gives the box
                                // back what it had before the edit.
                                let box_key = daemon.session_box_key(session);
                                daemon.message_sent(session);
                                let restore = data.as_object_mut().and_then(|d| d.remove("restore"));
                                // Under the box's key: the one sent, else the session's draft's (a box sends its key
                                // only with images), else a new one.
                                let key = draft.or(box_key).or_else(|| {
                                    crate::session::DraftKey::parse(&format!("restored-{}", crate::session::now_ms()))
                                });
                                if let (Some(restore), Some(key)) = (restore, key) {
                                    let content = crate::session::queue::BoxContent {
                                        text: restore["text"].as_str().unwrap_or_default().to_string(),
                                        images: restore["images"].as_array().cloned().unwrap_or_default(),
                                    };
                                    match daemon.fill_session_box(session, key, &content) {
                                        Ok(kept) => data["draft"] = json!(kept),
                                        Err(e) => crate::log!("session {session}: can't restore its prompt box: {e}"),
                                    }
                                }
                            }
                            Err(_) => crate::log!("view client {watcher}: message refused for session {session}"),
                        }
                        result
                    }
                    .boxed(),
                ),
            }
        }
        ViewRequest::SessionAbort { session } => view_command(find(session), watcher, ViewCommand::Abort),
        ViewRequest::QueueRemove { session, message } => {
            queue_change(daemon, find(session), session, QueueCommand::Remove(message), None)
        }
        ViewRequest::QueueSwitch { session, message } => {
            queue_change(daemon, find(session), session, QueueCommand::Switch(message), None)
        }
        ViewRequest::QueueSend { session, message } => {
            queue_change(daemon, find(session), session, QueueCommand::SendNow(message), None)
        }
        ViewRequest::QueueEdit {
            session,
            message,
            draft,
        } => {
            let previous = match daemon.session_box(session) {
                Ok(previous) => previous,
                Err(e) => return Handled::Now(Err(e.to_string())),
            };
            queue_change(
                daemon,
                find(session),
                session,
                QueueCommand::Edit { message, previous },
                Some(draft),
            )
        }
        ViewRequest::QueueCancelEdit { session, draft } => {
            queue_change(daemon, find(session), session, QueueCommand::CancelEdit, Some(draft))
        }
        ViewRequest::SessionAnswer {
            session,
            request_id,
            answer,
        } => view_command(find(session), watcher, ViewCommand::Answer { request_id, answer }),
        ViewRequest::SessionDecide {
            session,
            question,
            answer,
        } => view_command(find(session), watcher, ViewCommand::Decide { question, answer }),
        ViewRequest::CredentialsList => Ok(json!(daemon.credentials())).into(),
        ViewRequest::CredentialsRefresh { secrets, wait } => {
            crate::log!("view client {watcher}: refresh credentials {secrets:?} (wait: {wait})");
            let daemon = daemon.clone();
            Handled::Later(
                async move {
                    daemon
                        .refresh_credentials(secrets, wait)
                        .await
                        .map(|reply| json!(reply))
                        .map_err(|e| e.to_string())
                }
                .boxed(),
            )
        }
        ViewRequest::CredentialsCancel => daemon
            .cancel_credential_refresh()
            .map(|()| json!({}))
            .map_err(|e| e.to_string())
            .into(),
    }
}

/// A worker the apps may delete: under the roots, as every path they send.
fn checked_worker(daemon: &Daemon, path: &std::path::Path) -> Result<std::path::PathBuf, String> {
    let roots = crate::apps::workspace_roots(&daemon.config().roots);
    crate::apps::check_workspace(&roots, path).map_err(|e| e.to_string())
}

/// A route operation's reply: `{}` once it's done (or, for steps, started).
fn route(
    outcome: impl std::future::Future<Output = Result<(), crate::daemon::RouteError>> + Send + 'static,
) -> Handled {
    Handled::Later(async move { outcome.await.map(|()| json!({})).map_err(|e| e.to_string()) }.boxed())
}

fn view_command(handle: Result<SessionHandle, String>, watcher: ClientId, command: ViewCommand) -> Handled {
    ask(handle, |reply| SessionCmd::View {
        watcher,
        command,
        reply,
    })
}

/// A change to a queued message. Replies `{}`, `{draft?}` when it changed the prompt box (`draft` is the box's key:
/// the box shows the queued message, or gets back what it had), or `{refused: {code, ...}, message}` when the queue
/// refused it (the message was sent, removed, or is being edited).
fn queue_change(
    daemon: &Arc<Daemon>,
    handle: Result<SessionHandle, String>,
    session: u64,
    command: QueueCommand,
    draft: Option<crate::session::DraftKey>,
) -> Handled {
    let handle = match handle {
        Ok(handle) => handle,
        Err(e) => return Handled::Now(Err(e)),
    };
    let (reply, outcome) = oneshot::channel();
    if handle.tx.send(SessionCmd::QueueChange { command, reply }).is_err() {
        return Handled::Now(Err("session ended".to_string()));
    }
    let daemon = daemon.clone();
    Handled::Later(
        async move {
            match outcome.await.map_err(|_| "session ended".to_string())? {
                Ok(QueueOutcome::Done) => Ok(json!({})),
                Ok(QueueOutcome::Content(content)) => {
                    let Some(key) = draft else { return Ok(json!({})) };
                    let kept = daemon
                        .fill_session_box(session, key, &content)
                        .map_err(|e| e.to_string())?;
                    Ok(json!({"draft": kept}))
                }
                Err(refusal) => Ok(json!({"refused": refusal, "message": refusal.to_string()})),
            }
        }
        .boxed(),
    )
}

/// Queues a command on the session now, in request order; its reply is waited for later.
fn ask(
    handle: Result<SessionHandle, String>,
    make: impl FnOnce(oneshot::Sender<Result<Value, String>>) -> SessionCmd,
) -> Handled {
    let handle = match handle {
        Ok(handle) => handle,
        Err(e) => return Handled::Now(Err(e)),
    };
    let (tx, rx) = oneshot::channel();
    if handle.tx.send(make(tx)).is_err() {
        return Handled::Now(Err("session ended".to_string()));
    }
    Handled::Later(async move { rx.await.map_err(|_| "session ended".to_string())? }.boxed())
}

fn sessions_value(daemon: &Daemon) -> Value {
    let sessions = daemon.session_entries();
    let groups = daemon.session_groups(&sessions);
    json!({"sessions": sessions, "drafts": daemon.new_session_drafts(), "groups": groups})
}

fn sessions_line(daemon: &Daemon) -> String {
    let mut value = sessions_value(daemon);
    if let Value::Object(map) = &mut value {
        map.insert("type".into(), json!("sessions"));
    }
    value.to_string()
}

fn reply(id: &Value, result: Result<Value, String>) -> Arc<str> {
    match result {
        Ok(data) => json!({"type": "reply", "id": id, "ok": true, "data": data}),
        Err(error) => json!({"type": "reply", "id": id, "ok": false, "error": error}),
    }
    .to_string()
    .into()
}
