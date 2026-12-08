//! Work relations, for every caller: a session's workflow tools (`agent/relations.rs`), the daemon's own worker and
//! session operations, and later the live read and the import. Each operation runs in one transaction on the state
//! database (`state/relations.rs`) and answers with what's stored.

use std::path::Path;

use crate::{
    relations::{
        EntityFacts, EntityRef, EntitySummary, EntityView, ItemId, ItemStatus, ItemView, Kept, Phase, PullFacts,
        PullView, RelationError, Repository, Source, TrackerItem, WorkerRow, WorkflowState,
    },
    session::{SessionKey, context::PullState, lock, now_ms},
};

type Result<T> = std::result::Result<T, RelationError>;

impl super::Daemon {
    /// An entity started in `source` by `session`, which takes its item up.
    pub fn entity_started(&self, source: &Path, facts: &EntityFacts, session: SessionKey) -> Result<EntityView> {
        lock(&self.state).start_entity(source, facts, session, now_ms())
    }

    /// A recorded entity's facts changed.
    pub fn entity_changed(&self, source: &Path, facts: &EntityFacts) -> Result<EntityView> {
        lock(&self.state).change_entity(source, facts)
    }

    /// A started entity's workflow state, over the revision the tool read.
    pub fn entity_workflow(
        &self,
        source: &Path,
        directory: &Path,
        revision: u64,
        workflow: &WorkflowState,
    ) -> Result<EntityView> {
        lock(&self.state).set_workflow(source, directory, revision, workflow)
    }

    /// A pull request the forge proved isn't the entity's.
    pub fn pull_forgotten(
        &self,
        source: &Path,
        directory: &Path,
        repository: &Repository,
        number: u64,
    ) -> Result<EntityView> {
        lock(&self.state).forget_pull(source, directory, repository, number)
    }

    /// The source's started entities.
    pub fn started_entities(&self, source: &Path) -> Result<Vec<EntitySummary>> {
        lock(&self.state).started_entities(source)
    }

    pub fn plan_published(&self, source: &Path, directory: &Path, url: &str) -> Result<EntityView> {
        lock(&self.state).publish_plan(source, directory, url)
    }

    pub fn children_planned(&self, source: &Path, parent: &ItemId, children: &[TrackerItem]) -> Result<EntityView> {
        lock(&self.state).plan_children(source, parent, children)
    }

    pub fn pull_recorded(&self, source: &Path, directory: &Path, pull: &PullFacts) -> Result<EntityView> {
        lock(&self.state).record_pull(source, directory, pull, now_ms())
    }

    /// An item's Status as `source` knows it now.
    pub fn item_status(&self, item: &ItemId, status: ItemStatus, source: Source) -> Result<ItemView> {
        lock(&self.state).set_item_status(item, kept(status, source))
    }

    /// An item's Phase (none: it shows none) as `source` knows it now.
    pub fn item_phase(&self, item: &ItemId, phase: Option<Phase>, source: Source) -> Result<ItemView> {
        lock(&self.state).set_item_phase(item, kept(phase, source))
    }

    /// A pull request's state as `source` knows it now.
    pub fn pull_state(
        &self,
        repository: &Repository,
        number: u64,
        state: PullState,
        source: Source,
    ) -> Result<PullView> {
        lock(&self.state).set_pull_state(repository, number, kept(state, source))
    }

    pub fn entity_relations(&self, source: &Path, by: &EntityRef) -> Result<EntityView> {
        lock(&self.state).entity_relations(source, by)
    }

    /// A session was created for `item`: its first item.
    pub(super) fn session_took_up(&self, session: SessionKey, item: &TrackerItem) {
        if let Err(e) = lock(&self.state).take_up_item(session, item, now_ms()) {
            crate::log!("session {session}: can't record its item {}: {e}", item.id);
        }
    }

    /// A worker was created: its row. A failed write is logged; the worker exists either way.
    pub(super) fn worker_created(&self, worker: &crate::project::WorkerInfo) {
        let row = WorkerRow {
            path: worker.path.clone(),
            source: worker.source.clone(),
            item: worker.item_id.clone(),
            base: worker.base.branch().to_string(),
            created_at: now_ms(),
        };
        if let Err(e) = lock(&self.state).put_worker(&row) {
            crate::log!("worker {}: can't record it: {e}", worker.path.display());
        }
    }

    /// A worker was deleted: its row goes. A failed write is logged; the worker is gone either way.
    pub(super) fn worker_deleted(&self, path: &Path) {
        if let Err(e) = lock(&self.state).delete_worker(path) {
            crate::log!("worker {}: can't forget it: {e}", path.display());
        }
    }
}

fn kept<T>(value: T, source: Source) -> Kept<T> {
    Kept {
        value,
        source,
        at: now_ms(),
    }
}
