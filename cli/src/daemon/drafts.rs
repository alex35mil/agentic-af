//! Drafts (`session::Draft`): the unsent text of every prompt box, kept so every client shows it and it survives
//! restarts. A draft exists only while it has text; a save older than the one kept loses (each device says when its
//! text was typed). See "Drafts" in docs/design.md.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::{Daemon, route::RouteError};
use crate::{
    launch::LaunchMode,
    session::{
        CheckoutOf, Draft, DraftKey, DraftTarget, NewCheckout, SessionKey,
        attachments::{AttachError, ImageId, ImageType},
        lock,
    },
};

/// The saved drafts, by key.
#[derive(Default)]
pub struct Drafts(std::sync::Mutex<BTreeMap<DraftKey, Draft>>);

impl Drafts {
    pub fn all(&self) -> Vec<Draft> {
        lock(&self.0).values().cloned().collect()
    }

    pub fn get(&self, key: &DraftKey) -> Option<Draft> {
        lock(&self.0).get(key).cloned()
    }

    /// The draft of `session`'s prompt box.
    pub fn of_session(&self, session: SessionKey) -> Option<Draft> {
        lock(&self.0)
            .values()
            .find(|d| d.target.session() == Some(session))
            .cloned()
    }

    pub(super) fn replace(&self, drafts: Vec<Draft>) {
        *lock(&self.0) = drafts.into_iter().map(|d| (d.key.clone(), d)).collect();
    }
}

/// What a client asks a draft to be for: a new session (its project and choices), or a session's prompt box.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum TargetRequest {
    NewSession {
        project: std::path::PathBuf,
        checkout: NewCheckout,
        #[serde(default)]
        mode: Option<LaunchMode>,
        #[serde(default)]
        item: Option<crate::relations::TrackerItem>,
        /// The model and thinking level; left out, pi's defaults.
        #[serde(default)]
        choice: crate::pi::models::ModelChoice,
    },
    Session {
        session: SessionKey,
    },
}

/// A save's outcome: the draft as kept (yours, or a newer one from another device), or none (empty text removed it).
#[derive(Debug, Clone, Serialize)]
pub struct Saved {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub draft: Option<Draft>,
}

type Result<T> = std::result::Result<T, RouteError>;

impl Daemon {
    /// Where a new session's models are listed, and in which mode: its existing worker, or the project's source
    /// checkout (a new worker is cloned from it).
    pub(super) fn models_workspace(
        &self,
        request: TargetRequest,
        caller: super::Caller,
    ) -> Result<(std::path::PathBuf, LaunchMode)> {
        match self.draft_target(request, caller)? {
            DraftTarget::NewSession {
                project,
                checkout,
                mode,
                ..
            } => {
                let workspace = match checkout {
                    NewCheckout::Source | NewCheckout::NewWorker => project,
                    NewCheckout::Worker { name } => crate::project::workers_dir(&project)
                        .map(|dir| dir.join(name))
                        .ok_or_else(|| RouteError::Project {
                            message: format!("{} has no workers", project.display()),
                        })?,
                };
                Ok((workspace, mode))
            }
            DraftTarget::Session { .. } => Err(RouteError::WrongState {
                state: "draft",
                message: "a session's models are its own: list them by session".into(),
            }),
        }
    }

