//! Work relations, for every caller: a session's workflow tools (`agent/relations.rs`), the daemon's own worker and
//! session operations, the session widgets' reads and their live read's write-back, and the session list's groups. Each
//! operation runs in one transaction on the state database (`state/relations.rs`) and answers with what's stored. A
//! read that fails is logged and reads as nothing: what it feeds (a worker's base, the widgets, the list) carries on.

use std::path::Path;

use crate::{
    relations::{
        FoundPart, Kept, ParentRecord, Phase, PhaseRead, PullRequestFacts, PullRequestView, RelationError, Repository,
        SessionTrackerItem, Source, TrackerItem, TrackerItemId, TrackerItemStatus, TrackerItemView, WorkBase,
        WorkRecord, WorkerRow, WorkflowEntityFacts, WorkflowEntityRef, WorkflowEntitySummary, WorkflowEntityView,
        WorkflowState,
    },
    session::{
        SessionKey,
        context::{Checks, PullState},
        lock, now_ms,
    },
};

type Result<T> = std::result::Result<T, RelationError>;

impl super::Daemon {
    /// An entity started in `source` by `session`, which takes its item up.
    pub fn workflow_entity_started(
        &self,
        source: &Path,
        facts: &WorkflowEntityFacts,
        session: SessionKey,
    ) -> Result<WorkflowEntityView> {
        lock(&self.state).start_workflow_entity(source, facts, session, now_ms())
    }

    /// A recorded entity's facts changed.
    pub fn workflow_entity_changed(&self, source: &Path, facts: &WorkflowEntityFacts) -> Result<WorkflowEntityView> {
        lock(&self.state).change_workflow_entity(source, facts)
    }

    /// A started entity's workflow state, over the revision the tool read.
    pub fn workflow_entity_workflow(
        &self,
        source: &Path,
        directory: &Path,
        revision: u64,
        workflow: &WorkflowState,
    ) -> Result<WorkflowEntityView> {
        lock(&self.state).set_workflow(source, directory, revision, workflow)
    }

    /// A pull request the forge proved isn't the entity's.
    pub fn pull_request_forgotten(
        &self,
        source: &Path,
        directory: &Path,
        repository: &Repository,
        number: u64,
    ) -> Result<WorkflowEntityView> {
        lock(&self.state).forget_pull_request(source, directory, repository, number)
    }

    /// The source's started workflow entities.
    pub fn started_workflow_entities(&self, source: &Path) -> Result<Vec<WorkflowEntitySummary>> {
        lock(&self.state).started_workflow_entities(source)
    }

    pub fn plan_published(&self, source: &Path, directory: &Path, url: &str) -> Result<WorkflowEntityView> {
        lock(&self.state).publish_plan(source, directory, url)
    }

    pub fn children_planned(
        &self,
        source: &Path,
        parent: &TrackerItemId,
        children: &[TrackerItem],
    ) -> Result<WorkflowEntityView> {
        lock(&self.state).plan_children(source, parent, children)
    }

    pub fn pull_request_recorded(
        &self,
        source: &Path,
        directory: &Path,
        pull: &PullRequestFacts,
    ) -> Result<WorkflowEntityView> {
        lock(&self.state).record_pull_request(source, directory, pull, now_ms())
    }

    /// An item's Status as `source` knows it now.
    pub fn tracker_item_status(
        &self,
        item: &TrackerItemId,
        status: TrackerItemStatus,
        source: Source,
    ) -> Result<TrackerItemView> {
        lock(&self.state).set_tracker_item_status(item, kept(status, source))
    }

    /// An item's Phase (none: it shows none) as `source` knows it now.
    pub fn tracker_item_phase(
        &self,
        item: &TrackerItemId,
        phase: Option<Phase>,
        source: Source,
    ) -> Result<TrackerItemView> {
        lock(&self.state).set_tracker_item_phase(item, kept(phase, source))
    }

    /// A pull request's state as `source` knows it now.
    pub fn pull_request_state(
        &self,
        repository: &Repository,
        number: u64,
        state: PullState,
        source: Source,
    ) -> Result<PullRequestView> {
        lock(&self.state).set_pull_request_state(repository, number, kept(state, source))
    }

    pub fn workflow_entity_relations(&self, source: &Path, by: &WorkflowEntityRef) -> Result<WorkflowEntityView> {
        lock(&self.state).workflow_entity_relations(source, by)
    }

    /// What `item` starts from in `source`, for a new worker; none when the relations don't know.
    pub(super) fn work_base(&self, source: &Path, item: &TrackerItemId) -> Option<WorkBase> {
        logged(source, "work base", lock(&self.state).work_base(source, item))
    }

