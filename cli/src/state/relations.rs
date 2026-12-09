//! Work relations in the state database (`crate::relations`): `items`, `entities`, `pulls`, `state_changes`, and
//! `session_items`. Each operation runs in one transaction and answers with what's stored; rows decode into the
//! relations' types here, and a value this binary doesn't know is a typed encoding error.
//!
//! An entity is one row for its whole life, from planned to started, through kind, branch, parent, and directory
//! changes: updates keep its `id`, which its pull requests and children link to.

use std::path::{Path, PathBuf};

use rusqlite::{OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};

use super::{StateError, db::State, sqlite};
use crate::{
    relations::{
        Change, ChildRecord, ChildView, EntityFacts, EntityKind, EntityOwner, EntityRef, EntityShape, EntityState,
        EntitySummary, EntityView, FoundPart, ItemId, ItemStatus, ItemView, Keeping, Kept, OwnerView, ParentKind,
        ParentRecord, ParentView, Part, Phase, PhaseRead, PullFacts, PullView, RecordedPull, RelationError,
        RelationRefusal, Repository, Source, TakenItem, TrackerItem, WorkBase, WorkRecord, WorkflowState,
        entity::BranchRelation, keep,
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
    Item { id: ItemId },
    Pull { repository: Repository, number: u64 },
}

/// Which kind of change [`Tx::last_change_at`] looks for.
#[derive(Debug, Clone, Copy)]
enum ChangeKind {
    Status,
    PullState,
}

/// A pull request as the panel's readers take it.
fn recorded(pull: PullView) -> RecordedPull {
    RecordedPull {
        repository: pull.repository,
        number: pull.number,
        url: pull.url,
        state: pull.state,
        checks: pull.checks,
    }
}

/// An `entities` row as stored.
#[derive(Debug, Clone)]
struct EntityRow {
    id: i64,
    directory: Option<String>,
    item: Option<String>,
    title: Option<String>,
    parent: Option<i64>,
    shape: Option<String>,
    plan: Option<String>,
    workflow: Option<String>,
    revision: i64,
}

const ENTITY_COLUMNS: &str = "id, directory, item, title, parent, shape, plan, workflow, revision";

impl EntityRow {
    fn read(row: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(EntityRow {
            id: row.get(0)?,
            directory: row.get(1)?,
            item: row.get(2)?,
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

    fn item_id(&self, id: &str) -> Result<ItemId> {
        ItemId::parse(id).ok_or_else(|| encoding(self.path, format!("item ID {id:?}")).into())
    }

    fn repository(&self, name: String) -> Result<Repository> {
        Repository::try_from(name).map_err(|reason| encoding(self.path, reason).into())
    }

    fn commit(self) -> Result<()> {
        self.tx.commit().map_err(|e| sqlite(self.path, e).into())
    }

    /// Saves an item's facts as last seen; a mention without a URL keeps the one known.
    fn put_item(&self, item: &TrackerItem) -> Result<()> {
        self.tx
            .execute(
                "INSERT INTO items (id, reference, title, url) VALUES (?1, ?2, ?3, ?4) \
                 ON CONFLICT (id) DO UPDATE SET reference = ?2, title = ?3, url = COALESCE(?4, url)",
                params![item.id.to_string(), item.reference, item.title, item.url],
            )
            .map_err(|e| self.sql(e))?;
        Ok(())
    }

    fn entity_where(&self, filter: &str, values: impl rusqlite::Params) -> Result<Option<EntityRow>> {
        self.tx
            .query_row(
                &format!("SELECT {ENTITY_COLUMNS} FROM entities WHERE {filter}"),
                values,
                EntityRow::read,
            )
            .optional()
            .map_err(|e| self.sql(e))
    }

    fn entity_by_id(&self, id: i64) -> Result<EntityRow> {
        self.entity_where("id = ?1", params![id])?
            .ok_or_else(|| encoding(self.path, format!("entity {id} is missing")).into())
    }

    fn entity_by_directory(&self, source: &Path, directory: &Path) -> Result<Option<EntityRow>> {
        self.entity_where(
            "source = ?1 AND directory = ?2",
            params![source.to_string_lossy(), directory.to_string_lossy()],
        )
    }

    fn entity_by_item(&self, source: &Path, item: &ItemId) -> Result<Option<EntityRow>> {
        self.entity_where(
            "source = ?1 AND item = ?2",
            params![source.to_string_lossy(), item.to_string()],
        )
    }

    fn entity(&self, source: &Path, by: &EntityRef) -> Result<EntityRow> {
        match by {
            EntityRef::Directory { directory } => self.entity_by_directory(source, directory),
            EntityRef::Item { item } => self.entity_by_item(source, item),
        }?
        .ok_or_else(|| RelationRefusal::UnknownEntity.into())
    }

    fn shape(&self, row: &EntityRow) -> Result<Option<EntityShape>> {
        row.shape
            .as_deref()
            .map(|shape| self.decode::<EntityShape>("entity shape", shape))
            .transpose()
    }

    fn kind(&self, row: &EntityRow) -> Result<Option<EntityKind>> {
        Ok(self.shape(row)?.map(|shape| shape.kind()))
    }

    /// An entity's children, planned and started, in plan order (unplanned ones last, by when they were recorded).
    fn children(&self, parent: i64) -> Result<Vec<EntityRow>> {
        let mut statement = self
            .tx
            .prepare(&format!(
                "SELECT {ENTITY_COLUMNS} FROM entities WHERE parent = ?1 ORDER BY position IS NULL, position, id"
            ))
            .map_err(|e| self.sql(e))?;
        statement
            .query_map(params![parent], EntityRow::read)
            .and_then(Iterator::collect)
            .map_err(|e| self.sql(e))
    }

    /// Keeps `new` in an item's `column` (`status`, `phase`) when [`keep`] says so, logging a change.
    fn keep_item<T>(&self, item: &ItemId, column: &str, new: Kept<T>, change: impl FnOnce(T) -> Change) -> Result<()>
    where
        T: PartialEq + Clone + Serialize + for<'de> Deserialize<'de>,
    {
        let id = item.to_string();
        let kept: Option<Option<String>> = self
            .tx
            .query_row(&format!("SELECT {column} FROM items WHERE id = ?1"), params![id], |r| {
                r.get(0)
            })
            .optional()
            .map_err(|e| self.sql(e))?;
        let Some(kept) = kept else {
            return Err(RelationRefusal::UnknownItem { item: item.clone() }.into());
        };
        let kept: Option<Kept<T>> = kept.map(|k| self.decode(column, &k)).transpose()?;
        let write = |value: &Kept<T>| -> Result<()> {
            self.tx
                .execute(
                    &format!("UPDATE items SET {column} = ?2 WHERE id = ?1"),
                    params![id, self.json(value)?],
                )
                .map_err(|e| self.sql(e))?;
            Ok(())
        };
        match keep(kept.as_ref(), new) {
            Keeping::Changed(new) => {
                write(&new)?;
                self.log(
                    &Subject::Item { id: item.clone() },
                    &change(new.value),
                    new.source,
                    new.at,
                )
            }
            Keeping::Confirmed(new) => write(&new),
            Keeping::Unchanged => Ok(()),
        }
    }

    /// Keeps `new` in a pull request's `column` (`state`, `checks`) when [`keep`] says so, logging a change. Answers
    /// the entity whose PR it is.
    fn keep_pull<T>(
        &self,
        repository: &Repository,
        number: u64,
        column: &str,
        new: Kept<T>,
        change: impl FnOnce(T) -> Change,
    ) -> Result<i64>
    where
        T: PartialEq + Clone + Serialize + for<'de> Deserialize<'de>,
    {
        let row: Option<(i64, Option<String>)> = self
            .tx
            .query_row(
                &format!("SELECT entity, {column} FROM pulls WHERE repository = ?1 AND number = ?2"),
                params![repository.as_str(), number as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        let Some((entity, kept)) = row else {
            return Err(RelationRefusal::UnknownPull {
                repository: repository.clone(),
                number,
            }
            .into());
        };
        let kept: Option<Kept<T>> = kept.map(|k| self.decode(column, &k)).transpose()?;
        let write = |value: &Kept<T>| -> Result<()> {
            self.tx
                .execute(
                    &format!("UPDATE pulls SET {column} = ?3 WHERE repository = ?1 AND number = ?2"),
                    params![repository.as_str(), number as i64, self.json(value)?],
                )
                .map_err(|e| self.sql(e))?;
            Ok(())
        };
        let subject = Subject::Pull {
            repository: repository.clone(),
            number,
        };
        match keep(kept.as_ref(), new) {
            Keeping::Changed(new) => {
                write(&new)?;
                self.log(&subject, &change(new.value), new.source, new.at)?;
            }
            Keeping::Confirmed(new) => write(&new)?,
            Keeping::Unchanged => {}
        }
        Ok(entity)
    }

    /// The entity `facts` names: the one at its directory or for its item. Refused when they're two.
    fn matching(&self, source: &Path, facts: &EntityFacts) -> Result<Option<EntityRow>> {
        let by_directory = self.entity_by_directory(source, &facts.directory)?;
        let by_item = match &facts.owner {
            EntityOwner::Tracked { item } => self.entity_by_item(source, &item.id)?,
            EntityOwner::Local { .. } => None,
        };
        match (by_directory, by_item) {
            (Some(a), Some(b)) if a.id != b.id => match &facts.owner {
                EntityOwner::Tracked { item } => Err(RelationRefusal::EntityConflict {
                    directory: facts.directory.clone(),
                    item: item.id.clone(),
                }
                .into()),
                EntityOwner::Local { .. } => Err(RelationRefusal::UnknownEntity.into()),
            },
            (_, Some(row)) | (Some(row), None) => Ok(Some(row)),
            (None, None) => Ok(None),
        }
    }

    /// The started Epic or parent Task for `item` in `source`.
    fn parent(&self, source: &Path, item: &ItemId) -> Result<EntityRow> {
        let row = self
            .entity_by_item(source, item)?
            .ok_or_else(|| RelationRefusal::UnknownParent { item: item.clone() })?;
        match self.kind(&row)? {
            Some(EntityKind::Epic | EntityKind::ParentTask) => Ok(row),
            Some(EntityKind::Task) | None => Err(RelationRefusal::ParentIsNotAParent { item: item.clone() }.into()),
        }
    }

    /// Refuses a write whose revision isn't the one stored: a started entity's writes name the revision they read, and
    /// a new or planned one's name none.
    fn check_revision(existing: Option<&EntityRow>, revision: Option<u64>) -> Result<()> {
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
        existing: Option<&EntityRow>,
        facts: &EntityFacts,
        parent: Option<i64>,
    ) -> Result<i64> {
        let (item, title) = match &facts.owner {
            EntityOwner::Tracked { item } => {
                self.put_item(item)?;
                (Some(item.id.to_string()), None)
            }
            EntityOwner::Local { title } => match facts.shape {
                EntityShape::Task { .. } => (None, Some(title.clone())),
                EntityShape::Epic { .. } | EntityShape::ParentTask { .. } => {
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
                        "UPDATE entities SET directory = ?2, item = ?3, title = ?4, parent = ?5, shape = ?6, \
                         workflow = ?7, revision = revision + 1 WHERE id = ?1",
                        params![row.id, directory, item, title, parent, shape, workflow],
                    )
                    .map_err(|e| self.sql(e))?;
                Ok(row.id)
            }
            None => {
                self.tx
                    .execute(
                        "INSERT INTO entities (source, directory, item, title, parent, shape, workflow, revision) \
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
    fn take_up(&self, session: SessionKey, item: &ItemId, at: u64) -> Result<()> {
        let latest: Option<(i64, String)> = self
            .tx
            .query_row(
                "SELECT position, item FROM session_items WHERE session = ?1 ORDER BY position DESC LIMIT 1",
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
                "INSERT INTO session_items (session, position, item, taken_at) VALUES (?1, ?2, ?3, ?4)",
                params![session as i64, position, item.to_string(), at as i64],
            )
            .map_err(|e| self.sql(e))?;
        Ok(())
    }

    /// An entity's latest recorded pull request.
    fn latest_pull(&self, entity: i64) -> Result<Option<RecordedPull>> {
        Ok(self.pull_views(entity)?.pop().map(recorded))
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

    fn item_view(&self, id: &str) -> Result<ItemView> {
        type ItemRow = (Option<String>, String, Option<String>, Option<String>, Option<String>);
        let row: Option<ItemRow> = self
            .tx
            .query_row(
                "SELECT reference, title, url, status, phase FROM items WHERE id = ?1",
                params![id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)),
            )
            .optional()
            .map_err(|e| self.sql(e))?;
        let item_id = self.item_id(id)?;
        let Some((reference, title, url, status, phase)) = row else {
            return Err(RelationRefusal::UnknownItem { item: item_id }.into());
        };
        Ok(ItemView {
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

    fn pull_views(&self, entity: i64) -> Result<Vec<PullView>> {
        let mut statement = self
            .tx
            .prepare(
                "SELECT repository, number, url, head, target, part, part_title, state, checks FROM pulls \
                 WHERE entity = ?1 ORDER BY recorded_at, rowid",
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
                    Ok(PullView {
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

    fn view(&self, row: &EntityRow) -> Result<EntityView> {
        let state = match (&row.directory, &row.shape, &row.workflow) {
            (Some(directory), Some(shape), Some(workflow)) => EntityState::Started {
                directory: PathBuf::from(directory),
                shape: self.decode("entity shape", shape)?,
                workflow: self.decode("entity workflow state", workflow)?,
                revision: row.revision as u64,
            },
            (None, None, None) => EntityState::Planned,
            (Some(_), _, _) | (None, Some(_), _) | (None, None, Some(_)) => {
                return Err(encoding(self.path, format!("entity {} is half started", row.id)).into());
            }
        };
        let owner = match (&row.item, &row.title) {
            (Some(item), None) => OwnerView::Tracked {
                item: self.item_view(item)?,
            },
            (None, Some(title)) => OwnerView::Local { title: title.clone() },
            (Some(_), Some(_)) | (None, None) => {
                return Err(encoding(self.path, format!("entity {} has no single owner", row.id)).into());
            }
        };
        let parent = match row.parent {
            Some(parent) => {
                let parent = self.entity_by_id(parent)?;
                let item = parent
                    .item
                    .as_deref()
                    .ok_or_else(|| encoding(self.path, format!("parent entity {} has no item", parent.id)))?;
                Some(ParentView {
                    kind: self
                        .kind(&parent)?
                        .ok_or_else(|| encoding(self.path, format!("parent entity {} isn't started", parent.id)))?,
                    reference: self.item_view(item)?.item.reference,
                    item: self.item_id(item)?,
                    directory: parent.directory.map(PathBuf::from),
                })
            }
            None => None,
        };
        let children = self
            .children(row.id)?
            .into_iter()
            .filter_map(|child| child.item.clone().map(|item| (item, child.directory)))
            .map(|(item, directory)| {
                Ok(ChildView {
                    item: self.item_view(&item)?,
                    directory: directory.map(PathBuf::from),
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let sessions = match &row.item {
            Some(item) => {
                let mut statement = self
                    .tx
                    .prepare(
                        "SELECT session FROM session_items WHERE item = ?1 GROUP BY session \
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
        Ok(EntityView {
            state,
            owner,
            plan: row.plan.clone(),
            parent,
            children,
            pulls: self.pull_views(row.id)?,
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
    pub fn start_entity(&self, source: &Path, facts: &EntityFacts, session: SessionKey, at: u64) -> Result<EntityView> {
        let tx = self.transaction()?;
        let existing = tx.matching(source, facts)?;
        Tx::check_revision(existing.as_ref(), facts.revision)?;
        let parent = facts.parent.as_ref().map(|item| tx.parent(source, item)).transpose()?;
        if let (Some(row), EntityOwner::Tracked { item }) = (&existing, &facts.owner)
            && row.parent != parent.as_ref().map(|p| p.id)
        {
            return Err(RelationRefusal::ItemElsewhere { item: item.id.clone() }.into());
        }
        let id = tx.write_started(source, existing.as_ref(), facts, parent.as_ref().map(|p| p.id))?;
        if let EntityOwner::Tracked { item } = &facts.owner {
            tx.take_up(session, &item.id, at)?;
        }
        let view = tx.view(&tx.entity_by_id(id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// Updates a recorded entity's facts in place (found by item, else by directory): its branch, its kind, its parent,
    /// its directory.
    pub fn change_entity(&self, source: &Path, facts: &EntityFacts) -> Result<EntityView> {
        let tx = self.transaction()?;
        let existing = match &facts.from {
            // A move that replaces its item too: the entity is the one at its current directory, and its new
            // directory and item must be no other entity's.
            Some(from) => {
                let row = tx
                    .entity_by_directory(source, from)?
                    .ok_or(RelationRefusal::UnknownEntity)?;
                match tx.matching(source, facts)? {
                    Some(other) if other.id != row.id => {
                        return Err(RelationRefusal::EntityConflict {
                            directory: facts.directory.clone(),
                            item: match &facts.owner {
                                EntityOwner::Tracked { item } => item.id.clone(),
                                EntityOwner::Local { .. } => return Err(RelationRefusal::UnknownEntity.into()),
                            },
                        }
                        .into());
                    }
                    Some(_) | None => row,
                }
            }
            None => tx.matching(source, facts)?.ok_or(RelationRefusal::UnknownEntity)?,
        };
        if existing.shape.is_none() {
            return Err(RelationRefusal::UnknownEntity.into());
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
        if let (Some(old), EntityOwner::Tracked { item }) = (&existing.item, &facts.owner)
            && *old != item.id.to_string()
        {
            tx.tx
                .execute(
                    "UPDATE session_items SET item = ?2 WHERE item = ?1",
                    params![old, item.id.to_string()],
                )
                .map_err(|e| tx.sql(e))?;
        }
        let view = tx.view(&tx.entity_by_id(id)?)?;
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
    ) -> Result<EntityView> {
        let tx = self.transaction()?;
        let row = tx
            .entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownEntity)?;
        Tx::check_revision(Some(&row), Some(revision))?;
        tx.tx
            .execute(
                "UPDATE entities SET workflow = ?2, revision = revision + 1 WHERE id = ?1",
                params![row.id, tx.json(workflow)?],
            )
            .map_err(|e| tx.sql(e))?;
        let view = tx.view(&tx.entity_by_id(row.id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// Forgets one of the entity's pull requests (the forge proved it isn't the entity's): its row and kept state go;
    /// the change log stays.
    pub fn forget_pull(
        &self,
        source: &Path,
        directory: &Path,
        repository: &Repository,
        number: u64,
    ) -> Result<EntityView> {
        let tx = self.transaction()?;
        let row = tx
            .entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownEntity)?;
        let removed = tx
            .tx
            .execute(
                "DELETE FROM pulls WHERE repository = ?1 AND number = ?2 AND entity = ?3",
                params![repository.as_str(), number as i64, row.id],
            )
            .map_err(|e| tx.sql(e))?;
        if removed == 0 {
            return Err(RelationRefusal::UnknownPull {
                repository: repository.clone(),
                number,
            }
            .into());
        }
        let view = tx.view(&row)?;
        tx.commit()?;
        Ok(view)
    }

    /// The source's started entities, by directory.
    pub fn started_entities(&self, source: &Path) -> Result<Vec<EntitySummary>> {
        let tx = self.transaction()?;
        let rows: Vec<EntityRow> = {
            let mut statement = tx
                .tx
                .prepare(&format!(
                    "SELECT {ENTITY_COLUMNS} FROM entities WHERE source = ?1 AND shape IS NOT NULL ORDER BY directory"
                ))
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![source.to_string_lossy()], EntityRow::read)
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        rows.iter()
            .map(|row| {
                let half = || encoding(self.path(), format!("entity {} is half started", row.id));
                Ok(EntitySummary {
                    directory: row.directory.clone().map(PathBuf::from).ok_or_else(half)?,
                    shape: tx.decode("entity shape", row.shape.as_deref().ok_or_else(half)?)?,
                    item: row.item.as_deref().map(|item| tx.item_id(item)).transpose()?,
                    reference: match row.item.as_deref() {
                        Some(item) => tx.item_view(item)?.item.reference,
                        None => None,
                    },
                })
            })
            .collect()
    }

    /// Sets the entity's published plan page.
    pub fn publish_plan(&self, source: &Path, directory: &Path, url: &str) -> Result<EntityView> {
        let tx = self.transaction()?;
        let row = tx
            .entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownEntity)?;
        tx.tx
            .execute("UPDATE entities SET plan = ?2 WHERE id = ?1", params![row.id, url])
            .map_err(|e| tx.sql(e))?;
        let view = tx.view(&tx.entity_by_id(row.id)?)?;
        tx.commit()?;
        Ok(view)
    }

    /// The parent's planned children, in plan order: new ones are recorded as planned, every one gets its position, and
    /// a started child keeps its state. Every child planned before must still be listed.
    pub fn plan_children(&self, source: &Path, parent: &ItemId, children: &[TrackerItem]) -> Result<EntityView> {
        let tx = self.transaction()?;
        let parent_row = tx.parent(source, parent)?;
        let planned: Vec<String> = {
            let mut statement = tx
                .tx
                .prepare("SELECT item FROM entities WHERE parent = ?1 AND position IS NOT NULL AND item IS NOT NULL")
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![parent_row.id], |r| r.get(0))
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        for item in planned {
            if !children.iter().any(|child| child.id.to_string() == item) {
                return Err(RelationRefusal::ChildMissing {
                    item: tx.item_id(&item)?,
                }
                .into());
            }
        }
        for (position, child) in children.iter().enumerate() {
            tx.put_item(child)?;
            match tx.entity_by_item(source, &child.id)? {
                Some(row) if row.parent == Some(parent_row.id) => {
                    tx.tx
                        .execute(
                            "UPDATE entities SET position = ?2 WHERE id = ?1",
                            params![row.id, position as i64],
                        )
                        .map_err(|e| tx.sql(e))?;
                }
                Some(_) => return Err(RelationRefusal::ItemElsewhere { item: child.id.clone() }.into()),
                None => {
                    tx.tx
                        .execute(
                            "INSERT INTO entities (source, item, parent, position) VALUES (?1, ?2, ?3, ?4)",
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
    pub fn record_pull(&self, source: &Path, directory: &Path, pull: &PullFacts, at: u64) -> Result<EntityView> {
        let tx = self.transaction()?;
        let row = tx
            .entity_by_directory(source, directory)?
            .ok_or(RelationRefusal::UnknownEntity)?;
        let owner: Option<i64> = tx
            .tx
            .query_row(
                "SELECT entity FROM pulls WHERE repository = ?1 AND number = ?2",
                params![pull.repository.as_str(), pull.number as i64],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| tx.sql(e))?;
        match owner {
            Some(owner) if owner == row.id => {}
            Some(_) => {
                return Err(RelationRefusal::PullElsewhere {
                    repository: pull.repository.clone(),
                    number: pull.number,
                }
                .into());
            }
            None => {
                let part = match (&pull.part, tx.kind(&row)?) {
                    (None, _) => None,
                    (Some(title), Some(EntityKind::Task)) => {
                        let last: Option<i64> = tx
                            .tx
                            .query_row("SELECT MAX(part) FROM pulls WHERE entity = ?1", params![row.id], |r| {
                                r.get(0)
                            })
                            .map_err(|e| tx.sql(e))?;
                        Some((last.unwrap_or(0) + 1, title.clone()))
                    }
                    (Some(_), Some(EntityKind::Epic | EntityKind::ParentTask) | None) => {
                        return Err(RelationRefusal::NotAPartTask.into());
                    }
                };
                tx.tx
                    .execute(
                        "INSERT INTO pulls (repository, number, entity, url, head, target, part, part_title, recorded_at) \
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
    pub fn set_item_status(&self, item: &ItemId, status: Kept<ItemStatus>) -> Result<ItemView> {
        let tx = self.transaction()?;
        tx.keep_item(item, "status", status, |status| Change::Status { status })?;
        let view = tx.item_view(&item.to_string())?;
        tx.commit()?;
        Ok(view)
    }

    /// Keeps an item's Phase (none: it shows none), logged when it changed.
    pub fn set_item_phase(&self, item: &ItemId, phase: Kept<Option<Phase>>) -> Result<ItemView> {
        let tx = self.transaction()?;
        tx.keep_item(item, "phase", phase, |phase| Change::Phase { phase })?;
        let view = tx.item_view(&item.to_string())?;
        tx.commit()?;
        Ok(view)
    }

    /// Keeps a pull request's state, logged when it changed.
    pub fn set_pull_state(&self, repository: &Repository, number: u64, state: Kept<PullState>) -> Result<PullView> {
        let tx = self.transaction()?;
        let entity = tx.keep_pull(repository, number, "state", state, |state| Change::PullState { state })?;
        let view = tx
            .pull_views(entity)?
            .into_iter()
            .find(|p| &p.repository == repository && p.number == number)
            .ok_or_else(|| encoding(self.path(), "a kept pull request is missing".into()))?;
        tx.commit()?;
        Ok(view)
    }

    /// What a live read of the tracker found about `item` at `at`: its facts as last seen (the read's URL), its Status
    /// when the tracker has one, and its Phase when it was read. Kept as `Source::Read`, logged when it changed.
    pub fn read_item(&self, item: &TrackerItem, status: Option<ItemStatus>, phase: PhaseRead, at: u64) -> Result<()> {
        let tx = self.transaction()?;
        tx.put_item(item)?;
        let kept = |value| Kept {
            value,
            source: Source::Read,
            at,
        };
        if let Some(status) = status {
            tx.keep_item(&item.id, "status", kept(status), |status| Change::Status { status })?;
        }
        match phase {
            PhaseRead::Read(phase) => {
                let new = Kept {
                    value: phase,
                    source: Source::Read,
                    at,
                };
                tx.keep_item(&item.id, "phase", new, |phase| Change::Phase { phase })?;
            }
            PhaseRead::Unread => {}
        }
        tx.commit()
    }

    /// The part PRs a live read found for `item` in `source` at `at`, in the order they shipped: each one the relations
    /// don't record becomes the next part of the item's Task (started or planned), and each one's state and checks are
    /// kept as `Source::Read`. An Epic's or a parent Task's item, or one no entity is, records nothing. Answers the PRs
    /// recorded for another entity, which are left as they are.
    pub fn read_parts(&self, source: &Path, item: &ItemId, parts: &[FoundPart], at: u64) -> Result<Vec<u64>> {
        let tx = self.transaction()?;
        let Some(row) = tx.entity_by_item(source, item)? else {
            return Ok(Vec::new());
        };
        match tx.kind(&row)? {
            Some(EntityKind::Task) => {}
            // A planned child is a Task until it starts.
            None if row.parent.is_some() => {}
            Some(EntityKind::Epic | EntityKind::ParentTask) | None => return Ok(Vec::new()),
        }
        let mut elsewhere = Vec::new();
        for part in parts {
            let owner: Option<i64> = tx
                .tx
                .query_row(
                    "SELECT entity FROM pulls WHERE repository = ?1 AND number = ?2",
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
                        .query_row("SELECT MAX(part) FROM pulls WHERE entity = ?1", params![row.id], |r| {
                            r.get(0)
                        })
                        .map_err(|e| tx.sql(e))?;
                    tx.tx
                        .execute(
                            "INSERT INTO pulls (repository, number, entity, url, head, target, part, part_title, \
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
            tx.keep_pull(&part.repository, part.number, "state", kept(part.state), |state| {
                Change::PullState { state }
            })?;
            let checks = Kept {
                value: part.checks,
                source: Source::Read,
                at,
            };
            tx.keep_pull(&part.repository, part.number, "checks", checks, |checks| {
                Change::Checks { checks }
            })?;
        }
        tx.commit()?;
        Ok(elsewhere)
    }

    /// What a live read of the forge found about `repository`'s pull requests at `at`: each one's state and checks, kept
    /// as `Source::Read` for the ones the relations record. Others are skipped.
    pub fn read_pulls(
        &self,
        repository: &Repository,
        reads: impl IntoIterator<Item = (u64, PullState, Option<Checks>)>,
        at: u64,
    ) -> Result<()> {
        let tx = self.transaction()?;
        for (number, state, checks) in reads {
            let kept = |value| Kept {
                value,
                source: Source::Read,
                at,
            };
            match tx.keep_pull(repository, number, "state", kept(state), |state| Change::PullState {
                state,
            }) {
                Ok(_) => {}
                Err(RelationError::Refused(RelationRefusal::UnknownPull { .. })) => continue,
                Err(e) => return Err(e),
            }
            let checks = Kept {
                value: checks,
                source: Source::Read,
                at,
            };
            tx.keep_pull(repository, number, "checks", checks, |checks| Change::Checks { checks })?;
        }
        tx.commit()
    }

    /// An item with its kept Status and Phase; none when the relations never saw it.
    pub fn item(&self, item: &ItemId) -> Result<Option<ItemView>> {
        let tx = self.transaction()?;
        match tx.item_view(&item.to_string()) {
            Ok(view) => Ok(Some(view)),
            Err(RelationError::Refused(RelationRefusal::UnknownItem { .. })) => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// The base branch of the work `item` names in `source`: a started Task's start, an Epic's or a parent Task's own
    /// branch (its umbrella branch, else its base), or a planned Task's parent's child base. None when no entity is that
    /// item, or a planned Task's parent has no usable base yet (an umbrella not made).
    pub fn work_base(&self, source: &Path, item: &ItemId) -> Result<Option<WorkBase>> {
        let tx = self.transaction()?;
        let Some(row) = tx.entity_by_item(source, item)? else {
            return Ok(None);
        };
        match tx.shape(&row)? {
            Some(EntityShape::Task { branch }) => Ok(Some(WorkBase::Task { branch: branch.start })),
            Some(EntityShape::Epic { branches } | EntityShape::ParentTask { branches }) => Ok(Some(WorkBase::Parent {
                branch: branches.umbrella.unwrap_or(branches.base),
            })),
            None => {
                let Some(parent) = row.parent else { return Ok(None) };
                match tx.shape(&tx.entity_by_id(parent)?)? {
                    Some(EntityShape::Epic { branches } | EntityShape::ParentTask { branches }) => {
                        let base = match branches.relation {
                            BranchRelation::Umbrella => branches.umbrella,
                            BranchRelation::None => Some(branches.base),
                        };
                        Ok(base.map(|branch| WorkBase::PlannedTask { branch }))
                    }
                    Some(EntityShape::Task { .. }) | None => Ok(None),
                }
            }
        }
    }

    /// What the relations say about the entity `item` names in `source`, for its session's context panel: its plan's
    /// page, its pull requests, and, for a parent, its children's (and their children's) in plan order, each naming its
    /// child, each once. None when no entity is that item.
    pub fn work(&self, source: &Path, item: &ItemId) -> Result<Option<WorkRecord>> {
        let tx = self.transaction()?;
        let Some(row) = tx.entity_by_item(source, item)? else {
            return Ok(None);
        };
        let pull_requests = tx.pull_views(row.id)?.into_iter().map(recorded).collect();
        let mut children = Vec::new();
        for child in tx.children(row.id)? {
            let Some(item) = child.item.as_deref() else { continue };
            children.push(ChildRecord {
                item: tx.item_view(item)?,
                pull: tx.latest_pull(child.id)?,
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
    pub fn session_items(&self, source: &Path, session: SessionKey) -> Result<Vec<TakenItem>> {
        let tx = self.transaction()?;
        let ids: Vec<String> = {
            let mut statement = tx
                .tx
                .prepare("SELECT item FROM session_items WHERE session = ?1 ORDER BY position")
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![session as i64], |r| r.get(0))
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        ids.iter()
            .map(|id| {
                let item = tx.item_view(id)?;
                let pull = match tx.entity_by_item(source, &item.item.id)? {
                    Some(row) => tx.latest_pull(row.id)?,
                    None => None,
                };
                // The PR's state change, else the item's Status change (a PR with no state logged too).
                let pull_changed = match &pull {
                    Some(pull) => tx.last_change_at(
                        &Subject::Pull {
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
                        &Subject::Item {
                            id: item.item.id.clone(),
                        },
                        ChangeKind::Status,
                    )?,
                };
                Ok(TakenItem { item, pull, changed_at })
            })
            .collect()
    }

    /// Every session's current item: the last one it took up, with its facts as last seen.
    pub fn current_items(&self) -> Result<std::collections::BTreeMap<SessionKey, TrackerItem>> {
        let tx = self.transaction()?;
        type Row = (i64, String, Option<String>, String, Option<String>);
        let rows: Vec<Row> = {
            let mut statement = tx
                .tx
                .prepare(
                    "SELECT s.session, i.id, i.reference, i.title, i.url FROM session_items s \
                     JOIN items i ON i.id = s.item \
                     WHERE s.position = (SELECT MAX(position) FROM session_items WHERE session = s.session)",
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
                        id: tx.item_id(&id)?,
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
        let rows: Vec<EntityRow> = {
            let mut statement = tx
                .tx
                .prepare(&format!(
                    "SELECT {ENTITY_COLUMNS} FROM entities WHERE source = ?1 AND shape IS NOT NULL AND item IS NOT NULL \
                     ORDER BY directory"
                ))
                .map_err(|e| tx.sql(e))?;
            statement
                .query_map(params![source.to_string_lossy()], EntityRow::read)
                .and_then(Iterator::collect)
                .map_err(|e| tx.sql(e))?
        };
        let mut parents = Vec::new();
        for row in rows {
            let kind = match tx.kind(&row)? {
                Some(EntityKind::Epic) => ParentKind::Epic,
                Some(EntityKind::ParentTask) => ParentKind::Task,
                Some(EntityKind::Task) | None => continue,
            };
            let Some(id) = row.item.as_deref() else { continue };
            let view = tx.item_view(id)?;
            let children = tx
                .children(row.id)?
                .iter()
                .filter_map(|child| child.item.as_deref())
                .map(|child| tx.item_id(child))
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
    pub fn entity_relations(&self, source: &Path, by: &EntityRef) -> Result<EntityView> {
        let tx = self.transaction()?;
        let row = tx.entity(source, by)?;
        tx.view(&row)
    }

    /// `session` takes `item` up (a session created for it), with the item's facts as last seen.
    pub fn take_up_item(&self, session: SessionKey, item: &TrackerItem, at: u64) -> Result<()> {
        let tx = self.transaction()?;
        tx.put_item(item)?;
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
        EntityKind, Lifecycle,
        entity::{Branch, BranchRelation, ParentBranches},
    };

    const SOURCE: &str = "/p/app";

    fn open(dir: &tempfile::TempDir) -> State {
        State::open(&dir.path().join("piton.db")).unwrap()
    }

    fn id(n: u64) -> ItemId {
        ItemId::GitHub {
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

    fn epic(n: u64) -> EntityFacts {
        EntityFacts {
            directory: format!("epics/{n}-e").into(),
            owner: EntityOwner::Tracked { item: item(n) },
            shape: EntityShape::Epic {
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
    fn current(state: &State, facts: EntityFacts) -> EntityFacts {
        let by = EntityRef::Directory {
            directory: facts.directory.clone(),
        };
        let revision = match state.entity_relations(Path::new(SOURCE), &by).map(|v| v.state) {
            Ok(EntityState::Started { revision, .. }) => Some(revision),
            Ok(EntityState::Planned) | Err(_) => None,
        };
        EntityFacts { revision, ..facts }
    }

    fn task(n: u64, parent: Option<u64>) -> EntityFacts {
        let start = parent.map_or("main".to_string(), |p| format!("{p}-e"));
        EntityFacts {
            directory: match parent {
                Some(p) => format!("epics/{p}-e/tasks/{n}-t").into(),
                None => format!("tasks/{n}-t").into(),
            },
            owner: EntityOwner::Tracked { item: item(n) },
            shape: EntityShape::Task {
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

    fn pull(n: u64, part: Option<&str>) -> PullFacts {
        PullFacts {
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
            .session_items(Path::new(SOURCE), session)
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

    fn child_items(view: &EntityView) -> Vec<(String, Option<PathBuf>)> {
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
        let view = state.start_entity(source, &epic(10), 1, 100).unwrap();
        assert!(matches!(view.state, EntityState::Started { ref shape, .. } if shape.kind() == EntityKind::Epic));
        assert_eq!(taken(&state, 1), ["github:o/r#10"]);

        let planned = state.plan_children(source, &id(10), &[item(12), item(11)]).unwrap();
        assert_eq!(
            child_items(&planned),
            [("github:o/r#12".into(), None), ("github:o/r#11".into(), None)]
        );

        // #11 starts in another session: the planned row becomes started, under the same parent.
        let started = state.start_entity(source, &task(11, Some(10)), 2, 200).unwrap();
        assert_eq!(
            started.parent.as_ref().map(|p| p.item.to_string()),
            Some("github:o/r#10".into())
        );
        let epic_view = state
            .entity_relations(source, &EntityRef::Item { item: id(10) })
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
            .record_pull(source, Path::new("epics/10-e/tasks/11-t"), &pull(5, None), 300)
            .unwrap();
        let again = state
            .start_entity(source, &current(&state, task(11, Some(10))), 3, 400)
            .unwrap();
        assert_eq!(again.pulls.iter().map(|p| p.number).collect::<Vec<_>>(), [5]);
        assert_eq!(again.sessions, [2, 3]);
        // The Epic started again keeps its children.
        let epic_again = state.start_entity(source, &current(&state, epic(10)), 1, 500).unwrap();
        assert_eq!(epic_again.children.len(), 3);
        assert_eq!(taken(&state, 1), ["github:o/r#10"], "already its current item");
    }

    #[test]
    fn requests_that_break_the_rules_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        state.start_entity(source, &epic(20), 1, 1).unwrap();
        state.start_entity(source, &task(30, None), 1, 1).unwrap();
        // No such parent; a parent that's a Task.
        assert_eq!(
            refusal(state.start_entity(source, &task(31, Some(99)), 1, 1)),
            RelationRefusal::UnknownParent { item: id(99) }
        );
        assert_eq!(
            refusal(state.start_entity(source, &task(31, Some(30)), 1, 1)),
            RelationRefusal::ParentIsNotAParent { item: id(30) }
        );
        // A local Epic.
        let local = EntityFacts {
            owner: EntityOwner::Local { title: "x".into() },
            directory: "epics/x".into(),
            ..epic(40)
        };
        assert_eq!(
            refusal(state.start_entity(source, &local, 1, 1)),
            RelationRefusal::LocalNotTask
        );
        // A child planned under #10 started under #20.
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        assert_eq!(
            refusal(state.start_entity(source, &task(11, Some(20)), 1, 1)),
            RelationRefusal::ItemElsewhere { item: id(11) }
        );
        assert_eq!(
            refusal(state.plan_children(source, &id(20), &[item(11)])),
            RelationRefusal::ItemElsewhere { item: id(11) }
        );
        // A directory that's one entity's and an item that's another's.
        let crossed = EntityFacts {
            directory: "tasks/30-t".into(),
            ..epic(10)
        };
        assert_eq!(
            refusal(state.change_entity(source, &crossed)),
            RelationRefusal::EntityConflict {
                directory: "tasks/30-t".into(),
                item: id(10)
            }
        );
        // Parts on an Epic; a PR another entity has; unknown things.
        assert_eq!(
            refusal(state.record_pull(source, Path::new("epics/10-e"), &pull(1, Some("p")), 1)),
            RelationRefusal::NotAPartTask
        );
        state
            .record_pull(source, Path::new("tasks/30-t"), &pull(2, None), 1)
            .unwrap();
        assert!(matches!(
            refusal(state.record_pull(source, Path::new("epics/10-e"), &pull(2, None), 1)),
            RelationRefusal::PullElsewhere { number: 2, .. }
        ));
        assert_eq!(
            refusal(state.record_pull(source, Path::new("tasks/nope"), &pull(3, None), 1)),
            RelationRefusal::UnknownEntity
        );
        let status = Kept {
            value: ItemStatus::Lifecycle {
                lifecycle: Lifecycle::Done,
            },
            source: Source::Read,
            at: 1,
        };
        assert_eq!(
            refusal(state.set_item_status(&id(99), status)),
            RelationRefusal::UnknownItem { item: id(99) }
        );
        // Another source sees none of it.
        assert_eq!(
            refusal(state.entity_relations(Path::new("/p/other"), &EntityRef::Item { item: id(10) })),
            RelationRefusal::UnknownEntity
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
        state.start_entity(source, &task(30, None), 1, 1).unwrap();
        state
            .record_pull(source, Path::new("tasks/30-t"), &pull(7, Some("First")), 1)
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
        assert!(elsewhere.is_empty());
        let view = state
            .entity_relations(source, &EntityRef::Item { item: id(30) })
            .unwrap();
        let parts: Vec<_> = view
            .pulls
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
            view.pulls
                .iter()
                .all(|p| p.checks.as_ref().map(|k| k.value) == Some(Some(Checks::Passing)))
        );
        // Read again: nothing new.
        state
            .read_parts(source, &id(30), &[found(9, PullState::Merged)], 60)
            .unwrap();
        let view = state
            .entity_relations(source, &EntityRef::Item { item: id(30) })
            .unwrap();
        assert_eq!(view.pulls.len(), 3);
        assert_eq!(view.pulls[2].state.as_ref().map(|k| k.value), Some(PullState::Merged));

        // A planned Task records its parts too; another entity's PR stays where it is.
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        let elsewhere = state
            .read_parts(
                source,
                &id(11),
                &[found(9, PullState::Merged), found(12, PullState::Open)],
                70,
            )
            .unwrap();
        assert_eq!(elsewhere, [9]);
        let work = state.work(source, &id(10)).unwrap().unwrap();
        assert_eq!(work.children[0].pull.as_ref().map(|p| p.number), Some(12));
        let task = state
            .entity_relations(source, &EntityRef::Item { item: id(30) })
            .unwrap();
        assert_eq!(task.pulls.len(), 3, "#9 stays the started Task's");

        // An Epic's item, and one no entity is, record nothing.
        state
            .read_parts(source, &id(10), &[found(20, PullState::Open)], 80)
            .unwrap();
        state
            .read_parts(source, &id(99), &[found(21, PullState::Open)], 80)
            .unwrap();
        let epic = state
            .entity_relations(source, &EntityRef::Item { item: id(10) })
            .unwrap();
        assert!(epic.pulls.is_empty());
    }

    /// A Task changes shape, parent, and directory in place: its PRs follow it.
    #[test]
    fn changes_keep_the_entity() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_entity(source, &task(30, None), 1, 1).unwrap();
        state
            .record_pull(source, Path::new("tasks/30-t"), &pull(7, Some("First")), 1)
            .unwrap();
        state
            .record_pull(source, Path::new("tasks/30-t"), &pull(8, Some("Second")), 2)
            .unwrap();
        let view = state
            .record_pull(source, Path::new("tasks/30-t"), &pull(8, Some("Second")), 3)
            .unwrap();
        assert_eq!(
            view.pulls
                .iter()
                .map(|p| (p.number, p.part.clone().map(|p| (p.order, p.title))))
                .collect::<Vec<_>>(),
            [(7, Some((1, "First".into()))), (8, Some((2, "Second".into())))],
            "the same PR again is a no-op"
        );
        // It becomes a parent Task, then joins an Epic under a moved directory.
        let parent_task = EntityFacts {
            shape: EntityShape::ParentTask {
                branches: ParentBranches {
                    base: "main".into(),
                    umbrella: None,
                    relation: BranchRelation::None,
                },
            },
            ..task(30, None)
        };
        state
            .change_entity(source, &current(&state, parent_task.clone()))
            .unwrap();
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        let moved = EntityFacts {
            directory: "epics/10-e/tasks/30-t".into(),
            parent: Some(id(10)),
            ..current(&state, parent_task)
        };
        let view = state.change_entity(source, &moved).unwrap();
        assert_eq!(view.pulls.len(), 2);
        assert!(
            matches!(&view.state, EntityState::Started { directory, .. } if directory == Path::new("epics/10-e/tasks/30-t"))
        );
        assert_eq!(view.parent.map(|p| p.item), Some(id(10)));
        let epic = state
            .entity_relations(source, &EntityRef::Item { item: id(10) })
            .unwrap();
        assert_eq!(
            child_items(&epic),
            [("github:o/r#30".into(), Some("epics/10-e/tasks/30-t".into()))]
        );
        // Its own item can't be its parent.
        let own = EntityFacts {
            parent: Some(id(30)),
            ..current(&state, moved)
        };
        assert_eq!(
            refusal(state.change_entity(source, &own)),
            RelationRefusal::ParentIsNotAParent { item: id(30) }
        );
        let view = state
            .publish_plan(source, Path::new("epics/10-e/tasks/30-t"), "https://p")
            .unwrap();
        assert_eq!(view.plan.as_deref(), Some("https://p"));
        // A local Task.
        let local = EntityFacts {
            owner: EntityOwner::Local { title: "Mine".into() },
            directory: "tasks/20261208-mine".into(),
            ..task(40, None)
        };
        let view = state.start_entity(source, &local, 1, 1).unwrap();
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
        let revision = |view: &EntityView| match &view.state {
            EntityState::Started { revision, workflow, .. } => (*revision, workflow.clone()),
            EntityState::Planned => panic!("not started"),
        };
        let started = state.start_entity(source, &task(30, None), 1, 1).unwrap();
        assert_eq!(revision(&started), (1, workflow("task")));

        let updated = state.set_workflow(source, directory, 1, &workflow("bugfix")).unwrap();
        assert_eq!(revision(&updated), (2, workflow("bugfix")));
        assert_eq!(
            refusal(state.set_workflow(source, directory, 1, &workflow("chore"))),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        // entity_changed and entity_started again: a stale or missing revision is refused, nothing changes.
        let stale = EntityFacts {
            revision: Some(1),
            ..task(30, None)
        };
        assert_eq!(
            refusal(state.change_entity(source, &stale)),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        assert_eq!(
            refusal(state.start_entity(source, &stale, 1, 1)),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        assert_eq!(
            refusal(state.start_entity(source, &task(30, None), 1, 1)),
            RelationRefusal::StaleState { revision: Some(2) }
        );
        let view = state
            .entity_relations(
                source,
                &EntityRef::Directory {
                    directory: directory.into(),
                },
            )
            .unwrap();
        assert_eq!(revision(&view), (2, workflow("bugfix")));
        // A new entity names no revision.
        assert_eq!(
            refusal(state.start_entity(
                source,
                &EntityFacts {
                    revision: Some(1),
                    ..task(31, None)
                },
                1,
                1
            )),
            RelationRefusal::StaleState { revision: None }
        );
        // A planned child starts with none, and a write of a planned one is unknown.
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        let started = state.start_entity(source, &task(11, Some(10)), 1, 1).unwrap();
        assert_eq!(revision(&started).0, 1);
        state.plan_children(source, &id(10), &[item(11), item(12)]).unwrap();
        assert_eq!(
            refusal(state.change_entity(source, &task(12, Some(10)))),
            RelationRefusal::UnknownEntity
        );
    }

    /// A Linear Task becomes an Epic on a new Project: a new directory and a new item, the same record.
    #[test]
    fn a_move_from_its_directory_replaces_the_item_and_keeps_the_record() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        let started = state.start_entity(source, &task(30, None), 4, 1).unwrap();
        let revision = match started.state {
            EntityState::Started { revision, .. } => revision,
            EntityState::Planned => panic!("not started"),
        };
        let project = ItemId::LinearProject { id: "p".into() };
        let converted = EntityFacts {
            directory: "epics/20261002-t".into(),
            owner: EntityOwner::Tracked {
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
            refusal(state.change_entity(
                source,
                &EntityFacts {
                    from: None,
                    ..converted.clone()
                }
            )),
            RelationRefusal::UnknownEntity
        );
        let view = state.change_entity(source, &converted).unwrap();
        assert!(
            matches!(&view.state, EntityState::Started { directory, .. } if directory == Path::new("epics/20261002-t"))
        );
        assert_eq!(view.sessions, [4], "the record kept the session that took the Task up");
        let by_item = state
            .entity_relations(source, &EntityRef::Item { item: project })
            .unwrap();
        assert_eq!(by_item.sessions, view.sessions);
        // A target another entity has is refused.
        state.start_entity(source, &task(31, None), 4, 1).unwrap();
        let onto = EntityFacts {
            directory: "tasks/31-t".into(),
            from: Some("epics/20261002-t".into()),
            revision: Some(revision + 1),
            ..converted
        };
        assert!(matches!(
            refusal(state.change_entity(source, &onto)),
            RelationRefusal::EntityConflict { .. }
        ));
    }

    #[test]
    fn forgets_a_pull_request_and_lists_started_entities() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        state.plan_children(source, &id(10), &[item(11)]).unwrap();
        state.start_entity(source, &task(30, None), 1, 1).unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        state
            .record_pull(source, Path::new("tasks/30-t"), &pull(7, None), 1)
            .unwrap();
        state
            .set_pull_state(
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
            refusal(state.forget_pull(source, Path::new("epics/10-e"), &repository, 7)),
            RelationRefusal::UnknownPull { number: 7, .. }
        ));
        let view = state
            .forget_pull(source, Path::new("tasks/30-t"), &repository, 7)
            .unwrap();
        assert!(view.pulls.is_empty());
        assert_eq!(
            state
                .changes(&Subject::Pull {
                    repository: repository.clone(),
                    number: 7
                })
                .len(),
            1,
            "the log stays"
        );
        assert!(matches!(
            refusal(state.forget_pull(source, Path::new("tasks/30-t"), &repository, 7)),
            RelationRefusal::UnknownPull { number: 7, .. }
        ));

        let listed = state.started_entities(source).unwrap();
        assert_eq!(
            listed
                .iter()
                .map(|e| (e.directory.clone(), e.shape.kind(), e.item.clone()))
                .collect::<Vec<_>>(),
            [
                (PathBuf::from("epics/10-e"), EntityKind::Epic, Some(id(10))),
                (PathBuf::from("tasks/30-t"), EntityKind::Task, Some(id(30)))
            ],
            "the planned child isn't listed"
        );
        assert!(state.started_entities(Path::new("/elsewhere")).unwrap().is_empty());
    }

    /// State: a tool's intent at once, a read that confirms it, a read that corrects it, each logged once.
    #[test]
    fn kept_state_and_its_log() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        let source = Path::new(SOURCE);
        state.start_entity(source, &task(30, None), 4, 1).unwrap();
        let status = |lifecycle, source, at| Kept {
            value: ItemStatus::Lifecycle { lifecycle },
            source,
            at,
        };
        let intent = Source::Intent { session: 4 };
        state
            .set_item_status(&id(30), status(Lifecycle::InReview, intent, 10))
            .unwrap();
        state
            .set_item_status(&id(30), status(Lifecycle::InReview, intent, 11))
            .unwrap();
        let confirmed = state
            .set_item_status(&id(30), status(Lifecycle::InReview, Source::Read, 12))
            .unwrap();
        assert_eq!(confirmed.status, Some(status(Lifecycle::InReview, Source::Read, 12)));
        let corrected = state
            .set_item_status(
                &id(30),
                Kept {
                    value: ItemStatus::Unmapped { name: "QA".into() },
                    source: Source::Read,
                    at: 13,
                },
            )
            .unwrap();
        assert_eq!(
            corrected.status.map(|k| k.value),
            Some(ItemStatus::Unmapped { name: "QA".into() })
        );
        let phase = |phase, at| Kept {
            value: phase,
            source: intent,
            at,
        };
        state
            .set_item_phase(&id(30), phase(Some(Phase::SelfReview), 14))
            .unwrap();
        let view = state.set_item_phase(&id(30), phase(None, 15)).unwrap();
        assert_eq!(view.phase, Some(phase(None, 15)));
        assert_eq!(
            state.changes(&Subject::Item { id: id(30) }),
            [
                (
                    Change::Status {
                        status: ItemStatus::Lifecycle {
                            lifecycle: Lifecycle::InReview
                        }
                    },
                    intent
                ),
                (
                    Change::Status {
                        status: ItemStatus::Unmapped { name: "QA".into() }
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
            .record_pull(source, Path::new("tasks/30-t"), &pull(5, None), 1)
            .unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        let pull_state = |state, source, at| Kept {
            value: state,
            source,
            at,
        };
        state
            .set_pull_state(&repository, 5, pull_state(PullState::Open, intent, 20))
            .unwrap();
        let merged = state
            .set_pull_state(&repository, 5, pull_state(PullState::Merged, Source::Read, 21))
            .unwrap();
        assert_eq!(merged.state, Some(pull_state(PullState::Merged, Source::Read, 21)));
        assert_eq!(
            state.changes(&Subject::Pull {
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
            refusal(state.set_pull_state(&repository, 6, pull_state(PullState::Open, intent, 1))),
            RelationRefusal::UnknownPull { number: 6, .. }
        ));
    }

    /// A session's items in the order it took them up; the current one again adds nothing, an earlier one is appended.
    #[test]
    fn sessions_take_items_up_in_order() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        state.take_up_item(9, &item(1), 1).unwrap();
        state.take_up_item(9, &item(1), 2).unwrap();
        state.take_up_item(9, &item(2), 3).unwrap();
        state.take_up_item(9, &item(1), 4).unwrap();
        state.take_up_item(8, &item(2), 5).unwrap();
        assert_eq!(taken(&state, 9), ["github:o/r#1", "github:o/r#2", "github:o/r#1"]);
        // The item's facts as last seen: a mention with a URL keeps it, a later one without it keeps it too.
        state
            .take_up_item(
                8,
                &TrackerItem {
                    url: Some("https://u".into()),
                    title: "Renamed".into(),
                    ..item(2)
                },
                6,
            )
            .unwrap();
        state.take_up_item(8, &item(3), 7).unwrap();
        state.take_up_item(8, &item(2), 8).unwrap();
        let tx = state.transaction().unwrap();
        let seen = tx.item_view("github:o/r#2").unwrap();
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
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        state
            .plan_children(source, &id(10), &[item(11), item(12), item(13)])
            .unwrap();
        state.start_entity(source, &task(12, Some(10)), 1, 2).unwrap();
        let parent_task = EntityFacts {
            directory: "epics/10-e/tasks/13-p".into(),
            owner: EntityOwner::Tracked { item: item(13) },
            shape: EntityShape::ParentTask {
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
        state.start_entity(source, &parent_task, 1, 3).unwrap();
        state.plan_children(source, &id(13), &[item(14)]).unwrap();
        state.start_entity(source, &task(30, None), 1, 4).unwrap();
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
        no_umbrella.shape = EntityShape::Epic {
            branches: ParentBranches {
                base: "main".into(),
                umbrella: None,
                relation: BranchRelation::Umbrella,
            },
        };
        state.change_entity(source, &no_umbrella).unwrap();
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
        let subtask = EntityFacts {
            directory: "epics/10-e/tasks/13-p/tasks/14-t".into(),
            ..task(14, Some(13))
        };
        state.start_entity(source, &subtask, 1, 5).unwrap();
        let task_dir = Path::new("epics/10-e/tasks/12-t");
        state
            .record_pull(source, task_dir, &pull(40, Some("First")), 10)
            .unwrap();
        state.record_pull(source, task_dir, &pull(45, None), 11).unwrap();
        state
            .record_pull(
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
                    c.pull.as_ref().map(|p| p.number)
                ))
                .collect::<Vec<_>>(),
            [("#11".into(), None), ("#12".into(), Some(45)), ("#13".into(), None)]
        );
        let parent_task = state.work(source, &id(13)).unwrap().unwrap();
        assert_eq!(
            parent_task
                .children
                .iter()
                .map(|c| c.pull.as_ref().map(|p| p.number))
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
        state.start_entity(source, &task(1, None), 7, 10).unwrap();
        state
            .record_pull(source, Path::new("tasks/1-t"), &pull(5, None), 11)
            .unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        let intent = Source::Intent { session: 7 };
        state
            .set_pull_state(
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
            .set_pull_state(
                &repository,
                5,
                Kept {
                    value: PullState::Merged,
                    source: Source::Read,
                    at: 20,
                },
            )
            .unwrap();
        state.start_entity(source, &task(2, None), 7, 30).unwrap();
        state
            .set_item_status(
                &id(2),
                Kept {
                    value: ItemStatus::Lifecycle {
                        lifecycle: Lifecycle::InProgress,
                    },
                    source: intent,
                    at: 31,
                },
            )
            .unwrap();
        // #2's PR was recorded with no state ever logged: its Status change is the time.
        state
            .record_pull(source, Path::new("tasks/2-t"), &pull(6, None), 32)
            .unwrap();
        state.take_up_item(7, &item(3), 40).unwrap();
        state.take_up_item(8, &item(2), 50).unwrap();

        let items = state.session_items(source, 7).unwrap();
        let shown: Vec<_> = items
            .iter()
            .map(|t| {
                (
                    t.item.item.id.to_string(),
                    t.pull.as_ref().map(|p| p.number),
                    t.changed_at,
                )
            })
            .collect();
        assert_eq!(
            shown,
            [
                ("github:o/r#1".to_string(), Some(5), Some(20)),
                ("github:o/r#2".to_string(), Some(6), Some(31)),
                ("github:o/r#3".to_string(), None, None),
            ]
        );
        assert_eq!(
            items[0].pull.as_ref().and_then(|p| p.state.as_ref()).map(|k| k.value),
            Some(PullState::Merged)
        );
        assert!(
            state.session_items(Path::new("/p/other"), 7).unwrap()[0].pull.is_none(),
            "another source"
        );

        let current = state.current_items().unwrap();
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
            .set_item_phase(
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
        let in_review = ItemStatus::Lifecycle {
            lifecycle: Lifecycle::InReview,
        };
        state
            .read_item(&read, Some(in_review.clone()), PhaseRead::Read(None), 10)
            .unwrap();
        let kept = state.item(&id(12)).unwrap().unwrap();
        assert_eq!(kept.item.url.as_deref(), Some("https://github.com/o/r/issues/12"));
        assert_eq!(
            kept.status.as_ref().map(|k| (&k.value, k.source)),
            Some((&in_review, Source::Read))
        );
        assert_eq!(kept.phase.as_ref().map(|k| k.value), Some(None), "the board cleared it");
        let subject = Subject::Item { id: id(12) };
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
        state.read_item(&read, Some(in_review), PhaseRead::Unread, 20).unwrap();
        assert_eq!(state.changes(&subject).len(), 3);
        assert_eq!(state.item(&id(12)).unwrap().unwrap().status.map(|k| k.at), Some(20));

        state
            .record_pull(source, Path::new("epics/10-e/tasks/12-t"), &pull(40, None), 1)
            .unwrap();
        let repository = Repository::try_from("o/r".to_string()).unwrap();
        state
            .read_pulls(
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
            state.changes(&Subject::Pull { repository, number: 40 }),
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