    /// The target a client asks for, checked: a new session's project (roots for the apps, a checkout; a worker given
    /// as the project names its project and that worker) and existing worker, or a session whose prompt box takes a
    /// draft.
    fn draft_target(&self, request: TargetRequest, caller: super::Caller) -> Result<DraftTarget> {
        match request {
            TargetRequest::NewSession {
                project,
                checkout,
                mode,
                item,
                choice,
            } => {
                let (project, picked) = self.project_of(&project, caller)?;
                let checkout = match (checkout, picked) {
                    (NewCheckout::Source, CheckoutOf::Worker { name }) => NewCheckout::Worker { name },
                    (NewCheckout::Source, CheckoutOf::Source) => NewCheckout::Source,
                    (NewCheckout::NewWorker, _) => NewCheckout::NewWorker,
                    (NewCheckout::Worker { name }, _) => {
                        let path = crate::project::workers_dir(&project).map(|dir| dir.join(&name));
                        match path.map(|p| self.worker_info(&p)) {
                            Some(Ok(_)) => NewCheckout::Worker { name },
                            Some(Err(refusal)) => {
                                return Err(RouteError::Project {
                                    message: refusal.to_string(),
                                });
                            }
                            None => {
                                return Err(RouteError::Project {
                                    message: format!("{} has no workers", project.display()),
                                });
                            }
                        }
                    }
                };
                Ok(DraftTarget::NewSession {
                    project,
                    checkout,
                    mode: mode.unwrap_or(LaunchMode::Sandbox),
                    item,
                    choice,
                })
            }
            TargetRequest::Session { session } => {
                let record = self.records.get(session).ok_or(RouteError::Unknown { key: session })?;
                match record.placement.takes_draft() {
                    true => Ok(DraftTarget::Session { session }),
                    false => Err(RouteError::WrongState {
                        state: record.placement.name(),
                        message: format!("a {} session's prompt box takes no draft", record.placement.name()),
                    }),
                }
            }
        }
    }

    /// Saves a prompt box's text under `key` (the client's id for it): creates the draft, saves its text, or, with empty
    /// text and no images, deletes it. A save older (`at`) than the kept one loses, and the reply carries the kept one.
    /// The images stay as they are (`attach_image`, `detach_image` change them).
    pub fn save_draft(
        &self,
        key: DraftKey,
        target: TargetRequest,
        text: String,
        at: u64,
        caller: super::Caller,
    ) -> Result<Saved> {
        crate::state::check_draft(&text).map_err(|e| RouteError::DraftTooLarge {
            size: e.size,
            limit: e.limit,
            message: e.to_string(),
        })?;
        let mut drafts = lock(&self.drafts.0);
        if let Some(kept) = drafts.get(&key)
            && kept.updated_at > at
        {
            return Ok(Saved {
                draft: Some(kept.clone()),
            });
        }
        // A draft's target is checked when it's made; later saves keep it (`draft.retarget` changes it).
        let (target, images) = match drafts.get(&key) {
            Some(kept) => (kept.target.clone(), kept.images.clone()),
            None => (self.draft_target(target, caller)?, Vec::new()),
        };
        let draft = Draft {
            key: key.clone(),
            text,
            images,
            target,
            updated_at: at,
        };
        if draft.is_empty() {
            lock(&self.state).delete_draft(&key)?;
            drafts.remove(&key);
            drop(drafts);
            let _ = self.list_changed.send(());
            return Ok(Saved { draft: None });
        }
        lock(&self.state).put_draft(&draft)?;
        self.keep(&mut drafts, draft.clone());
        drop(drafts);
        let _ = self.list_changed.send(());
        Ok(Saved { draft: Some(draft) })
    }

    /// Keeps a saved draft in memory. A session has one draft: another key for it replaces the first, images and all
    /// (`put_draft` has replaced its row already).
    fn keep(&self, drafts: &mut BTreeMap<DraftKey, Draft>, draft: Draft) {
        if let Some(session) = draft.target.session() {
            drafts.retain(|k, d| {
                let replaced = k != &draft.key && d.target.session() == Some(session);
                if replaced {
                    self.attachments.remove_all(k);
                }
                !replaced
            });
        }
        drafts.insert(draft.key.clone(), draft);
    }

    /// Changes what a new-session draft is for: where it runs, sandbox or host, its item. Checked as a new draft is.
    pub fn retarget_draft(&self, key: &DraftKey, target: TargetRequest, caller: super::Caller) -> Result<Draft> {
        let target = match target {
            new @ TargetRequest::NewSession { .. } => self.draft_target(new, caller)?,
            TargetRequest::Session { .. } => {
                return Err(RouteError::WrongState {
                    state: "draft",
                    message: "only a new session's draft changes what it's for".into(),
                });
            }
        };
        let mut drafts = lock(&self.drafts.0);
        let Some(kept) = drafts.get(key) else {
            return Err(RouteError::NoDraft { key: key.clone() });
        };
        match kept.target {
            DraftTarget::NewSession { .. } => {}
            DraftTarget::Session { .. } => {
                return Err(RouteError::WrongState {
                    state: "draft",
                    message: "a session's draft stays with its session".into(),
                });
            }
        }
        let draft = Draft { target, ..kept.clone() };
        lock(&self.state).put_draft(&draft)?;
        drafts.insert(key.clone(), draft.clone());
        drop(drafts);
        let _ = self.list_changed.send(());
        Ok(draft)
    }

