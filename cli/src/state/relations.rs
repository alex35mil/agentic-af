//! Work relations in the state database (`crate::relations`): `tracker_items`, `workflow_entities`, `pull_requests`,
//! `state_changes`, and `session_tracker_items`. Each operation runs in one transaction and answers with what's stored; rows decode into the
//! relations' types here, and a value this binary doesn't know is a typed encoding error.
//!
//! A workflow entity is one row for its whole life, from planned to started, through kind, branch, parent, and directory
//! changes: updates keep its `id`, which its pull requests and children link to.

use std::path::{Path, PathBuf};

use rusqlite::{OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};

use super::{StateError, db::State, sqlite};
use crate::{
    relations::{
        Change, ChildRecord, ChildView, FoundPart, Keeping, Kept, OwnerView, ParentKind, ParentRecord, ParentView,
        Part, PartsRead, Phase, PhaseRead, PullRequestFacts, PullRequestView, RecordedPullRequest, RelationError,
        RelationRefusal, Repository, SessionTrackerItem, Source, TrackerItem, TrackerItemId, TrackerItemStatus,
        TrackerItemView, WorkBase, WorkRecord, WorkflowEntityFacts, WorkflowEntityKind, WorkflowEntityOwner,
        WorkflowEntityRef, WorkflowEntityShape, WorkflowEntityState, WorkflowEntitySummary, WorkflowEntityView,
        WorkflowState, keep, workflow_entity::BranchRelation,
    },
    session::{
        SessionKey,
        context::{Checks, PullState},
    },
};

type Result<T> = std::result::Result<T, RelationError>;

/// What a `state_changes` row is about.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Subject {
    TrackerItem { id: TrackerItemId },
    PullRequest { repository: Repository, number: u64 },
}

/// Which kind of change [`Tx::last_change_at`] looks for.
#[derive(Debug, Clone, Copy)]
enum ChangeKind {
    Status,
    PullState,
}

/// A pull request as the panel's readers take it.
fn recorded(pull: PullRequestView) -> RecordedPullRequest {
    RecordedPullRequest {
        repository: pull.repository,
        number: pull.number,
        url: pull.url,
        state: pull.state,
        checks: pull.checks,
    }
}

/// A `workflow_entities` row as stored.
#[derive(Debug, Clone)]
struct WorkflowEntityRow {
    id: i64,
    directory: Option<String>,
    tracker_item: Option<String>,
    title: Option<String>,
    parent: Option<i64>,
    shape: Option<String>,
    plan: Option<String>,
    workflow: Option<String>,
    revision: i64,
}

const WORKFLOW_ENTITY_COLUMNS: &str = "id, directory, tracker_item, title, parent, shape, plan, workflow, revision";

impl WorkflowEntityRow {
    fn read(row: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(WorkflowEntityRow {
            id: row.get(0)?,
            directory: row.get(1)?,
            tracker_item: row.get(2)?,
            title: row.get(3)?,
            parent: row.get(4)?,
            shape: row.get(5)?,
            plan: row.get(6)?,
            workflow: row.get(7)?,
            revision: row.get(8)?,
        })
    }
}

/// The connection's operations for one transaction, with the database's path for errors.
struct Tx<'a> {
    tx: Transaction<'a>,
    path: &'a Path,
}

fn encoding(path: &Path, reason: String) -> StateError {
    StateError::Encoding {
        path: path.to_path_buf(),
        reason,
    }
}