    /// What the relations say about `item` in `source`, for its session's widgets.
    pub(super) fn work(&self, source: &Path, item: &TrackerItemId) -> Option<WorkRecord> {
        logged(source, "work", lock(&self.state).work(source, item))
    }

    /// The items `session` took up, in order, with what its Work widget's History shows.
    pub(super) fn session_tracker_items(&self, source: &Path, session: SessionKey) -> Vec<SessionTrackerItem> {
        logged(
            source,
            "session items",
            lock(&self.state).session_tracker_items(source, session).map(Some),
        )
        .unwrap_or_default()
    }

    /// Every session's current item, for the session list.
    pub(super) fn current_tracker_items(&self) -> std::collections::BTreeMap<SessionKey, TrackerItem> {
        match lock(&self.state).current_tracker_items() {
            Ok(items) => items,
            Err(e) => {
                crate::log!("relations: can't read the sessions' current items: {e}");
                std::collections::BTreeMap::new()
            }
        }
    }

    /// An item with its kept Status and Phase.
    pub(super) fn kept_tracker_item(&self, item: &TrackerItemId) -> Option<TrackerItemView> {
        match lock(&self.state).tracker_item(item) {
            Ok(view) => view,
            Err(e) => {
                crate::log!("relations: can't read {item}: {e}");
                None
            }
        }
    }

    /// `source`'s Epics and parent Tasks with their children, for the session list's groups.
    pub(super) fn parents(&self, source: &Path) -> Vec<ParentRecord> {
        logged(source, "parents", lock(&self.state).parents(source).map(Some)).unwrap_or_default()
    }

    /// `source`'s recorded workers.
    pub(super) fn worker_rows(&self, source: &Path) -> Vec<WorkerRow> {
        match lock(&self.state).workers(source) {
            Ok(rows) => rows,
            Err(e) => {
                crate::log!("relations: can't read {}'s workers: {e}", source.display());
                Vec::new()
            }
        }
    }

    /// What a live read of the tracker found about `item`. A failed write is logged; the widgets show what's kept.
    /// Answers when the latest hold the read met ends (a tool's report too young to correct), for a read then.
    pub(super) fn tracker_item_read(
        &self,
        item: &TrackerItem,
        status: Option<TrackerItemStatus>,
        phase: PhaseRead,
        at: u64,
    ) -> Option<u64> {
        match lock(&self.state).read_tracker_item(item, status, phase, at) {
            Ok(held) => held,
            Err(e) => {
                crate::log!("relations: can't keep the read of {}: {e}", item.id);
                None
            }
        }
    }

    /// The part PRs a live read of the forge found for `item` in `source`: the ones the relations don't have become its
    /// Task's parts. A PR another entity records is left there and logged; a failed write is logged. Answers when the
    /// latest hold the read met ends.
    pub(super) fn parts_read(&self, source: &Path, item: &TrackerItemId, parts: &[FoundPart], at: u64) -> Option<u64> {
        match lock(&self.state).read_parts(source, item, parts, at) {
            Ok(read) => {
                for number in read.elsewhere {
                    crate::debug!("relations: {item}'s part PR #{number} is recorded for another entity");
                }
                read.held
            }
            Err(e) => {
                crate::log!("relations: can't keep the parts read of {item}: {e}");
                None
            }
        }
    }

    /// What a live read of the forge found about `repository`'s pull requests. Answers when the latest hold the read
    /// met ends.
    pub(super) fn pull_requests_read(
        &self,
        repository: &Repository,
        reads: impl IntoIterator<Item = (u64, PullState, Option<Checks>)>,
        at: u64,
    ) -> Option<u64> {
        match lock(&self.state).read_pull_requests(repository, reads, at) {
            Ok(held) => held,
            Err(e) => {
                crate::log!(
                    "relations: can't keep the read of {}'s pull requests: {e}",
                    repository.as_str()
                );
                None
            }
        }
    }

    /// A session's workflow tools recorded a relation in `source`: every watched session there reads its context
    /// again, and the session list (its groups) is sent again.
    pub fn relations_changed(self: &std::sync::Arc<Self>, source: &Path) {
        self.context_relations_changed(source);
        let _ = self.list_changed.send(());
    }

    /// A session was created for `item`: its first item.
    pub(super) fn session_took_up(&self, session: SessionKey, item: &TrackerItem) {
        if let Err(e) = lock(&self.state).take_up_tracker_item(session, item, now_ms()) {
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

fn logged<T>(source: &Path, what: &str, result: Result<Option<T>>) -> Option<T> {
    match result {
        Ok(value) => value,
        Err(e) => {
            crate::log!("relations: can't read {what} in {}: {e}", source.display());
            None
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