    /// A message was sent from `session`'s prompt box: its draft is done.
    pub fn message_sent(&self, session: SessionKey) {
        if let Some(draft) = self.drafts.of_session(session)
            && let Err(e) = self.drop_draft(&draft.key)
        {
            crate::log!("session {session}: can't drop its sent draft: {e}");
        }
    }

    /// The drafts of sessions not created yet, for the session list (newest first).
    pub fn new_session_drafts(&self) -> Vec<Draft> {
        let mut drafts: Vec<Draft> = self
            .drafts
            .all()
            .into_iter()
            .filter(|d| d.target.session().is_none())
            .collect();
        drafts.sort_by_key(|d| std::cmp::Reverse(d.updated_at));
        drafts
    }

    /// Removes a draft and its images (sent, or its session gone).
    pub(super) fn drop_draft(&self, key: &DraftKey) -> Result<()> {
        lock(&self.state).delete_draft(key)?;
        lock(&self.drafts.0).remove(key);
        self.attachments.remove_all(key);
        let _ = self.list_changed.send(());
        Ok(())
    }

    /// Adds image `id` to the draft `key` (creating the draft for `target` when there's none): the draft as kept. A
    /// draft that already lists `id` (the same attach sent again after its reply was lost) is kept as it is.
    #[allow(clippy::too_many_arguments)]
    pub fn attach_image(
        &self,
        key: DraftKey,
        id: &ImageId,
        target: TargetRequest,
        mime_type: &str,
        data: &str,
        at: u64,
        caller: super::Caller,
    ) -> Result<Draft> {
        let mut drafts = lock(&self.drafts.0);
        if let Some(kept) = drafts.get(&key)
            && kept.images.iter().any(|image| image.id == id.as_str())
        {
            return Ok(kept.clone());
        }
        let mut draft = match drafts.get(&key) {
            Some(kept) => kept.clone(),
            None => Draft {
                key: key.clone(),
                text: String::new(),
                images: Vec::new(),
                target: self.draft_target(target, caller)?,
                updated_at: at,
            },
        };
        let image = self.attachments.add(&key, id, draft.images.len(), mime_type, data)?;
        draft.images.push(image.clone());
        draft.updated_at = draft.updated_at.max(at);
        if let Err(e) = lock(&self.state).put_draft(&draft) {
            self.attachments.remove(&key, &image.id);
            return Err(e.into());
        }
        self.keep(&mut drafts, draft.clone());
        drop(drafts);
        let _ = self.list_changed.send(());
        Ok(draft)
    }

    /// Removes one image from a draft; a draft left with no text and no images is gone. The draft as kept, or none.
    /// Removing what's already gone is done, not an error, so a removal sent again after its reply was lost settles:
    /// an image the draft doesn't list leaves the draft as it is, and a draft that's gone (the first removal took its
    /// last image) stays gone.
    pub fn detach_image(&self, key: &DraftKey, image: &str) -> Result<Saved> {
        let mut drafts = lock(&self.drafts.0);
        let Some(kept) = drafts.get(key) else {
            return Ok(Saved { draft: None });
        };
        let mut draft = kept.clone();
        let before = draft.images.len();
        draft.images.retain(|i| i.id != image);
        if draft.images.len() == before {
            return Ok(Saved {
                draft: Some(kept.clone()),
            });
        }
        if draft.is_empty() {
            lock(&self.state).delete_draft(key)?;
            drafts.remove(key);
            self.attachments.remove_all(key);
            drop(drafts);
            let _ = self.list_changed.send(());
            return Ok(Saved { draft: None });
        }
        lock(&self.state).put_draft(&draft)?;
        self.attachments.remove(key, image);
        drafts.insert(key.clone(), draft.clone());
        drop(drafts);
        let _ = self.list_changed.send(());
        Ok(Saved { draft: Some(draft) })
    }