impl Tx<'_> {
    fn sql(&self, e: rusqlite::Error) -> RelationError {
        sqlite(self.path, e).into()
    }

    fn json<T: Serialize>(&self, value: &T) -> Result<String> {
        serde_json::to_string(value).map_err(|e| encoding(self.path, e.to_string()).into())
    }

    fn decode<T: for<'de> Deserialize<'de>>(&self, what: &str, text: &str) -> Result<T> {
        serde_json::from_str(text).map_err(|e| encoding(self.path, format!("{what}: {e}")).into())
    }

    fn tracker_item_id(&self, id: &str) -> Result<TrackerItemId> {
        TrackerItemId::parse(id).ok_or_else(|| encoding(self.path, format!("item ID {id:?}")).into())
    }

    fn repository(&self, name: String) -> Result<Repository> {
        Repository::try_from(name).map_err(|reason| encoding(self.path, reason).into())
    }

    fn commit(self) -> Result<()> {
        self.tx.commit().map_err(|e| sqlite(self.path, e).into())
    }

    /// Saves an item's facts as last seen; a mention without a URL keeps the one known.
    fn put_tracker_item(&self, item: &TrackerItem) -> Result<()> {
        self.tx
            .execute(
                "INSERT INTO tracker_items (id, reference, title, url) VALUES (?1, ?2, ?3, ?4) \
                 ON CONFLICT (id) DO UPDATE SET reference = ?2, title = ?3, url = COALESCE(?4, url)",
                params![item.id.to_string(), item.reference, item.title, item.url],
            )
            .map_err(|e| self.sql(e))?;
        Ok(())
    }

    fn workflow_entity_where(&self, filter: &str, values: impl rusqlite::Params) -> Result<Option<WorkflowEntityRow>> {
        self.tx
            .query_row(
                &format!("SELECT {WORKFLOW_ENTITY_COLUMNS} FROM workflow_entities WHERE {filter}"),
                values,
                WorkflowEntityRow::read,
            )
            .optional()
            .map_err(|e| self.sql(e))
    }

    fn workflow_entity_by_id(&self, id: i64) -> Result<WorkflowEntityRow> {
        self.workflow_entity_where("id = ?1", params![id])?
            .ok_or_else(|| encoding(self.path, format!("entity {id} is missing")).into())
    }

    fn workflow_entity_by_directory(&self, source: &Path, directory: &Path) -> Result<Option<WorkflowEntityRow>> {
        self.workflow_entity_where(
            "source = ?1 AND directory = ?2",
            params![source.to_string_lossy(), directory.to_string_lossy()],
        )
    }

    fn workflow_entity_by_tracker_item(
        &self,
        source: &Path,
        item: &TrackerItemId,
    ) -> Result<Option<WorkflowEntityRow>> {
        self.workflow_entity_where(
            "source = ?1 AND tracker_item = ?2",
            params![source.to_string_lossy(), item.to_string()],
        )
    }

    fn workflow_entity(&self, source: &Path, by: &WorkflowEntityRef) -> Result<WorkflowEntityRow> {
        match by {
            WorkflowEntityRef::Directory { directory } => self.workflow_entity_by_directory(source, directory),
            WorkflowEntityRef::TrackerItem { item } => self.workflow_entity_by_tracker_item(source, item),
        }?
        .ok_or_else(|| RelationRefusal::UnknownWorkflowEntity.into())
    }

    fn shape(&self, row: &WorkflowEntityRow) -> Result<Option<WorkflowEntityShape>> {
        row.shape
            .as_deref()
            .map(|shape| self.decode::<WorkflowEntityShape>("entity shape", shape))
            .transpose()
    }

    fn kind(&self, row: &WorkflowEntityRow) -> Result<Option<WorkflowEntityKind>> {
        Ok(self.shape(row)?.map(|shape| shape.kind()))
    }

    /// An entity's children, planned and started, in plan order (unplanned ones last, by when they were recorded).
    fn children(&self, parent: i64) -> Result<Vec<WorkflowEntityRow>> {
        let mut statement = self
            .tx
            .prepare(&format!(
                "SELECT {WORKFLOW_ENTITY_COLUMNS} FROM workflow_entities WHERE parent = ?1 ORDER BY position IS NULL, position, id"
            ))
            .map_err(|e| self.sql(e))?;
        statement
            .query_map(params![parent], WorkflowEntityRow::read)
            .and_then(Iterator::collect)
            .map_err(|e| self.sql(e))
    }

    /// Keeps `new` in an item's `column` (`status`, `phase`) when [`keep`] says so, logging a change. Answers when a
    /// held read's hold ends, for a read then to decide.
    fn keep_tracker_item<T>(
        &self,
        item: &TrackerItemId,
        column: &str,
        new: Kept<T>,
        change: impl FnOnce(T) -> Change,
    ) -> Result<Option<u64>>
    where
        T: PartialEq + Clone + Serialize + for<'de> Deserialize<'de>,
    {
        let id = item.to_string();
        let kept: Option<Option<String>> = self
            .tx
            .query_row(
                &format!("SELECT {column} FROM tracker_items WHERE id = ?1"),
                params![id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        let Some(kept) = kept else {
            return Err(RelationRefusal::UnknownTrackerItem { item: item.clone() }.into());
        };
        let kept: Option<Kept<T>> = kept.map(|k| self.decode(column, &k)).transpose()?;
        let write = |value: &Kept<T>| -> Result<()> {
            self.tx
                .execute(
                    &format!("UPDATE tracker_items SET {column} = ?2 WHERE id = ?1"),
                    params![id, self.json(value)?],
                )
                .map_err(|e| self.sql(e))?;
            Ok(())
        };
        match keep(kept.as_ref(), new) {
            Keeping::Changed(new) => {
                write(&new)?;
                self.log(
                    &Subject::TrackerItem { id: item.clone() },
                    &change(new.value),
                    new.source,
                    new.at,
                )?;
                Ok(None)
            }
            Keeping::Confirmed(new) => write(&new).map(|()| None),
            Keeping::Unchanged => Ok(None),
            Keeping::Held { until } => Ok(Some(until)),
        }
    }

    /// Keeps `new` in a pull request's `column` (`state`, `checks`) when [`keep`] says so, logging a change. Answers
    /// the entity whose PR it is, and when a held read's hold ends.
    fn keep_pull_request<T>(
        &self,
        repository: &Repository,
        number: u64,
        column: &str,
        new: Kept<T>,
        change: impl FnOnce(T) -> Change,
    ) -> Result<(i64, Option<u64>)>
    where
        T: PartialEq + Clone + Serialize + for<'de> Deserialize<'de>,
    {
        let row: Option<(i64, Option<String>)> = self
            .tx
            .query_row(
                &format!("SELECT workflow_entity, {column} FROM pull_requests WHERE repository = ?1 AND number = ?2"),
                params![repository.as_str(), number as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        let Some((entity, kept)) = row else {
            return Err(RelationRefusal::UnknownPullRequest {
                repository: repository.clone(),
                number,
            }
            .into());
        };
        let kept: Option<Kept<T>> = kept.map(|k| self.decode(column, &k)).transpose()?;
        let write = |value: &Kept<T>| -> Result<()> {
            self.tx
                .execute(
                    &format!("UPDATE pull_requests SET {column} = ?3 WHERE repository = ?1 AND number = ?2"),
                    params![repository.as_str(), number as i64, self.json(value)?],
                )
                .map_err(|e| self.sql(e))?;
            Ok(())
        };
        let subject = Subject::PullRequest {
            repository: repository.clone(),
            number,
        };
        let held = match keep(kept.as_ref(), new) {
            Keeping::Changed(new) => {
                write(&new)?;
                self.log(&subject, &change(new.value), new.source, new.at)?;
                None
            }
            Keeping::Confirmed(new) => {
                write(&new)?;
                None
            }
            Keeping::Unchanged => None,
            Keeping::Held { until } => Some(until),
        };
        Ok((entity, held))
    }

    /// The entity `facts` names: the one at its directory or for its item. Refused when they're two.
    fn matching(&self, source: &Path, facts: &WorkflowEntityFacts) -> Result<Option<WorkflowEntityRow>> {
        let by_directory = self.workflow_entity_by_directory(source, &facts.directory)?;
        let by_item = match &facts.owner {
            WorkflowEntityOwner::Tracked { item } => self.workflow_entity_by_tracker_item(source, &item.id)?,
            WorkflowEntityOwner::Local { .. } => None,
        };
        match (by_directory, by_item) {
            (Some(a), Some(b)) if a.id != b.id => match &facts.owner {
                WorkflowEntityOwner::Tracked { item } => Err(RelationRefusal::WorkflowEntityConflict {
                    directory: facts.directory.clone(),
                    item: item.id.clone(),
                }
                .into()),
                WorkflowEntityOwner::Local { .. } => Err(RelationRefusal::UnknownWorkflowEntity.into()),
            },
            (_, Some(row)) | (Some(row), None) => Ok(Some(row)),
            (None, None) => Ok(None),
        }
    }

    /// The started Epic or parent Task for `item` in `source`.
    fn parent(&self, source: &Path, item: &TrackerItemId) -> Result<WorkflowEntityRow> {
        let row = self
            .workflow_entity_by_tracker_item(source, item)?
            .ok_or_else(|| RelationRefusal::UnknownParent { item: item.clone() })?;
        match self.kind(&row)? {
            Some(WorkflowEntityKind::Epic | WorkflowEntityKind::ParentTask) => Ok(row),
            Some(WorkflowEntityKind::Task) | None => {
                Err(RelationRefusal::ParentIsNotAParent { item: item.clone() }.into())
            }
        }
    }

    /// Refuses a write whose revision isn't the one stored: a started entity's writes name the revision they read, and
    /// a new or planned one's name none.
    fn check_revision(existing: Option<&WorkflowEntityRow>, revision: Option<u64>) -> Result<()> {
        let stored = existing
            .filter(|row| row.shape.is_some())
            .map(|row| row.revision as u64);
        match (stored, revision) {
            (None, None) => Ok(()),
            (Some(stored), Some(read)) if stored == read => Ok(()),
            (stored @ Some(_), Some(_) | None) | (stored @ None, Some(_)) => {
                Err(RelationRefusal::StaleState { revision: stored }.into())
            }
        }
    }

    /// Writes a started entity's facts and workflow state: a new row, or `existing` updated in place (its `id` kept),
    /// with the revision bumped. The parent and the revision are checked by the caller.
    fn write_started(
        &self,
        source: &Path,
        existing: Option<&WorkflowEntityRow>,
        facts: &WorkflowEntityFacts,
        parent: Option<i64>,
    ) -> Result<i64> {
        let (item, title) = match &facts.owner {
            WorkflowEntityOwner::Tracked { item } => {
                self.put_tracker_item(item)?;
                (Some(item.id.to_string()), None)
            }
            WorkflowEntityOwner::Local { title } => match facts.shape {
                WorkflowEntityShape::Task { .. } => (None, Some(title.clone())),
                WorkflowEntityShape::Epic { .. } | WorkflowEntityShape::ParentTask { .. } => {
                    return Err(RelationRefusal::LocalNotTask.into());
                }
            },
        };
        let shape = self.json(&facts.shape)?;
        let workflow = self.json(&facts.workflow)?;
        let directory = facts.directory.to_string_lossy();
        match existing {
            Some(row) => {
                self.tx
                    .execute(
                        "UPDATE workflow_entities SET directory = ?2, tracker_item = ?3, title = ?4, parent = ?5, shape = ?6, \
                         workflow = ?7, revision = revision + 1 WHERE id = ?1",
                        params![row.id, directory, item, title, parent, shape, workflow],
                    )
                    .map_err(|e| self.sql(e))?;
                Ok(row.id)
            }
            None => {
                self.tx
                    .execute(
                        "INSERT INTO workflow_entities (source, directory, tracker_item, title, parent, shape, workflow, revision) \
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1)",
                        params![
                            source.to_string_lossy(),
                            directory,
                            item,
                            title,
                            parent,
                            shape,
                            workflow
                        ],
                    )
                    .map_err(|e| self.sql(e))?;
                Ok(self.tx.last_insert_rowid())
            }
        }
    }

    /// `session` takes `item` up: appended to its items unless it's already the latest.
    fn take_up(&self, session: SessionKey, item: &TrackerItemId, at: u64) -> Result<()> {
        let latest: Option<(i64, String)> = self
            .tx
            .query_row(
                "SELECT position, tracker_item FROM session_tracker_items WHERE session = ?1 ORDER BY position DESC LIMIT 1",
                params![session as i64],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        let position = match latest {
            Some((_, latest)) if latest == item.to_string() => return Ok(()),
            Some((position, _)) => position + 1,
            None => 0,
        };
        self.tx
            .execute(
                "INSERT INTO session_tracker_items (session, position, tracker_item, taken_at) VALUES (?1, ?2, ?3, ?4)",
                params![session as i64, position, item.to_string(), at as i64],
            )
            .map_err(|e| self.sql(e))?;
        Ok(())
    }

    /// An entity's latest recorded pull request.
    fn latest_pull_request(&self, entity: i64) -> Result<Option<RecordedPullRequest>> {
        Ok(self.pull_request_views(entity)?.pop().map(recorded))
    }

    /// When `subject`'s `kind` of value last changed (Unix ms), from the change log.
    fn last_change_at(&self, subject: &Subject, kind: ChangeKind) -> Result<Option<u64>> {
        let kind = match kind {
            ChangeKind::Status => "status",
            ChangeKind::PullState => "pull_state",
        };
        let at: Option<i64> = self
            .tx
            .query_row(
                "SELECT at FROM state_changes WHERE subject = ?1 AND json_extract(change, '$.kind') = ?2 \
                 ORDER BY id DESC LIMIT 1",
                params![self.json(subject)?, kind],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        Ok(at.map(|at| at as u64))
    }

    fn log(&self, subject: &Subject, change: &Change, source: Source, at: u64) -> Result<()> {
        self.tx
            .execute(
                "INSERT INTO state_changes (subject, change, source, at) VALUES (?1, ?2, ?3, ?4)",
                params![self.json(subject)?, self.json(change)?, self.json(&source)?, at as i64],
            )
            .map_err(|e| self.sql(e))?;
        Ok(())
    }

    fn tracker_item_view(&self, id: &str) -> Result<TrackerItemView> {
        type ItemRow = (Option<String>, String, Option<String>, Option<String>, Option<String>);
        let row: Option<ItemRow> = self
            .tx
            .query_row(
                "SELECT reference, title, url, status, phase FROM tracker_items WHERE id = ?1",
                params![id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        let item_id = self.tracker_item_id(id)?;
        let Some((reference, title, url, status, phase)) = row else {
            return Err(RelationRefusal::UnknownTrackerItem { item: item_id }.into());
        };
        Ok(TrackerItemView {
            item: TrackerItem {
                id: item_id,
                reference,
                title,
                url,
            },
            status: status.map(|s| self.decode("item status", &s)).transpose()?,
            phase: phase.map(|p| self.decode("item phase", &p)).transpose()?,
        })
    }

    fn pull_request_views(&self, entity: i64) -> Result<Vec<PullRequestView>> {
        let mut statement = self
            .tx
            .prepare(
                "SELECT repository, number, url, head, target, part, part_title, state, checks FROM pull_requests \
                 WHERE workflow_entity = ?1 ORDER BY recorded_at, rowid",
            )
            .map_err(|e| self.sql(e))?;
        type PullRow = (
            String,
            i64,
            String,
            String,
            String,
            Option<i64>,
            Option<String>,
            Option<String>,
            Option<String>,
        );
        let rows: Vec<PullRow> = statement
            .query_map(params![entity], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                    row.get(6)?,
                    row.get(7)?,
                    row.get(8)?,
                ))
            })
            .and_then(Iterator::collect)
            .map_err(|e| self.sql(e))?;
        rows.into_iter()
            .map(
                |(repository, number, url, head, target, part, part_title, state, checks)| {
                    Ok(PullRequestView {
                        repository: self.repository(repository)?,
                        number: number as u64,
                        url,
                        head,
                        target,
                        part: match (part, part_title) {
                            (Some(order), Some(title)) => Some(Part {
                                order: order as u64,
                                title,
                            }),
                            (None, None) => None,
                            (Some(_), None) | (None, Some(_)) => {
                                return Err(
                                    encoding(self.path, "a pull request's part without its title".into()).into()
                                );
                            }
                        },
                        state: state.map(|s| self.decode("pull state", &s)).transpose()?,
                        checks: checks.map(|c| self.decode("pull checks", &c)).transpose()?,
                    })
                },
            )
            .collect()
    }

    fn view(&self, row: &WorkflowEntityRow) -> Result<WorkflowEntityView> {
        let state = match (&row.directory, &row.shape, &row.workflow) {
            (Some(directory), Some(shape), Some(workflow)) => WorkflowEntityState::Started {
                directory: PathBuf::from(directory),
                shape: self.decode("entity shape", shape)?,
                workflow: self.decode("entity workflow state", workflow)?,
                revision: row.revision as u64,
            },
            (None, None, None) => WorkflowEntityState::Planned,
            (Some(_), _, _) | (None, Some(_), _) | (None, None, Some(_)) => {
                return Err(encoding(self.path, format!("entity {} is half started", row.id)).into());
            }
        };
        let owner = match (&row.tracker_item, &row.title) {
            (Some(item), None) => OwnerView::Tracked {
                item: self.tracker_item_view(item)?,
            },
            (None, Some(title)) => OwnerView::Local { title: title.clone() },
            (Some(_), Some(_)) | (None, None) => {
                return Err(encoding(self.path, format!("entity {} has no single owner", row.id)).into());
            }
        };
        let parent = match row.parent {
            Some(parent) => {
                let parent = self.workflow_entity_by_id(parent)?;
                let item = parent
                    .tracker_item
                    .as_deref()
                    .ok_or_else(|| encoding(self.path, format!("parent entity {} has no item", parent.id)))?;
                Some(ParentView {
                    kind: self
                        .kind(&parent)?
                        .ok_or_else(|| encoding(self.path, format!("parent entity {} isn't started", parent.id)))?,
                    reference: self.tracker_item_view(item)?.item.reference,
                    item: self.tracker_item_id(item)?,
                    directory: parent.directory.map(PathBuf::from),
                })
            }
            None => None,
        };
        let children = self
            .children(row.id)?
            .into_iter()
            .filter_map(|child| child.tracker_item.clone().map(|item| (item, child.directory)))
            .map(|(item, directory)| {
                Ok(ChildView {
                    item: self.tracker_item_view(&item)?,
                    directory: directory.map(PathBuf::from),
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let sessions = match &row.tracker_item {
            Some(item) => {
                let mut statement = self
                    .tx
                    .prepare(
                        "SELECT session FROM session_tracker_items WHERE tracker_item = ?1 GROUP BY session \
                         ORDER BY MIN(taken_at), session",
                    )
                    .map_err(|e| self.sql(e))?;
                statement
                    .query_map(params![item], |r| r.get::<_, i64>(0))
                    .and_then(Iterator::collect::<rusqlite::Result<Vec<i64>>>)
                    .map_err(|e| self.sql(e))?
                    .into_iter()
                    .map(|key| key as SessionKey)
                    .collect()
            }
            None => Vec::new(),
        };
        Ok(WorkflowEntityView {
            state,
            owner,
            plan: row.plan.clone(),
            parent,
            children,
            pull_requests: self.pull_request_views(row.id)?,
            sessions,
        })
    }
}

impl State {
    fn transaction(&self) -> std::result::Result<Tx<'_>, StateError> {
        let tx = self
            .conn()
            .unchecked_transaction()
            .map_err(|e| sqlite(self.path(), e))?;
        Ok(Tx { tx, path: self.path() })
    }

    /// Records a started entity in `source` and has `session` take its item up. A planned child of its parent becomes
    /// started; an entity already at its directory or for its item is updated in place, under the same parent.
    pub fn start_workflow_entity(
        &self,
        source: &Path,
        facts: &WorkflowEntityFacts,
        session: SessionKey,
        at: u64,
    ) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let existing = tx.matching(source, facts)?;
        Tx::check_revision(existing.as_ref(), facts.revision)?;
        let parent = facts.parent.as_ref().map(|item| tx.parent(source, item)).transpose()?;
        if let (Some(row), WorkflowEntityOwner::Tracked { item }) = (&existing, &facts.owner)
            && row.parent != parent.as_ref().map(|p| p.id)
        {
            return Err(RelationRefusal::TrackerItemElsewhere { item: item.id.clone() }.into());
        }
        let id = tx.write_started(source, existing.as_ref(), facts, parent.as_ref().map(|p| p.id))?;
        if let WorkflowEntityOwner::Tracked { item } = &facts.owner {
            tx.take_up(session, &item.id, at)?;
        }
        let view = tx.view(&tx.workflow_entity_by_id(id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// Updates a recorded entity's facts in place (found by item, else by directory): its branch, its kind, its parent,
    /// its directory.
    pub fn change_workflow_entity(&self, source: &Path, facts: &WorkflowEntityFacts) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let existing = match &facts.from {
            // A move that replaces its item too: the entity is the one at its current directory, and its new
            // directory and item must be no other entity's.
            Some(from) => {
                let row = tx
                    .workflow_entity_by_directory(source, from)?
                    .ok_or(RelationRefusal::UnknownWorkflowEntity)?;
                match tx.matching(source, facts)? {
                    Some(other) if other.id != row.id => {
                        return Err(RelationRefusal::WorkflowEntityConflict {
                            directory: facts.directory.clone(),
                            item: match &facts.owner {
                                WorkflowEntityOwner::Tracked { item } => item.id.clone(),
                                WorkflowEntityOwner::Local { .. } => {
                                    return Err(RelationRefusal::UnknownWorkflowEntity.into());
                                }
                            },
                        }
                        .into());
                    }
                    Some(_) | None => row,
                }
            }
            None => tx
                .matching(source, facts)?
                .ok_or(RelationRefusal::UnknownWorkflowEntity)?,
        };
        if existing.shape.is_none() {
            return Err(RelationRefusal::UnknownWorkflowEntity.into());
        }
        Tx::check_revision(Some(&existing), facts.revision)?;
        let parent = facts.parent.as_ref().map(|item| tx.parent(source, item)).transpose()?;
        if let (Some(parent), Some(item)) = (&parent, &facts.parent)
            && parent.id == existing.id
        {
            return Err(RelationRefusal::ParentIsNotAParent { item: item.clone() }.into());
        }
        let id = tx.write_started(source, Some(&existing), facts, parent.as_ref().map(|p| p.id))?;
        // A new item for the same work (a Linear Task's issue replaced by its Epic's Project): the sessions that took
        // the old one up worked on this entity, so they follow it.
        if let (Some(old), WorkflowEntityOwner::Tracked { item }) = (&existing.tracker_item, &facts.owner)
            && *old != item.id.to_string()
        {
            tx.tx
                .execute(
                    "UPDATE session_tracker_items SET tracker_item = ?2 WHERE tracker_item = ?1",
                    params![old, item.id.to_string()],
                )
                .map_err(|e| tx.sql(e))?;
        }
        let view = tx.view(&tx.workflow_entity_by_id(id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// Replaces a started entity's workflow state when `revision` is the stored one, and bumps it.
    pub fn set_workflow(
        &self,
        source: &Path,
        directory: &Path,
        revision: u64,
        workflow: &WorkflowState,
    ) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let row = tx
            .workflow_entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownWorkflowEntity)?;
        Tx::check_revision(Some(&row), Some(revision))?;
        tx.tx
            .execute(
                "UPDATE workflow_entities SET workflow = ?2, revision = revision + 1 WHERE id = ?1",
                params![row.id, tx.json(workflow)?],
            )
            .map_err(|e| tx.sql(e))?;
        let view = tx.view(&tx.workflow_entity_by_id(row.id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// Forgets one of the entity's pull requests (the forge proved it isn't the entity's): its row and kept state go;
    /// the change log stays.
    pub fn forget_pull_request(
        &self,
        source: &Path,
        directory: &Path,
        repository: &Repository,
        number: u64,
    ) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let row = tx
            .workflow_entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownWorkflowEntity)?;
        let removed = tx
            .tx
            .execute(
                "DELETE FROM pull_requests WHERE repository = ?1 AND number = ?2 AND workflow_entity = ?3",
                params![repository.as_str(), number as i64, row.id],
            )
            .map_err(|e| tx.sql(e))?;
        if removed == 0 {
            return Err(RelationRefusal::UnknownPullRequest {
                repository: repository.clone(),
                number,
            }
            .into());
        }
        let view = tx.view(&row)?;
        tx.commit()?;
        Ok(view)
    }

    /// The source's started workflow entities, by directory.
    pub fn started_workflow_entities(&self, source: &Path) -> Result<Vec<WorkflowEntitySummary>> {
        let tx = self.transaction()?;
        let rows: Vec<WorkflowEntityRow> = {
            let mut statement = tx
                .tx
                .prepare(&format!(
                    "SELECT {WORKFLOW_ENTITY_COLUMNS} FROM workflow_entities WHERE source = ?1 AND shape IS NOT NULL ORDER BY directory"
                ))
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![source.to_string_lossy()], WorkflowEntityRow::read)
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        rows.iter()
            .map(|row| {
                let half = || encoding(self.path(), format!("entity {} is half started", row.id));
                Ok(WorkflowEntitySummary {
                    directory: row.directory.clone().map(PathBuf::from).ok_or_else(half)?,
                    shape: tx.decode("entity shape", row.shape.as_deref().ok_or_else(half)?)?,
                    item: row
                        .tracker_item
                        .as_deref()
                        .map(|item| tx.tracker_item_id(item))
                        .transpose()?,
                    reference: match row.tracker_item.as_deref() {
                        Some(item) => tx.tracker_item_view(item)?.item.reference,
                        None => None,
                    },
                })
            })
            .collect()
    }

    /// Sets the entity's published plan page.
    pub fn publish_plan(&self, source: &Path, directory: &Path, url: &str) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let row = tx
            .workflow_entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownWorkflowEntity)?;
        tx.tx
            .execute(
                "UPDATE workflow_entities SET plan = ?2 WHERE id = ?1",
                params![row.id, url],
            )
            .map_err(|e| tx.sql(e))?;
        let view = tx.view(&tx.workflow_entity_by_id(row.id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// The parent's planned children, in plan order: new ones are recorded as planned, every one gets its position, and
    /// a started child keeps its state. Every child planned before must still be listed.
    pub fn plan_children(
        &self,
        source: &Path,
        parent: &TrackerItemId,
        children: &[TrackerItem],
    ) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let parent_row = tx.parent(source, parent)?;
        let planned: Vec<String> = {
            let mut statement = tx
                .tx
                .prepare("SELECT tracker_item FROM workflow_entities WHERE parent = ?1 AND position IS NOT NULL AND tracker_item IS NOT NULL")
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![parent_row.id], |r| r.get(0))
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        for item in planned {
            if !children.iter().any(|child| child.id.to_string() == item) {
                return Err(RelationRefusal::ChildMissing {
                    item: tx.tracker_item_id(&item)?,
                }
                .into());
            }
        }
        for (position, child) in children.iter().enumerate() {
            tx.put_tracker_item(child)?;
            match tx.workflow_entity_by_tracker_item(source, &child.id)? {
                Some(row) if row.parent == Some(parent_row.id) => {
                    tx.tx
                        .execute(
                            "UPDATE workflow_entities SET position = ?2 WHERE id = ?1",
                            params![row.id, position as i64],
                        )
                        .map_err(|e| tx.sql(e))?;
                }
                Some(_) => return Err(RelationRefusal::TrackerItemElsewhere { item: child.id.clone() }.into()),
                None => {
                    tx.tx
                        .execute(
                            "INSERT INTO workflow_entities (source, tracker_item, parent, position) VALUES (?1, ?2, ?3, ?4)",
                            params![
                                source.to_string_lossy(),
                                child.id.to_string(),
                                parent_row.id,
                                position as i64
                            ],
                        )
                        .map_err(|e| tx.sql(e))?;
                }
            }
        }
        let view = tx.view(&parent_row)?;
        tx.commit()?;
        Ok(view)
    }

    /// Records a pull request the entity at `directory` opened: a part's gets the next part order. The same pull request
    /// again changes nothing.
    pub fn record_pull_request(
        &self,
        source: &Path,
        directory: &Path,
        pull: &PullRequestFacts,
        at: u64,
    ) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let row = tx
            .workflow_entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownWorkflowEntity)?;
        let owner: Option<i64> = tx
            .tx
            .query_row(
                "SELECT workflow_entity FROM pull_requests WHERE repository = ?1 AND number = ?2",
                params![pull.repository.as_str(), pull.number as i64],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| tx.sql(e))?;
        match owner {
            Some(owner) if owner == row.id => {}
            Some(_) => {
                return Err(RelationRefusal::PullRequestElsewhere {
                    repository: pull.repository.clone(),
                    number: pull.number,
                }
                .into());
            }
            None => {
                let part = match (&pull.part, tx.kind(&row)?) {
                    (None, _) => None,
                    (Some(title), Some(WorkflowEntityKind::Task)) => {
                        let last: Option<i64> = tx
                            .tx
                            .query_row(
                                "SELECT MAX(part) FROM pull_requests WHERE workflow_entity = ?1",
                                params![row.id],
                                |r| r.get(0),
                            )
                            .map_err(|e| tx.sql(e))?;
                        Some((last.unwrap_or(0) + 1, title.clone()))
                    }
                    (Some(_), Some(WorkflowEntityKind::Epic | WorkflowEntityKind::ParentTask) | None) => {
                        return Err(RelationRefusal::NotAPartTask.into());
                    }
                };
                tx.tx
                    .execute(
                        "INSERT INTO pull_requests (repository, number, workflow_entity, url, head, target, part, part_title, recorded_at) \
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                        params![
                            pull.repository.as_str(),
                            pull.number as i64,
                            row.id,
                            pull.url,
                            pull.head,
                            pull.target,
                            part.as_ref().map(|(order, _)| *order),
                            part.as_ref().map(|(_, title)| title.clone()),
                            at as i64
                        ],
                    )
                    .map_err(|e| tx.sql(e))?;
            }
        }
        let view = tx.view(&row)?;
        tx.commit()?;
        Ok(view)
    }

    /// Keeps an item's Status, logged when it changed.
    pub fn set_tracker_item_status(
        &self,
        item: &TrackerItemId,
        status: Kept<TrackerItemStatus>,
    ) -> Result<TrackerItemView> {
        let tx = self.transaction()?;
        tx.keep_tracker_item(item, "status", status, |status| Change::Status { status })?;
        let view = tx.tracker_item_view(&item.to_string())?;
        tx.commit()?;
        Ok(view)
    }

    /// Keeps an item's Phase (none: it shows none), logged when it changed.
    pub fn set_tracker_item_phase(&self, item: &TrackerItemId, phase: Kept<Option<Phase>>) -> Result<TrackerItemView> {
        let tx = self.transaction()?;
        tx.keep_tracker_item(item, "phase", phase, |phase| Change::Phase { phase })?;
        let view = tx.tracker_item_view(&item.to_string())?;
        tx.commit()?;
        Ok(view)
    }

    /// Keeps a pull request's state, logged when it changed.
    pub fn set_pull_request_state(
        &self,
        repository: &Repository,
        number: u64,
        state: Kept<PullState>,
    ) -> Result<PullRequestView> {
        let tx = self.transaction()?;
        let (entity, _) =
            tx.keep_pull_request(repository, number, "state", state, |state| Change::PullState { state })?;
        let view = tx
            .pull_request_views(entity)?
            .into_iter()
            .find(|p| &p.repository == repository && p.number == number)
            .ok_or_else(|| encoding(self.path(), "a kept pull request is missing".into()))?;
        tx.commit()?;
        Ok(view)
    }

    /// What a live read of the tracker found about `item` at `at`: its facts as last seen (the read's URL), its Status
    /// when the tracker has one, and its Phase when it was read. Kept as `Source::Read`, logged when it changed. Answers
    /// when the latest hold it met ends (a tool's report it differed from, too young to correct), for a read then.
    pub fn read_tracker_item(
        &self,
        item: &TrackerItem,
        status: Option<TrackerItemStatus>,
        phase: PhaseRead,
        at: u64,
    ) -> Result<Option<u64>> {
        let tx = self.transaction()?;
        tx.put_tracker_item(item)?;
        let kept = |value| Kept {
            value,
            source: Source::Read,
            at,
        };
        let mut held = None;
        if let Some(status) = status {
            held =
                held.max(tx.keep_tracker_item(&item.id, "status", kept(status), |status| Change::Status { status })?);
        }
        match phase {
            PhaseRead::Read(phase) => {
                let new = Kept {
                    value: phase,
                    source: Source::Read,
                    at,
                };
                held = held.max(tx.keep_tracker_item(&item.id, "phase", new, |phase| Change::Phase { phase })?);
            }
            PhaseRead::Unread => {}
        }
        tx.commit()?;
        Ok(held)
    }

    /// The part PRs a live read found for `item` in `source` at `at`, in the order they shipped: each one the relations
    /// don't record becomes the next part of the item's Task (started or planned), and each one's state and checks are
    /// kept as `Source::Read`. An Epic's or a parent Task's item, or one no entity is, records nothing. Answers the PRs
    /// recorded for another entity, which are left as they are, and when the latest hold it met ends.
    pub fn read_parts(&self, source: &Path, item: &TrackerItemId, parts: &[FoundPart], at: u64) -> Result<PartsRead> {
        let tx = self.transaction()?;
        let Some(row) = tx.workflow_entity_by_tracker_item(source, item)? else {
            return Ok(PartsRead::default());
        };
        match tx.kind(&row)? {
            Some(WorkflowEntityKind::Task) => {}
            // A planned child is a Task until it starts.
            None if row.parent.is_some() => {}
            Some(WorkflowEntityKind::Epic | WorkflowEntityKind::ParentTask) | None => return Ok(PartsRead::default()),
        }
        let mut elsewhere = Vec::new();
        let mut held = None;
        for part in parts {
            let owner: Option<i64> = tx
                .tx
                .query_row(
                    "SELECT workflow_entity FROM pull_requests WHERE repository = ?1 AND number = ?2",
                    params![part.repository.as_str(), part.number as i64],
                    |r| r.get(0),
                )
                .optional()
                .map_err(|e| tx.sql(e))?;
            match owner {
                Some(owner) if owner == row.id => {}
                Some(_) => {
                    elsewhere.push(part.number);
                    continue;
                }
                None => {
                    let last: Option<i64> = tx
                        .tx
                        .query_row(
                            "SELECT MAX(part) FROM pull_requests WHERE workflow_entity = ?1",
                            params![row.id],
                            |r| r.get(0),
                        )
                        .map_err(|e| tx.sql(e))?;
                    tx.tx
                        .execute(
                            "INSERT INTO pull_requests (repository, number, workflow_entity, url, head, target, part, part_title, \
                             recorded_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                            params![
                                part.repository.as_str(),
                                part.number as i64,
                                row.id,
                                part.url,
                                part.head,
                                part.target,
                                last.unwrap_or(0) + 1,
                                part.title,
                                at as i64
                            ],
                        )
                        .map_err(|e| tx.sql(e))?;
                }
            }
            let kept = |value| Kept {
                value,
                source: Source::Read,
                at,
            };
            let (_, state) =
                tx.keep_pull_request(&part.repository, part.number, "state", kept(part.state), |state| {
                    Change::PullState { state }
                })?;
            let checks = Kept {
                value: part.checks,
                source: Source::Read,
                at,
            };
            let (_, checks) = tx.keep_pull_request(&part.repository, part.number, "checks", checks, |checks| {
                Change::Checks { checks }
            })?;
            held = held.max(state).max(checks);
        }
        tx.commit()?;
        Ok(PartsRead { elsewhere, held })
    }

    /// What a live read of the forge found about `repository`'s pull requests at `at`: each one's state and checks, kept
    /// as `Source::Read` for the ones the relations record. Others are skipped. Answers when the latest hold it met ends.
    pub fn read_pull_requests(
        &self,
        repository: &Repository,
        reads: impl IntoIterator<Item = (u64, PullState, Option<Checks>)>,
        at: u64,
    ) -> Result<Option<u64>> {
        let tx = self.transaction()?;
        let mut held = None;
        for (number, state, checks) in reads {
            let kept = |value| Kept {
                value,
                source: Source::Read,
                at,
            };
            match tx.keep_pull_request(repository, number, "state", kept(state), |state| Change::PullState {
                state,
            }) {
                Ok((_, state)) => held = held.max(state),
                Err(RelationError::Refused(RelationRefusal::UnknownPullRequest { .. })) => continue,
                Err(e) => return Err(e),
            }
            let checks = Kept {
                value: checks,
                source: Source::Read,
                at,
            };
            let (_, checks) =
                tx.keep_pull_request(repository, number, "checks", checks, |checks| Change::Checks { checks })?;
            held = held.max(checks);
        }
        tx.commit()?;
        Ok(held)
    }

    /// An item with its kept Status and Phase; none when the relations never saw it.
    pub fn tracker_item(&self, item: &TrackerItemId) -> Result<Option<TrackerItemView>> {
        let tx = self.transaction()?;
        match tx.tracker_item_view(&item.to_string()) {
            Ok(view) => Ok(Some(view)),
            Err(RelationError::Refused(RelationRefusal::UnknownTrackerItem { .. })) => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// The base branch of the work `item` names in `source`: a started Task's start, an Epic's or a parent Task's own
    /// branch (its umbrella branch, else its base), or a planned Task's parent's child base. None when no entity is that
    /// item, or a planned Task's parent has no usable base yet (an umbrella not made).
    pub fn work_base(&self, source: &Path, item: &TrackerItemId) -> Result<Option<WorkBase>> {
        let tx = self.transaction()?;
        let Some(row) = tx.workflow_entity_by_tracker_item(source, item)? else {
            return Ok(None);
        };
        match tx.shape(&row)? {
            Some(WorkflowEntityShape::Task { branch }) => Ok(Some(WorkBase::Task { branch: branch.start })),
            Some(WorkflowEntityShape::Epic { branches } | WorkflowEntityShape::ParentTask { branches }) => {
                Ok(Some(WorkBase::Parent {
                    branch: branches.umbrella.unwrap_or(branches.base),
                }))
            }
            None => {
                let Some(parent) = row.parent else { return Ok(None) };
                match tx.shape(&tx.workflow_entity_by_id(parent)?)? {
                    Some(WorkflowEntityShape::Epic { branches } | WorkflowEntityShape::ParentTask { branches }) => {
                        let base = match branches.relation {
                            BranchRelation::Umbrella => branches.umbrella,
                            BranchRelation::None => Some(branches.base),
                        };
                        Ok(base.map(|branch| WorkBase::PlannedTask { branch }))
                    }
                    Some(WorkflowEntityShape::Task { .. }) | None => Ok(None),
                }
            }
        }
    }

    /// What the relations say about the entity `item` names in `source`, for its session's context panel: its plan's
    /// page, its pull requests, and, for a parent, its children's (and their children's) in plan order, each naming its
    /// child, each once. None when no entity is that item.
    pub fn work(&self, source: &Path, item: &TrackerItemId) -> Result<Option<WorkRecord>> {
        let tx = self.transaction()?;
        let Some(row) = tx.workflow_entity_by_tracker_item(source, item)? else {
            return Ok(None);
        };
        let pull_requests = tx.pull_request_views(row.id)?.into_iter().map(recorded).collect();
        let mut children = Vec::new();
        for child in tx.children(row.id)? {
            let Some(item) = child.tracker_item.as_deref() else {
                continue;
            };
            children.push(ChildRecord {
                item: tx.tracker_item_view(item)?,
                pull_request: tx.latest_pull_request(child.id)?,
            });
        }
        Ok(Some(WorkRecord {
            plan: row.plan,
            pull_requests,
            children,
        }))
    }

    /// The items `session` took up, in order (the last is its current one), each with its kept state, its entity's
    /// latest pull request in `source`, and when what it shows last changed.
    pub fn session_tracker_items(&self, source: &Path, session: SessionKey) -> Result<Vec<SessionTrackerItem>> {
        let tx = self.transaction()?;
        let ids: Vec<String> = {
            let mut statement = tx
                .tx
                .prepare("SELECT tracker_item FROM session_tracker_items WHERE session = ?1 ORDER BY position")
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![session as i64], |r| r.get(0))
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        ids.iter()
            .map(|id| {
                let item = tx.tracker_item_view(id)?;
                let pull_requests = match tx.workflow_entity_by_tracker_item(source, &item.item.id)? {
                    Some(row) => tx.pull_request_views(row.id)?.into_iter().map(recorded).collect(),
                    None => Vec::new(),
                };
                // The latest PR's state change, else the item's Status change (a PR with no state logged too).
                let pull_changed = match pull_requests.last() {
                    Some(pull) => tx.last_change_at(
                        &Subject::PullRequest {
                            repository: pull.repository.clone(),
                            number: pull.number,
                        },
                        ChangeKind::PullState,
                    )?,
                    None => None,
                };
                let changed_at = match pull_changed {
                    Some(at) => Some(at),
                    None => tx.last_change_at(
                        &Subject::TrackerItem {
                            id: item.item.id.clone(),
                        },
                        ChangeKind::Status,
                    )?,
                };
                Ok(SessionTrackerItem {
                    item,
                    pull_requests,
                    changed_at,
                })
            })
            .collect()
    }

    /// Every session's current item: the last one it took up, with its facts as last seen.
    pub fn current_tracker_items(&self) -> Result<std::collections::BTreeMap<SessionKey, TrackerItem>> {
        let tx = self.transaction()?;
        type Row = (i64, String, Option<String>, String, Option<String>);
        let rows: Vec<Row> = {
            let mut statement = tx
                .tx
                .prepare(
                    "SELECT s.session, i.id, i.reference, i.title, i.url FROM session_tracker_items s \
                     JOIN tracker_items i ON i.id = s.tracker_item \
                     WHERE s.position = (SELECT MAX(position) FROM session_tracker_items WHERE session = s.session)",
                )
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        rows.into_iter()
            .map(|(session, id, reference, title, url)| {
                Ok((
                    session as SessionKey,
                    TrackerItem {
                        id: tx.tracker_item_id(&id)?,
                        reference,
                        title,
                        url,
                    },
                ))
            })
            .collect()
    }

    /// Every started Epic and parent Task in `source` with a tracker item, by directory, each with its children's items
    /// (planned and started) in plan order.
    pub fn parents(&self, source: &Path) -> Result<Vec<ParentRecord>> {
        let tx = self.transaction()?;
        let rows: Vec<WorkflowEntityRow> = {
            let mut statement = tx
                .tx
                .prepare(&format!(
                    "SELECT {WORKFLOW_ENTITY_COLUMNS} FROM workflow_entities WHERE source = ?1 AND shape IS NOT NULL AND tracker_item IS NOT NULL \
                     ORDER BY directory"
                ))
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![source.to_string_lossy()], WorkflowEntityRow::read)
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        let mut parents = Vec::new();
        for row in rows {
            let kind = match tx.kind(&row)? {
                Some(WorkflowEntityKind::Epic) => ParentKind::Epic,
                Some(WorkflowEntityKind::ParentTask) => ParentKind::Task,
                Some(WorkflowEntityKind::Task) | None => continue,
            };
            let Some(id) = row.tracker_item.as_deref() else {
                continue;
            };
            let view = tx.tracker_item_view(id)?;
            let children = tx
                .children(row.id)?
                .iter()
                .filter_map(|child| child.tracker_item.as_deref())
                .map(|child| tx.tracker_item_id(child))
                .collect::<Result<Vec<_>>>()?;
            parents.push(ParentRecord {
                item: view.item.id,
                reference: view.item.reference,
                title: view.item.title,
                kind,
                children,
            });
        }
        Ok(parents)
    }

    /// The entity `by` names in `source`, with its relations.
    pub fn workflow_entity_relations(&self, source: &Path, by: &WorkflowEntityRef) -> Result<WorkflowEntityView> {
        let tx = self.transaction()?;
        let row = tx.workflow_entity(source, by)?;
        tx.view(&row)
    }

    /// `session` takes `item` up (a session created for it), with the item's facts as last seen.
    pub fn take_up_tracker_item(&self, session: SessionKey, item: &TrackerItem, at: u64) -> Result<()> {
        let tx = self.transaction()?;
        tx.put_tracker_item(item)?;
        tx.take_up(session, &item.id, at)?;
        tx.commit()
    }

    /// The kept changes of `item`, oldest first, as `(change, source)` JSON.
    #[cfg(test)]
    fn changes(&self, subject: &Subject) -> Vec<(Change, Source)> {
        let mut statement = self
            .conn()
            .prepare("SELECT change, source FROM state_changes WHERE subject = ?1 ORDER BY id")
            .unwrap();
        let rows: Vec<(String, String)> = statement
            .query_map(params![serde_json::to_string(subject).unwrap()], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .and_then(Iterator::collect)
            .unwrap();
        rows.into_iter()
            .map(|(c, s)| (serde_json::from_str(&c).unwrap(), serde_json::from_str(&s).unwrap()))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::relations::{
        INTENT_HOLDS_MS, Lifecycle, WorkflowEntityKind,
        workflow_entity::{Branch, BranchRelation, ParentBranches},
    };

    const SOURCE: &str = "/p/app";

    fn open(dir: &tempfile::TempDir) -> State {
        State::open(&dir.path().join("piton.db")).unwrap()
    }

    fn id(n: u64) -> TrackerItemId {
        TrackerItemId::GitHub {
            owner: "o".into(),
            repo: "r".into(),
            number: n,
        }
    }

    fn item(n: u64) -> TrackerItem {
        TrackerItem {
            id: id(n),
            reference: Some(format!("#{n}")),
            title: format!("Item {n}"),
            url: None,
        }
    }

    fn epic(n: u64) -> WorkflowEntityFacts {
        WorkflowEntityFacts {
            directory: format!("epics/{n}-e").into(),
            owner: WorkflowEntityOwner::Tracked { item: item(n) },
            shape: WorkflowEntityShape::Epic {
                branches: ParentBranches {
                    base: "main".into(),
                    umbrella: Some(format!("{n}-e")),
                    relation: BranchRelation::Umbrella,
                },
            },
            parent: None,
            workflow: workflow("epic"),
            revision: None,
            from: None,
        }
    }

    fn workflow(kind: &str) -> WorkflowState {
        let mut map = serde_json::Map::new();
        map.insert("kind".into(), kind.into());
        WorkflowState(map)
    }

    /// `facts` over the revision stored for its directory, as a tool that just read the entity sends them.
    fn current(state: &State, facts: WorkflowEntityFacts) -> WorkflowEntityFacts {
        let by = WorkflowEntityRef::Directory {
            directory: facts.directory.clone(),
        };
        let revision = match state.workflow_entity_relations(Path::new(SOURCE), &by).map(|v| v.state) {
            Ok(WorkflowEntityState::Started { revision, .. }) => Some(revision),
            Ok(WorkflowEntityState::Planned) | Err(_) => None,
        };
        WorkflowEntityFacts { revision, ..facts }
    }

    fn task(n: u64, parent: Option<u64>) -> WorkflowEntityFacts {
        let start = parent.map_or("main".to_string(), |p| format!("{p}-e"));
        WorkflowEntityFacts {
            directory: match parent {
                Some(p) => format!("epics/{p}-e/tasks/{n}-t").into(),
                None => format!("tasks/{n}-t").into(),
            },
            owner: WorkflowEntityOwner::Tracked { item: item(n) },
            shape: WorkflowEntityShape::Task {
                branch: Branch {
                    name: format!("{n}-t"),
                    start: start.clone(),
                    target: start,
                },
            },
            parent: parent.map(id),
            workflow: workflow("task"),
            revision: None,
            from: None,
        }
    }

    fn pull(n: u64, part: Option<&str>) -> PullRequestFacts {
        PullRequestFacts {
            repository: Repository::try_from("O/R".to_string()).unwrap(),
            number: n,
            url: format!("https://github.com/o/r/pull/{n}"),
            head: "h".into(),
            target: "main".into(),
            part: part.map(str::to_string),
        }
    }

    /// The item IDs `session` took up, in order.
    fn taken(state: &State, session: SessionKey) -> Vec<String> {
        state
            .session_tracker_items(Path::new(SOURCE), session)
            .unwrap()
            .into_iter()
            .map(|t| t.item.item.id.to_string())
            .collect()
    }

    fn refusal<T: std::fmt::Debug>(result: Result<T>) -> RelationRefusal {
        match result {
            Err(RelationError::Refused(refusal)) => refusal,
            other => panic!("not refused: {other:?}"),
        }
    }

    fn child_items(view: &WorkflowEntityView) -> Vec<(String, Option<PathBuf>)> {
        view.children
            .iter()
            .map(|c| (c.item.item.id.to_string(), c.directory.clone()))
            .collect()
    }

    /// An Epic's planned Tasks list in plan order, start in place, and keep their PRs and children through a restart.
    #[test]
    fn a_parent_lists_planned_and_started_children_in_order() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        let view = state.start_workflow_entity(source, &epic(10), 1, 100).unwrap();
        assert!(
            matches!(view.state, WorkflowEntityState::Started { ref shape, .. } if shape.kind() == WorkflowEntityKind::Epic)
        );
        assert_eq!(taken(&state, 1), ["github:o/r#10"]);

        let planned = state.plan_children(source, &id(10), &[item(12), item(11)]).unwrap();
        assert_eq!(
            child_items(&planned),
            [("github:o/r#12".into(), None), ("github:o/r#11".into(), None)]
        );

        // #11 starts in another session: the planned row becomes started, under the same parent.
        let started = state
            .start_workflow_entity(source, &task(11, Some(10)), 2, 200)
            .unwrap();
        assert_eq!(
            started.parent.as_ref().map(|p| p.item.to_string()),
            Some("github:o/r#10".into())
        );
        let epic_view = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: id(10) })
            .unwrap();
        assert_eq!(
            child_items(&epic_view),
            [
                ("github:o/r#12".into(), None),
                ("github:o/r#11".into(), Some("epics/10-e/tasks/11-t".into()))
            ]
        );

        // Replanned: reordered, one added. Dropping a child is refused.
        let replanned = state
            .plan_children(source, &id(10), &[item(11), item(13), item(12)])
            .unwrap();
        assert_eq!(
            child_items(&replanned).into_iter().map(|(i, _)| i).collect::<Vec<_>>(),
            ["github:o/r#11", "github:o/r#13", "github:o/r#12"]
        );
        assert_eq!(
            refusal(state.plan_children(source, &id(10), &[item(11), item(12)])),
            RelationRefusal::ChildMissing { item: id(13) }
        );

        // #11 opens a PR; starting it again (a restore) keeps the row, its PR, and the parent's list.
        state
            .record_pull_request(source, Path::new("epics/10-e/tasks/11-t"), &pull(5, None), 300)
            .unwrap();
        let again = state
            .start_workflow_entity(source, &current(&state, task(11, Some(10))), 3, 400)
            .unwrap();
        assert_eq!(again.pull_requests.iter().map(|p| p.number).collect::<Vec<_>>(), [5]);
        assert_eq!(again.sessions, [2, 3]);
        // The Epic started again keeps its children.
        let epic_again = state
            .start_workflow_entity(source, &current(&state, epic(10)), 1, 500)
            .unwrap();
        assert_eq!(epic_again.children.len(), 3);
        assert_eq!(taken(&state, 1), ["github:o/r#10"], "already its current item");
    }

    #[test]
    fn requests_that_break_the_rules_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &epic(10), 1, 1).unwrap();
        state.start_workflow_entity(source, &epic(20), 1, 1).unwrap();
        state.start_workflow_entity(source, &task(30, None), 1, 1).unwrap();
        // No such parent; a parent that's a Task.
        assert_eq!(
            refusal(state.start_workflow_entity(source, &task(31, Some(99)), 1, 1)),
            RelationRefusal::UnknownParent { item: id(99) }
        );
        assert_eq!(
            refusal(state.start_workflow_entity(source, &task(31, Some(30)), 1, 1)),
            RelationRefusal::ParentIsNotAParent { item: id(30) }
        );
        // A local Epic.
        let local = WorkflowEntityFacts {
            owner: WorkflowEntityOwner::Local { title: "x".into() },
            directory: "epics/x".into(),
            ..epic(40)
        };
        assert_eq!(
            refusal(state.start_workflow_entity(source, &local, 1, 1)),
            RelationRefusal::LocalNotTask
        );
        // A child planned under #10 started under #20.
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        assert_eq!(
            refusal(state.start_workflow_entity(source, &task(11, Some(20)), 1, 1)),
            RelationRefusal::TrackerItemElsewhere { item: id(11) }
        );
        assert_eq!(
            refusal(state.plan_children(source, &id(20), &[item(11)])),
            RelationRefusal::TrackerItemElsewhere { item: id(11) }
        );
        // A directory that's one entity's and an item that's another's.
        let crossed = WorkflowEntityFacts {
            directory: "tasks/30-t".into(),
            ..epic(10)
        };
        assert_eq!(
            refusal(state.change_workflow_entity(source, &crossed)),
            RelationRefusal::WorkflowEntityConflict {
                directory: "tasks/30-t".into(),
                item: id(10)
            }
        );
        // Parts on an Epic; a PR another entity has; unknown things.
        assert_eq!(
            refusal(state.record_pull_request(source, Path::new("epics/10-e"), &pull(1, Some("p")), 1)),
            RelationRefusal::NotAPartTask
        );
        state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(2, None), 1)
            .unwrap();
        assert!(matches!(
            refusal(state.record_pull_request(source, Path::new("epics/10-e"), &pull(2, None), 1)),
            RelationRefusal::PullRequestElsewhere { number: 2, .. }
        ));
        assert_eq!(
            refusal(state.record_pull_request(source, Path::new("tasks/nope"), &pull(3, None), 1)),
            RelationRefusal::UnknownWorkflowEntity
        );
        let status = Kept {
            value: TrackerItemStatus::Lifecycle {
                lifecycle: Lifecycle::Done,
            },
            source: Source::Read,
            at: 1,
        };
        assert_eq!(
            refusal(state.set_tracker_item_status(&id(99), status)),
            RelationRefusal::UnknownTrackerItem { item: id(99) }
        );
        // Another source sees none of it.
        assert_eq!(
            refusal(
                state
                    .workflow_entity_relations(Path::new("/p/other"), &WorkflowEntityRef::TrackerItem { item: id(10) })
            ),
            RelationRefusal::UnknownWorkflowEntity
        );
    }

    fn found(n: u64, state: PullState) -> FoundPart {
        FoundPart {
            repository: Repository::try_from("o/r".to_string()).unwrap(),
            number: n,
            url: format!("https://github.com/o/r/pull/{n}"),
            title: format!("Part {n}"),
            head: format!("30-part-{n}"),
            target: "main".into(),
            state,
            checks: Some(Checks::Passing),
        }
    }

    /// Part PRs a live read found: the ones the relations don't have become the Task's next parts, on a started Task and
    /// on a planned one, with their state and checks kept as read; one already recorded keeps its order and gets its
    /// state; another entity's PR stays there; an Epic's item records nothing.
    #[test]
    fn found_parts_become_the_tasks_parts() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &task(30, None), 1, 1).unwrap();
        state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(7, Some("First")), 1)
            .unwrap();
        let elsewhere = state
            .read_parts(
                source,
                &id(30),
                &[
                    found(7, PullState::Merged),
                    found(8, PullState::Merged),
                    found(9, PullState::Open),
                ],
                50,
            )
            .unwrap();
        assert!(elsewhere.elsewhere.is_empty());
        assert_eq!(elsewhere.held, None, "nothing reported: nothing held");
        let view = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: id(30) })
            .unwrap();
        let parts: Vec<_> = view
            .pull_requests
            .iter()
            .map(|p| {
                (
                    p.number,
                    p.part.clone().map(|p| (p.order, p.title)),
                    p.head.clone(),
                    p.state.as_ref().map(|k| (k.value, k.source, k.at)),
                )
            })
            .collect();
        assert_eq!(
            parts,
            [
                (
                    7,
                    Some((1, "First".into())),
                    "h".into(),
                    Some((PullState::Merged, Source::Read, 50))
                ),
                (
                    8,
                    Some((2, "Part 8".into())),
                    "30-part-8".into(),
                    Some((PullState::Merged, Source::Read, 50))
                ),
                (
                    9,
                    Some((3, "Part 9".into())),
                    "30-part-9".into(),
                    Some((PullState::Open, Source::Read, 50))
                ),
            ]
        );
        assert!(
            view.pull_requests
                .iter()
                .all(|p| p.checks.as_ref().map(|k| k.value) == Some(Some(Checks::Passing)))
        );
        // Read again: nothing new.
        state
            .read_parts(source, &id(30), &[found(9, PullState::Merged)], 60)
            .unwrap();
        let view = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: id(30) })
            .unwrap();
        assert_eq!(view.pull_requests.len(), 3);
        assert_eq!(
            view.pull_requests[2].state.as_ref().map(|k| k.value),
            Some(PullState::Merged)
        );

        // A planned Task records its parts too; another entity's PR stays where it is.
        state.start_workflow_entity(source, &epic(10), 1, 1).unwrap();
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        let elsewhere = state
            .read_parts(
                source,
                &id(11),
                &[found(9, PullState::Merged), found(12, PullState::Open)],
                70,
            )
            .unwrap();
        assert_eq!(elsewhere.elsewhere, [9]);
        let work = state.work(source, &id(10)).unwrap().unwrap();
        assert_eq!(work.children[0].pull_request.as_ref().map(|p| p.number), Some(12));
        let task = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: id(30) })
            .unwrap();
        assert_eq!(task.pull_requests.len(), 3, "#9 stays the started Task's");

        // An Epic's item, and one no entity is, record nothing.
        state
            .read_parts(source, &id(10), &[found(20, PullState::Open)], 80)
            .unwrap();
        state
            .read_parts(source, &id(99), &[found(21, PullState::Open)], 80)
            .unwrap();
        let epic = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: id(10) })
            .unwrap();
        assert!(epic.pull_requests.is_empty());
    }

    /// A Task changes shape, parent, and directory in place: its PRs follow it.
    #[test]
    fn changes_keep_the_entity() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &task(30, None), 1, 1).unwrap();
        state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(7, Some("First")), 1)
            .unwrap();
        state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(8, Some("Second")), 2)
            .unwrap();
        let view = state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(8, Some("Second")), 3)
            .unwrap();
        assert_eq!(
            view.pull_requests
                .iter()
                .map(|p| (p.number, p.part.clone().map(|p| (p.order, p.title))))
                .collect::<Vec<_>>(),
            [(7, Some((1, "First".into()))), (8, Some((2, "Second".into())))],
            "the same PR again is a no-op"
        );
        // It becomes a parent Task, then joins an Epic under a moved directory.
        let parent_task = WorkflowEntityFacts {
            shape: WorkflowEntityShape::ParentTask {
                branches: ParentBranches {
                    base: "main".into(),
                    umbrella: None,
                    relation: BranchRelation::None,
                },
            },
            ..task(30, None)
        };
        state
            .change_workflow_entity(source, &current(&state, parent_task.clone()))
            .unwrap();
        state.start_workflow_entity(source, &epic(10), 1, 1).unwrap();
        let moved = WorkflowEntityFacts {
            directory: "epics/10-e/tasks/30-t".into(),
            parent: Some(id(10)),
            ..current(&state, parent_task)
        };
        let view = state.change_workflow_entity(source, &moved).unwrap();
        assert_eq!(view.pull_requests.len(), 2);
        assert!(
            matches!(&view.state, WorkflowEntityState::Started { directory, .. } if directory == Path::new("epics/10-e/tasks/30-t"))
        );
        assert_eq!(view.parent.map(|p| p.item), Some(id(10)));
        let epic = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: id(10) })
            .unwrap();
        assert_eq!(
            child_items(&epic),
            [("github:o/r#30".into(), Some("epics/10-e/tasks/30-t".into()))]
        );
        // Its own item can't be its parent.
        let own = WorkflowEntityFacts {
            parent: Some(id(30)),
            ..current(&state, moved)
        };
        assert_eq!(
            refusal(state.change_workflow_entity(source, &own)),
            RelationRefusal::ParentIsNotAParent { item: id(30) }
        );
        let view = state
            .publish_plan(source, Path::new("epics/10-e/tasks/30-t"), "https://p")
            .unwrap();
        assert_eq!(view.plan.as_deref(), Some("https://p"));
        // A local Task.
        let local = WorkflowEntityFacts {
            owner: WorkflowEntityOwner::Local { title: "Mine".into() },
            directory: "tasks/20261208-mine".into(),
            ..task(40, None)
        };
        let view = state.start_workflow_entity(source, &local, 1, 1).unwrap();
        assert_eq!(view.owner, OwnerView::Local { title: "Mine".into() });
        assert!(view.sessions.is_empty());
    }

    /// Every write of a started entity's workflow state applies only over the revision the tool read.
    #[test]
    fn workflow_state_writes_compare_revisions() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        let directory = Path::new("tasks/30-t");
        let revision = |view: &WorkflowEntityView| match &view.state {
            WorkflowEntityState::Started { revision, workflow, .. } => (*revision, workflow.clone()),
            WorkflowEntityState::Planned => panic!("not started"),
        };
        let started = state.start_workflow_entity(source, &task(30, None), 1, 1).unwrap();
        assert_eq!(revision(&started), (1, workflow("task")));

        let updated = state.set_workflow(source, directory, 1, &workflow("bugfix")).unwrap();
        assert_eq!(revision(&updated), (2, workflow("bugfix")));
        assert_eq!(
            refusal(state.set_workflow(source, directory, 1, &workflow("chore"))),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        // workflow_entity_changed and workflow_entity_started again: a stale or missing revision is refused, nothing changes.
        let stale = WorkflowEntityFacts {
            revision: Some(1),
            ..task(30, None)
        };
        assert_eq!(
            refusal(state.change_workflow_entity(source, &stale)),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        assert_eq!(
            refusal(state.start_workflow_entity(source, &stale, 1, 1)),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        assert_eq!(
            refusal(state.start_workflow_entity(source, &task(30, None), 1, 1)),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        let view = state
            .workflow_entity_relations(
                source,
                &WorkflowEntityRef::Directory {
                    directory: directory.into(),
                },
            )
            .unwrap();
        assert_eq!(revision(&view), (2, workflow("bugfix")));
        // A new entity names no revision.
        assert_eq!(
            refusal(state.start_workflow_entity(
                source,
                &WorkflowEntityFacts {
                    revision: Some(1),
                    ..task(31, None)
                },
                1,
                1
            )),
            RelationRefusal::StaleState { revision: None }
        );
        // A planned child starts with none, and a write of a planned one is unknown.
        state.start_workflow_entity(source, &epic(10), 1, 1).unwrap();
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        let started = state.start_workflow_entity(source, &task(11, Some(10)), 1, 1).unwrap();
        assert_eq!(revision(&started).0, 1);
        state.plan_children(source, &id(10), &[item(11), item(12)]).unwrap();
        assert_eq!(
            refusal(state.change_workflow_entity(source, &task(12, Some(10)))),
            RelationRefusal::UnknownWorkflowEntity
        );
    }

    /// A Linear Task becomes an Epic on a new Project: a new directory and a new item, the same record.
    #[test]
    fn a_move_from_its_directory_replaces_the_item_and_keeps_the_record() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        let started = state.start_workflow_entity(source, &task(30, None), 4, 1).unwrap();
        let revision = match started.state {
            WorkflowEntityState::Started { revision, .. } => revision,
            WorkflowEntityState::Planned => panic!("not started"),
        };
        let project = TrackerItemId::LinearProject { id: "p".into() };
        let converted = WorkflowEntityFacts {
            directory: "epics/20261002-t".into(),
            owner: WorkflowEntityOwner::Tracked {
                item: TrackerItem {
                    id: project.clone(),
                    reference: None,
                    title: "T".into(),
                    url: None,
                },
            },
            revision: Some(revision),
            from: Some("tasks/30-t".into()),
            ..epic(30)
        };
        // Without where it is now, the change finds no entity: neither its new directory nor its new item names one.
        assert_eq!(
            refusal(state.change_workflow_entity(
                source,
                &WorkflowEntityFacts {
                    from: None,
                    ..converted.clone()
                }
            )),
            RelationRefusal::UnknownWorkflowEntity
        );
        let view = state.change_workflow_entity(source, &converted).unwrap();
        assert!(
            matches!(&view.state, WorkflowEntityState::Started { directory, .. } if directory == Path::new("epics/20261002-t"))
        );
        assert_eq!(view.sessions, [4], "the record kept the session that took the Task up");
        let by_item = state
            .workflow_entity_relations(source, &WorkflowEntityRef::TrackerItem { item: project })
            .unwrap();
        assert_eq!(by_item.sessions, view.sessions);
        // A target another entity has is refused.
        state.start_workflow_entity(source, &task(31, None), 4, 1).unwrap();
        let onto = WorkflowEntityFacts {
            directory: "tasks/31-t".into(),
            from: Some("epics/20261002-t".into()),
            revision: Some(revision + 1),
            ..converted
        };
        assert!(matches!(
            refusal(state.change_workflow_entity(source, &onto)),
            RelationRefusal::WorkflowEntityConflict { .. }
        ));
    }

    #[test]
    fn forgets_a_pull_request_and_lists_started_entities() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &epic(10), 1, 1).unwrap();
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        state.start_workflow_entity(source, &task(30, None), 1, 1).unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(7, None), 1)
            .unwrap();
        state
            .set_pull_request_state(
                &repository,
                7,
                Kept {
                    value: PullState::Open,
                    source: Source::Intent { session: 1 },
                    at: 2,
                },
            )
            .unwrap();
        assert!(matches!(
            refusal(state.forget_pull_request(source, Path::new("epics/10-e"), &repository, 7)),
            RelationRefusal::UnknownPullRequest { number: 7, .. }
        ));
        let view = state
            .forget_pull_request(source, Path::new("tasks/30-t"), &repository, 7)
            .unwrap();
        assert!(view.pull_requests.is_empty());
        assert_eq!(
            state
                .changes(&Subject::PullRequest {
                    repository: repository.clone(),
                    number: 7
                })
                .len(),
            1,
            "the log stays"
        );
        assert!(matches!(
            refusal(state.forget_pull_request(source, Path::new("tasks/30-t"), &repository, 7)),
            RelationRefusal::UnknownPullRequest { number: 7, .. }
        ));

        let listed = state.started_workflow_entities(source).unwrap();
        assert_eq!(
            listed
                .iter()
                .map(|e| (e.directory.clone(), e.shape.kind(), e.item.clone()))
                .collect::<Vec<_>>(),
            [
                (PathBuf::from("epics/10-e"), WorkflowEntityKind::Epic, Some(id(10))),
                (PathBuf::from("tasks/30-t"), WorkflowEntityKind::Task, Some(id(30)))
            ],
            "the planned child isn't listed"
        );
        assert!(
            state
                .started_workflow_entities(Path::new("/elsewhere"))
                .unwrap()
                .is_empty()
        );
    }

    /// State: a tool's intent at once, a read that confirms it, a read that corrects it, each logged once.
    #[test]
    fn kept_state_and_its_log() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &task(30, None), 4, 1).unwrap();
        let status = |lifecycle, source, at| Kept {
            value: TrackerItemStatus::Lifecycle { lifecycle },
            source,
            at,
        };
        let intent = Source::Intent { session: 4 };
        state
            .set_tracker_item_status(&id(30), status(Lifecycle::InReview, intent, 10))
            .unwrap();
        state
            .set_tracker_item_status(&id(30), status(Lifecycle::InReview, intent, 11))
            .unwrap();
        let confirmed = state
            .set_tracker_item_status(&id(30), status(Lifecycle::InReview, Source::Read, 12))
            .unwrap();
        assert_eq!(confirmed.status, Some(status(Lifecycle::InReview, Source::Read, 12)));
        // A read that differs, before the hold has passed for the intent: but the read at 12 confirmed it, so what's kept
        // is a read and a new one replaces it at once.
        let corrected = state
            .set_tracker_item_status(
                &id(30),
                Kept {
                    value: TrackerItemStatus::Unmapped { name: "QA".into() },
                    source: Source::Read,
                    at: 13,
                },
            )
            .unwrap();
        assert_eq!(
            corrected.status.map(|k| k.value),
            Some(TrackerItemStatus::Unmapped { name: "QA".into() })
        );
        let phase = |phase, at| Kept {
            value: phase,
            source: intent,
            at,
        };
        state
            .set_tracker_item_phase(&id(30), phase(Some(Phase::SelfReview), 14))
            .unwrap();
        let view = state.set_tracker_item_phase(&id(30), phase(None, 15)).unwrap();
        assert_eq!(view.phase, Some(phase(None, 15)));
        assert_eq!(
            state.changes(&Subject::TrackerItem { id: id(30) }),
            [
                (
                    Change::Status {
                        status: TrackerItemStatus::Lifecycle {
                            lifecycle: Lifecycle::InReview
                        }
                    },
                    intent
                ),
                (
                    Change::Status {
                        status: TrackerItemStatus::Unmapped { name: "QA".into() }
                    },
                    Source::Read
                ),
                (
                    Change::Phase {
                        phase: Some(Phase::SelfReview)
                    },
                    intent
                ),
                (Change::Phase { phase: None }, intent),
            ]
        );

        state
            .record_pull_request(source, Path::new("tasks/30-t"), &pull(5, None), 1)
            .unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        let pull_state = |state, source, at| Kept {
            value: state,
            source,
            at,
        };
        state
            .set_pull_request_state(&repository, 5, pull_state(PullState::Open, intent, 20))
            .unwrap();
        // A read that differs right after the intent leaves it: the tool's write may not have landed yet.
        let early = state
            .set_pull_request_state(&repository, 5, pull_state(PullState::Merged, Source::Read, 21))
            .unwrap();
        assert_eq!(early.state, Some(pull_state(PullState::Open, intent, 20)), "held");
        // Once the hold has passed, a read that still differs wins.
        let late = 20 + INTENT_HOLDS_MS;
        let merged = state
            .set_pull_request_state(&repository, 5, pull_state(PullState::Merged, Source::Read, late))
            .unwrap();
        assert_eq!(merged.state, Some(pull_state(PullState::Merged, Source::Read, late)));
        assert_eq!(
            state.changes(&Subject::PullRequest {
                repository: repository.clone(),
                number: 5
            }),
            [
                (Change::PullState { state: PullState::Open }, intent),
                (
                    Change::PullState {
                        state: PullState::Merged
                    },
                    Source::Read
                ),
            ]
        );
        assert!(matches!(
            refusal(state.set_pull_request_state(&repository, 6, pull_state(PullState::Open, intent, 1))),
            RelationRefusal::UnknownPullRequest { number: 6, .. }
        ));
    }

    /// A session's items in the order it took them up; the current one again adds nothing, an earlier one is appended.
    #[test]
    fn sessions_take_items_up_in_order() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        state.take_up_tracker_item(9, &item(1), 1).unwrap();
        state.take_up_tracker_item(9, &item(1), 2).unwrap();
        state.take_up_tracker_item(9, &item(2), 3).unwrap();
        state.take_up_tracker_item(9, &item(1), 4).unwrap();
        state.take_up_tracker_item(8, &item(2), 5).unwrap();
        assert_eq!(taken(&state, 9), ["github:o/r#1", "github:o/r#2", "github:o/r#1"]);
        // The item's facts as last seen: a mention with a URL keeps it, a later one without it keeps it too.
        state
            .take_up_tracker_item(
                8,
                &TrackerItem {
                    url: Some("https://u".into()),
                    title: "Renamed".into(),
                    ..item(2)
                },
                6,
            )
            .unwrap();
        state.take_up_tracker_item(8, &item(3), 7).unwrap();
        state.take_up_tracker_item(8, &item(2), 8).unwrap();
        let tx = state.transaction().unwrap();
        let seen = tx.tracker_item_view("github:o/r#2").unwrap();
        assert_eq!(
            (seen.item.title.as_str(), seen.item.url.as_deref()),
            ("Item 2", Some("https://u"))
        );
        drop(tx);
        state.delete_session(9).unwrap();
        assert!(taken(&state, 9).is_empty());
        assert_eq!(taken(&state, 8).len(), 3);
    }

    /// An Epic with an umbrella, its started Task, a planned Task, and a parent Task with a subtask: each item's base
    /// follows the workflow's rules (`childBase`).
    fn rollout(state: &State) {
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &epic(10), 1, 1).unwrap();
        state
            .plan_children(source, &id(10), &[item(11), item(12), item(13)])
            .unwrap();
        state.start_workflow_entity(source, &task(12, Some(10)), 1, 2).unwrap();
        let parent_task = WorkflowEntityFacts {
            directory: "epics/10-e/tasks/13-p".into(),
            owner: WorkflowEntityOwner::Tracked { item: item(13) },
            shape: WorkflowEntityShape::ParentTask {
                branches: ParentBranches {
                    base: "10-e".into(),
                    umbrella: None,
                    relation: BranchRelation::None,
                },
            },
            parent: Some(id(10)),
            workflow: workflow("parentTask"),
            revision: None,
            from: None,
        };
        state.start_workflow_entity(source, &parent_task, 1, 3).unwrap();
        state.plan_children(source, &id(13), &[item(14)]).unwrap();
        state.start_workflow_entity(source, &task(30, None), 1, 4).unwrap();
    }

    #[test]
    fn a_work_items_base_comes_from_the_relations() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        rollout(&state);
        let source = Path::new(SOURCE);
        let base = |n| state.work_base(source, &id(n)).unwrap();
        assert_eq!(
            base(10),
            Some(WorkBase::Parent { branch: "10-e".into() }),
            "the Epic's umbrella"
        );
        assert_eq!(
            base(11),
            Some(WorkBase::PlannedTask { branch: "10-e".into() }),
            "planned under umbrella"
        );
        assert_eq!(
            base(12),
            Some(WorkBase::Task { branch: "10-e".into() }),
            "a started Task's start"
        );
        assert_eq!(
            base(13),
            Some(WorkBase::Parent { branch: "10-e".into() }),
            "a parent Task's base"
        );
        assert_eq!(
            base(14),
            Some(WorkBase::PlannedTask { branch: "10-e".into() }),
            "relation none: the base"
        );
        assert_eq!(base(30), Some(WorkBase::Task { branch: "main".into() }));
        assert_eq!(base(99), None, "unknown");
        assert_eq!(
            state.work_base(Path::new("/p/other"), &id(12)).unwrap(),
            None,
            "another source"
        );

        // An umbrella relation before its branch is recorded: a planned Task has no base yet.
        let mut no_umbrella = current(&state, epic(10));
        no_umbrella.shape = WorkflowEntityShape::Epic {
            branches: ParentBranches {
                base: "main".into(),
                umbrella: None,
                relation: BranchRelation::Umbrella,
            },
        };
        state.change_workflow_entity(source, &no_umbrella).unwrap();
        assert_eq!(base(11), None);
        assert_eq!(base(10), Some(WorkBase::Parent { branch: "main".into() }));
    }

    /// A Task's PRs in recorded order (parts first as recorded) and the plan's page; a parent's own PRs, and its direct
    /// children in plan order, planned and started, each with its latest PR (a grandchild's isn't the Epic's).
    #[test]
    fn a_work_items_plan_and_pull_requests_come_from_the_relations() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        rollout(&state);
        let source = Path::new(SOURCE);
        let subtask = WorkflowEntityFacts {
            directory: "epics/10-e/tasks/13-p/tasks/14-t".into(),
            ..task(14, Some(13))
        };
        state.start_workflow_entity(source, &subtask, 1, 5).unwrap();
        let task_dir = Path::new("epics/10-e/tasks/12-t");
        state
            .record_pull_request(source, task_dir, &pull(40, Some("First")), 10)
            .unwrap();
        state
            .record_pull_request(source, task_dir, &pull(45, None), 11)
            .unwrap();
        state
            .record_pull_request(
                source,
                Path::new("epics/10-e/tasks/13-p/tasks/14-t"),
                &pull(50, None),
                12,
            )
            .unwrap();
        state
            .publish_plan(source, task_dir, "https://github.com/o/r/issues/12#issuecomment-7")
            .unwrap();

        let work = state.work(source, &id(12)).unwrap().unwrap();
        assert_eq!(
            work.plan.as_deref(),
            Some("https://github.com/o/r/issues/12#issuecomment-7")
        );
        assert_eq!(
            work.pull_requests.iter().map(|p| p.number).collect::<Vec<_>>(),
            [40, 45]
        );
        assert!(work.children.is_empty());
        let epic = state.work(source, &id(10)).unwrap().unwrap();
        assert_eq!(epic.plan, None);
        assert!(epic.pull_requests.is_empty(), "its own: none");
        assert_eq!(
            epic.children
                .iter()
                .map(|c| (
                    c.item.item.reference.clone().unwrap(),
                    c.pull_request.as_ref().map(|p| p.number)
                ))
                .collect::<Vec<_>>(),
            [("#11".into(), None), ("#12".into(), Some(45)), ("#13".into(), None)]
        );
        let parent_task = state.work(source, &id(13)).unwrap().unwrap();
        assert_eq!(
            parent_task
                .children
                .iter()
                .map(|c| c.pull_request.as_ref().map(|p| p.number))
                .collect::<Vec<_>>(),
            [Some(50)]
        );
        assert_eq!(state.work(source, &id(99)).unwrap(), None);
    }

    /// A session's items with what History shows: each item's latest PR in the source and when its state last changed,
    /// else when the item's Status did; the current items across sessions.
    #[test]
    fn a_sessions_items_carry_their_latest_pull_and_its_last_change() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_workflow_entity(source, &task(1, None), 7, 10).unwrap();
        state
            .record_pull_request(source, Path::new("tasks/1-t"), &pull(5, None), 11)
            .unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        let intent = Source::Intent { session: 7 };
        state
            .set_pull_request_state(
                &repository,
                5,
                Kept {
                    value: PullState::Open,
                    source: intent,
                    at: 12,
                },
            )
            .unwrap();
        state
            .set_pull_request_state(
                &repository,
                5,
                Kept {
                    value: PullState::Merged,
                    // Past the intent's hold: the read wins.
                    source: Source::Read,
                    at: 12 + INTENT_HOLDS_MS,
                },
            )
            .unwrap();
        state.start_workflow_entity(source, &task(2, None), 7, 30).unwrap();
        state
            .set_tracker_item_status(
                &id(2),
                Kept {
                    value: TrackerItemStatus::Lifecycle {
                        lifecycle: Lifecycle::InProgress,
                    },
                    source: intent,
                    at: 31,
                },
            )
            .unwrap();
        // #2's PR was recorded with no state ever logged: its Status change is the time.
        state
            .record_pull_request(source, Path::new("tasks/2-t"), &pull(6, None), 32)
            .unwrap();
        state.take_up_tracker_item(7, &item(3), 40).unwrap();
        state.take_up_tracker_item(8, &item(2), 50).unwrap();

        let items = state.session_tracker_items(source, 7).unwrap();
        let shown: Vec<_> = items
            .iter()
            .map(|t| {
                (
                    t.item.item.id.to_string(),
                    t.pull_requests.iter().map(|p| p.number).collect::<Vec<_>>(),
                    t.changed_at,
                )
            })
            .collect();
        assert_eq!(
            shown,
            [
                ("github:o/r#1".to_string(), vec![5], Some(12 + INTENT_HOLDS_MS)),
                ("github:o/r#2".to_string(), vec![6], Some(31)),
                ("github:o/r#3".to_string(), vec![], None),
            ]
        );
        assert_eq!(
            items[0].pull_requests[0].state.as_ref().map(|k| k.value),
            Some(PullState::Merged)
        );
        assert!(
            state.session_tracker_items(Path::new("/p/other"), 7).unwrap()[0]
                .pull_requests
                .is_empty(),
            "another source"
        );

        let current = state.current_tracker_items().unwrap();
        assert_eq!(
            current.iter().map(|(k, i)| (*k, i.id.to_string())).collect::<Vec<_>>(),
            [(7, "github:o/r#3".to_string()), (8, "github:o/r#2".to_string())]
        );
    }

    /// Every started Epic and parent Task with its children's items in plan order, planned and started; a standalone
    /// Task is no parent.
    #[test]
    fn parents_list_their_childrens_items() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        rollout(&state);
        let parents = state.parents(Path::new(SOURCE)).unwrap();
        assert_eq!(
            parents
                .iter()
                .map(|p| (
                    p.item.to_string(),
                    p.kind,
                    p.children.iter().map(ToString::to_string).collect()
                ))
                .collect::<Vec<(String, ParentKind, Vec<String>)>>(),
            [
                (
                    "github:o/r#10".into(),
                    ParentKind::Epic,
                    vec!["github:o/r#11".into(), "github:o/r#12".into(), "github:o/r#13".into()]
                ),
                ("github:o/r#13".into(), ParentKind::Task, vec!["github:o/r#14".into()]),
            ]
        );
        assert_eq!(
            (parents[0].reference.as_deref(), parents[0].title.as_str()),
            (Some("#10"), "Item 10")
        );
        assert!(state.parents(Path::new("/p/other")).unwrap().is_empty());
    }

    /// A live read keeps what it found as `Source::Read`: a changed Status and Phase replace the kept ones and are
    /// logged; an unread Phase keeps what's kept; a PR's state and checks are kept for recorded PRs only.
    #[test]
    fn a_live_read_is_kept_and_logged() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        rollout(&state);
        let source = Path::new(SOURCE);
        state
            .set_tracker_item_phase(
                &id(12),
                Kept {
                    value: Some(Phase::Execution),
                    source: Source::Intent { session: 1 },
                    at: 5,
                },
            )
            .unwrap();
        let read = TrackerItem {
            url: Some("https://github.com/o/r/issues/12".into()),
            ..item(12)
        };
        let in_review = TrackerItemStatus::Lifecycle {
            lifecycle: Lifecycle::InReview,
        };
        // Right after the tool's Phase: the read's Status is kept, its Phase left to the intent (its write may not have
        // landed), and the read says when the hold ends, for the daemon to read again then.
        let until = state
            .read_tracker_item(&read, Some(in_review.clone()), PhaseRead::Read(None), 10)
            .unwrap();
        assert_eq!(until, Some(5 + INTENT_HOLDS_MS), "read again when the hold ends");
        let held = state.tracker_item(&id(12)).unwrap().unwrap();
        assert_eq!(
            held.phase.as_ref().map(|k| k.value),
            Some(Some(Phase::Execution)),
            "held"
        );
        // Past the hold, the board still has none.
        state
            .read_tracker_item(
                &read,
                Some(in_review.clone()),
                PhaseRead::Read(None),
                5 + INTENT_HOLDS_MS,
            )
            .map(|held| assert_eq!(held, None, "past the hold: nothing held"))
            .unwrap();
        let kept = state.tracker_item(&id(12)).unwrap().unwrap();
        assert_eq!(kept.item.url.as_deref(), Some("https://github.com/o/r/issues/12"));
        assert_eq!(
            kept.status.as_ref().map(|k| (&k.value, k.source)),
            Some((&in_review, Source::Read))
        );
        assert_eq!(kept.phase.as_ref().map(|k| k.value), Some(None), "the board cleared it");
        let subject = Subject::TrackerItem { id: id(12) };
        assert_eq!(
            state.changes(&subject),
            [
                (
                    Change::Phase {
                        phase: Some(Phase::Execution)
                    },
                    Source::Intent { session: 1 }
                ),
                (
                    Change::Status {
                        status: in_review.clone()
                    },
                    Source::Read
                ),
                (Change::Phase { phase: None }, Source::Read),
            ]
        );
        // Phase not read (Linear): what's kept stays; the same Status confirms without logging.
        let later = 6 + INTENT_HOLDS_MS;
        state
            .read_tracker_item(&read, Some(in_review), PhaseRead::Unread, later)
            .unwrap();
        assert_eq!(state.changes(&subject).len(), 3);
        assert_eq!(
            state.tracker_item(&id(12)).unwrap().unwrap().status.map(|k| k.at),
            Some(later)
        );

        state
            .record_pull_request(source, Path::new("epics/10-e/tasks/12-t"), &pull(40, None), 1)
            .unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        state
            .read_pull_requests(
                &repository,
                [
                    (40, PullState::Merged, Some(Checks::Passing)),
                    (77, PullState::Open, None),
                ],
                30,
            )
            .unwrap();
        let pull = &state.work(source, &id(12)).unwrap().unwrap().pull_requests[0];
        assert_eq!(
            (
                pull.state.as_ref().map(|k| k.value),
                pull.checks.as_ref().map(|k| k.value)
            ),
            (Some(PullState::Merged), Some(Some(Checks::Passing)))
        );
        assert_eq!(
            state.changes(&Subject::PullRequest { repository, number: 40 }),
            [
                (
                    Change::PullState {
                        state: PullState::Merged
                    },
                    Source::Read
                ),
                (
                    Change::Checks {
                        checks: Some(Checks::Passing)
                    },
                    Source::Read
                ),
            ]
        );
    }
}
