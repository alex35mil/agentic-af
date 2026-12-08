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
        Change, ChildView, EntityFacts, EntityKind, EntityOwner, EntityRef, EntityShape, EntityState, EntityView,
        ItemId, ItemStatus, ItemView, Keeping, Kept, OwnerView, ParentView, Part, Phase, PullFacts, PullView,
        RelationError, RelationRefusal, Repository, Source, TrackerItem, keep,
    },
    session::{SessionKey, context::PullState},
};

type Result<T> = std::result::Result<T, RelationError>;

/// What a `state_changes` row is about.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Subject {
    Item { id: ItemId },
    Pull { repository: Repository, number: u64 },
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
}

const ENTITY_COLUMNS: &str = "id, directory, item, title, parent, shape, plan";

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

    fn kind(&self, row: &EntityRow) -> Result<Option<EntityKind>> {
        row.shape
            .as_deref()
            .map(|shape| self.decode::<EntityShape>("entity shape", shape).map(|s| s.kind()))
            .transpose()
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

    /// Writes a started entity's facts: a new row, or `existing` updated in place (its `id` kept). The parent is
    /// checked by the caller.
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
        let directory = facts.directory.to_string_lossy();
        match existing {
            Some(row) => {
                self.tx
                    .execute(
                        "UPDATE entities SET directory = ?2, item = ?3, title = ?4, parent = ?5, shape = ?6 WHERE id = ?1",
                        params![row.id, directory, item, title, parent, shape],
                    )
                    .map_err(|e| self.sql(e))?;
                Ok(row.id)
            }
            None => {
                self.tx
                    .execute(
                        "INSERT INTO entities (source, directory, item, title, parent, shape) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                        params![source.to_string_lossy(), directory, item, title, parent, shape],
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
        let state = match (&row.directory, &row.shape) {
            (Some(directory), Some(shape)) => EntityState::Started {
                directory: PathBuf::from(directory),
                shape: self.decode("entity shape", shape)?,
            },
            (None, None) => EntityState::Planned,
            (Some(_), None) | (None, Some(_)) => {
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
                    item: self.item_id(item)?,
                    directory: parent.directory.map(PathBuf::from),
                })
            }
            None => None,
        };
        let children: Vec<EntityRow> = {
            let mut statement = self
                .tx
                .prepare(&format!(
                    "SELECT {ENTITY_COLUMNS} FROM entities WHERE parent = ?1 ORDER BY position IS NULL, position, id"
                ))
                .map_err(|e| self.sql(e))?;
            statement
                .query_map(params![row.id], EntityRow::read)
                .and_then(Iterator::collect)
                .map_err(|e| self.sql(e))?
        };
        let children = children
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
        let existing = tx.matching(source, facts)?.ok_or(RelationRefusal::UnknownEntity)?;
        let parent = facts.parent.as_ref().map(|item| tx.parent(source, item)).transpose()?;
        if let (Some(parent), Some(item)) = (&parent, &facts.parent)
            && parent.id == existing.id
        {
            return Err(RelationRefusal::ParentIsNotAParent { item: item.clone() }.into());
        }
        let id = tx.write_started(source, Some(&existing), facts, parent.as_ref().map(|p| p.id))?;
        let view = tx.view(&tx.entity_by_id(id)?)?;
        tx.commit()?;
        Ok(view)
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
        self.set_item_field(item, "status", status, |status| Change::Status { status })
    }

    /// Keeps an item's Phase (none: it shows none), logged when it changed.
    pub fn set_item_phase(&self, item: &ItemId, phase: Kept<Option<Phase>>) -> Result<ItemView> {
        self.set_item_field(item, "phase", phase, |phase| Change::Phase { phase })
    }

    fn set_item_field<T>(
        &self,
        item: &ItemId,
        column: &str,
        new: Kept<T>,
        change: impl FnOnce(T) -> Change,
    ) -> Result<ItemView>
    where
        T: PartialEq + Clone + Serialize + for<'de> Deserialize<'de>,
    {
        let tx = self.transaction()?;
        let id = item.to_string();
        let kept: Option<Option<String>> = tx
            .tx
            .query_row(&format!("SELECT {column} FROM items WHERE id = ?1"), params![id], |r| {
                r.get(0)
            })
            .optional()
            .map_err(|e| tx.sql(e))?;
        let Some(kept) = kept else {
            return Err(RelationRefusal::UnknownItem { item: item.clone() }.into());
        };
        let kept: Option<Kept<T>> = kept.map(|k| tx.decode(column, &k)).transpose()?;
        let write = |value: &Kept<T>| -> Result<()> {
            tx.tx
                .execute(
                    &format!("UPDATE items SET {column} = ?2 WHERE id = ?1"),
                    params![id, tx.json(value)?],
                )
                .map_err(|e| tx.sql(e))?;
            Ok(())
        };
        match keep(kept.as_ref(), new) {
            Keeping::Changed(new) => {
                write(&new)?;
                tx.log(
                    &Subject::Item { id: item.clone() },
                    &change(new.value),
                    new.source,
                    new.at,
                )?;
            }
            Keeping::Confirmed(new) => write(&new)?,
            Keeping::Unchanged => {}
        }
        let view = tx.item_view(&id)?;
        tx.commit()?;
        Ok(view)
    }

    /// Keeps a pull request's state, logged when it changed.
    pub fn set_pull_state(&self, repository: &Repository, number: u64, state: Kept<PullState>) -> Result<PullView> {
        let tx = self.transaction()?;
        let row: Option<(i64, Option<String>)> = tx
            .tx
            .query_row(
                "SELECT entity, state FROM pulls WHERE repository = ?1 AND number = ?2",
                params![repository.as_str(), number as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|e| tx.sql(e))?;
        let Some((entity, kept)) = row else {
            return Err(RelationRefusal::UnknownPull {
                repository: repository.clone(),
                number,
            }
            .into());
        };
        let kept: Option<Kept<PullState>> = kept.map(|k| tx.decode("pull state", &k)).transpose()?;
        let write = |value: &Kept<PullState>| -> Result<()> {
            tx.tx
                .execute(
                    "UPDATE pulls SET state = ?3 WHERE repository = ?1 AND number = ?2",
                    params![repository.as_str(), number as i64, tx.json(value)?],
                )
                .map_err(|e| tx.sql(e))?;
            Ok(())
        };
        match keep(kept.as_ref(), state) {
            Keeping::Changed(new) => {
                write(&new)?;
                let subject = Subject::Pull {
                    repository: repository.clone(),
                    number,
                };
                tx.log(&subject, &Change::PullState { state: new.value }, new.source, new.at)?;
            }
            Keeping::Confirmed(new) => write(&new)?,
            Keeping::Unchanged => {}
        }
        let view = tx
            .pull_views(entity)?
            .into_iter()
            .find(|p| &p.repository == repository && p.number == number)
            .ok_or_else(|| encoding(self.path(), "a kept pull request is missing".into()))?;
        tx.commit()?;
        Ok(view)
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

    /// The items `session` took up, in order: the last is its current one.
    #[cfg(test)]
    pub fn session_items(&self, session: SessionKey) -> std::result::Result<Vec<String>, StateError> {
        let mut statement = self
            .conn()
            .prepare("SELECT item FROM session_items WHERE session = ?1 ORDER BY position")
            .map_err(|e| sqlite(self.path(), e))?;
        statement
            .query_map(params![session as i64], |r| r.get(0))
            .and_then(Iterator::collect)
            .map_err(|e| sqlite(self.path(), e))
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
        }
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
        assert_eq!(state.session_items(1).unwrap(), ["github:o/r#10"]);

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
        let again = state.start_entity(source, &task(11, Some(10)), 3, 400).unwrap();
        assert_eq!(again.pulls.iter().map(|p| p.number).collect::<Vec<_>>(), [5]);
        assert_eq!(again.sessions, [2, 3]);
        // The Epic started again keeps its children.
        let epic_again = state.start_entity(source, &epic(10), 1, 500).unwrap();
        assert_eq!(epic_again.children.len(), 3);
        assert_eq!(
            state.session_items(1).unwrap(),
            ["github:o/r#10"],
            "already its current item"
        );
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
        state.change_entity(source, &parent_task).unwrap();
        state.start_entity(source, &epic(10), 1, 1).unwrap();
        let moved = EntityFacts {
            directory: "epics/10-e/tasks/30-t".into(),
            parent: Some(id(10)),
            ..parent_task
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
            ..moved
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
        assert_eq!(
            state.session_items(9).unwrap(),
            ["github:o/r#1", "github:o/r#2", "github:o/r#1"]
        );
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
        assert!(state.session_items(9).unwrap().is_empty());
        assert_eq!(state.session_items(8).unwrap().len(), 3);
    }
}
