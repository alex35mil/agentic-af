//! The workers the daemon made (`workers`): each clone by path, with its source, the item it's for, and its base
//! branch. The daemon writes a row when it creates a worker and removes it when it deletes one; a worker's item and
//! base are read from here (`project::worker` takes the rows), never from its Git config.

use std::path::Path;

use rusqlite::{Connection, params};

use super::{StateError, db::State, sqlite};
use crate::relations::WorkerRow;

impl State {
    /// Saves a worker, replacing a row for its path (a folder made again after a removal the daemon didn't see).
    pub fn put_worker(&self, worker: &WorkerRow) -> Result<(), StateError> {
        self.conn()
            .execute(
                "INSERT INTO workers (path, source, item, base, created_at) VALUES (?1, ?2, ?3, ?4, ?5) \
                 ON CONFLICT (path) DO UPDATE SET source = ?2, item = ?3, base = ?4, created_at = ?5",
                params![
                    worker.path.to_string_lossy(),
                    worker.source.to_string_lossy(),
                    worker.item,
                    worker.base,
                    worker.created_at as i64
                ],
            )
            .map_err(|source| sqlite(self.path(), source))?;
        Ok(())
    }

    /// Forgets a worker. Whether there was one.
    pub fn delete_worker(&self, path: &Path) -> Result<bool, StateError> {
        self.conn()
            .execute("DELETE FROM workers WHERE path = ?1", params![path.to_string_lossy()])
            .map(|n| n > 0)
            .map_err(|source| sqlite(self.path(), source))
    }

    /// `source`'s workers, by path.
    pub fn workers(&self, source: &Path) -> Result<Vec<WorkerRow>, StateError> {
        workers(self.conn(), self.path(), source)
    }
}

/// `source`'s worker rows on `conn` (the database at `path`), by path.
pub(super) fn workers(conn: &Connection, path: &Path, source: &Path) -> Result<Vec<WorkerRow>, StateError> {
    let mut statement = conn
        .prepare("SELECT path, source, item, base, created_at FROM workers WHERE source = ?1 ORDER BY path")
        .map_err(|e| sqlite(path, e))?;
    statement
        .query_map(params![source.to_string_lossy()], |row| {
            Ok(WorkerRow {
                path: std::path::PathBuf::from(row.get::<_, String>(0)?),
                source: std::path::PathBuf::from(row.get::<_, String>(1)?),
                item: row.get(2)?,
                base: row.get(3)?,
                created_at: row.get::<_, i64>(4)? as u64,
            })
        })
        .and_then(Iterator::collect)
        .map_err(|e| sqlite(path, e))
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    #[test]
    fn workers_are_put_and_removed() {
        let dir = tempfile::tempdir().unwrap();
        let state = State::open(&dir.path().join("piton.db")).unwrap();
        let row = |name: &str, item: Option<&str>| WorkerRow {
            path: PathBuf::from(format!("/p/app.workers/{name}")),
            source: "/p/app".into(),
            item: item.map(str::to_string),
            base: "main".into(),
            created_at: 7,
        };
        state.put_worker(&row("b", None)).unwrap();
        state.put_worker(&row("a", Some("github:o/r#1"))).unwrap();
        assert_eq!(
            state.workers(Path::new("/p/app")).unwrap(),
            [row("a", Some("github:o/r#1")), row("b", None)]
        );
        assert_eq!(state.workers(Path::new("/p/other")).unwrap(), []);
        assert!(state.delete_worker(Path::new("/p/app.workers/a")).unwrap());
        assert!(!state.delete_worker(Path::new("/p/app.workers/a")).unwrap());
        assert_eq!(state.workers(Path::new("/p/app")).unwrap(), [row("b", None)]);
        drop(state);
        assert_eq!(
            super::super::read_workers(&dir.path().join("piton.db"), Path::new("/p/app")).unwrap(),
            [row("b", None)],
            "read-only, as `piton worker info` reads them"
        );
        assert_eq!(
            super::super::read_workers(&dir.path().join("none.db"), Path::new("/p/app")).unwrap(),
            [],
            "no database: no rows"
        );
    }
}