    /// One image of a draft, with its data (base64).
    pub fn draft_image(&self, key: &DraftKey, image: &str) -> Result<(ImageType, String)> {
        let draft = self
            .drafts
            .get(key)
            .ok_or_else(|| RouteError::NoDraft { key: key.clone() })?;
        let found = draft
            .images
            .iter()
            .find(|i| i.id == image)
            .ok_or_else(|| AttachError::Unknown { id: image.to_string() })?;
        Ok((found.mime_type, self.attachments.read(key, found)?))
    }

    /// pi's `images` for a message from the draft `key`: none when there's no draft or it has none.
    pub(crate) fn images_for_pi(&self, key: &DraftKey) -> Result<Vec<serde_json::Value>> {
        match self.drafts.get(key) {
            Some(draft) => Ok(self.attachments.for_pi(key, &draft.images)?),
            None => Ok(Vec::new()),
        }
    }

    /// The key of `session`'s prompt box's draft, when it has one.
    pub(crate) fn session_box_key(&self, session: SessionKey) -> Option<DraftKey> {
        self.drafts.of_session(session).map(|d| d.key)
    }

    /// What `session`'s prompt box holds: its draft's text and images (pi's blocks), or nothing.
    pub(crate) fn session_box(&self, session: SessionKey) -> Result<crate::session::queue::BoxContent> {
        match self.drafts.of_session(session) {
            Some(draft) => Ok(crate::session::queue::BoxContent {
                text: draft.text.clone(),
                images: self.attachments.for_pi(&draft.key, &draft.images)?,
            }),
            None => Ok(crate::session::queue::BoxContent::default()),
        }
    }

    /// Replaces what `session`'s prompt box holds with `content` (a queued message opened for editing, or what the box
    /// had before it): the draft `key` takes its text and images, and every device's box follows. Empty, the draft goes.
    pub(crate) fn fill_session_box(
        &self,
        session: SessionKey,
        key: DraftKey,
        content: &crate::session::queue::BoxContent,
    ) -> Result<Option<Draft>> {
        if let Some(old) = self.drafts.of_session(session) {
            self.drop_draft(&old.key)?;
        }
        let at = crate::session::now_ms();
        let target = TargetRequest::Session { session };
        let mut kept = self
            .save_draft(
                key.clone(),
                target.clone(),
                content.text.clone(),
                at,
                super::Caller::Apps,
            )?
            .draft;
        for image in &content.images {
            let (Some(mime_type), Some(data)) = (
                image.get("mimeType").and_then(serde_json::Value::as_str),
                image.get("data").and_then(serde_json::Value::as_str),
            ) else {
                continue;
            };
            kept = Some(self.attach_image(
                key.clone(),
                &ImageId::fresh(),
                target.clone(),
                mime_type,
                data,
                at,
                super::Caller::Apps,
            )?);
        }
        Ok(kept)
    }

    /// Moves a submitted new-session draft to the session it created: its text is the first prompt until it's sent.
    pub(super) fn attach_draft(&self, draft: &Draft, session: SessionKey) -> Result<()> {
        let moved = Draft {
            target: DraftTarget::Session { session },
            ..draft.clone()
        };
        lock(&self.state).put_draft(&moved)?;
        lock(&self.drafts.0).insert(moved.key.clone(), moved);
        Ok(())
    }

    /// A new-session draft made by the daemon itself (`piton start` without a prompt), keyed by a fresh id.
    pub fn new_draft(&self, target: TargetRequest, text: String, caller: super::Caller) -> Result<Draft> {
        let key = DraftKey::parse(&format!("d{}", self.next_key())).ok_or_else(|| RouteError::State {
            message: "can't make a draft key".into(),
        })?;
        let saved = self.save_draft(key, target, text, crate::session::now_ms(), caller)?;
        saved.draft.ok_or_else(|| RouteError::WrongState {
            state: "draft",
            message: "a draft needs text or images".into(),
        })
    }
}
