//! Piton sessions in the state database: their records (`sessions`), their draft text (`drafts`), and the projects
//! sessions were created in (`projects`). Rows decode into the session's types at this boundary; a value this binary
//! doesn't know is a typed encoding error.

use std::path::{Path, PathBuf};

use rusqlite::params;

use super::{StateError, db::State, sqlite};
use crate::{
    launch::LaunchMode,
    relations::TrackerItem,
    session::{Draft, DraftKey, Placement, Record, SessionKey},
};

/// The longest draft text kept, in bytes.
pub const DRAFT_LIMIT: usize = 256 * 1024;

/// A draft over [`DRAFT_LIMIT`].
#[derive(Debug, thiserror::Error)]
#[error("the draft is {size} bytes; the limit is {limit}")]
pub struct DraftTooLarge {
    pub size: usize,
    pub limit: usize,
}

/// A project sessions were created in, and when last.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecentProject {
    pub source: PathBuf,
    pub last_used: u64,
}

const COLUMNS: &str = "key, project, mode, title, item, placement, created_at, updated_at, message_at";

impl State {
    fn encoding(&self, reason: String) -> StateError {
        StateError::Encoding {
            path: self.path().to_path_buf(),
            reason,
        }
    }

    fn json<T: serde::Serialize>(&self, value: &T) -> Result<String, StateError> {
        serde_json::to_string(value).map_err(|e| self.encoding(e.to_string()))
    }

    /// Saves `record`, replacing the one with its key.
    pub fn put_session(&self, record: &Record) -> Result<(), StateError> {
        let item = record.item.as_ref().map(|i| self.json(i)).transpose()?;
        self.conn()
            .execute(
                &format!(
                    "INSERT INTO sessions ({COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9) \
                     ON CONFLICT (key) DO UPDATE SET project = ?2, mode = ?3, title = ?4, item = ?5, placement = ?6, \
                     created_at = ?7, updated_at = ?8, message_at = ?9"
                ),
                params![
                    record.key as i64,
                    record.project.to_string_lossy(),
                    mode_name(record.mode),
                    record.title,
                    item,
                    self.json(&record.placement)?,
                    record.created_at as i64,
                    record.updated_at as i64,
                    record.message_at.map(|t| t as i64),
                ],
            )
            .map_err(|source| sqlite(self.path(), source))?;
        Ok(())
    }

    /// Every saved session.
    pub fn sessions(&self) -> Result<Vec<Record>, StateError> {
        let path = self.path();
        let mut statement = self
            .conn()
            .prepare(&format!("SELECT {COLUMNS} FROM sessions ORDER BY key"))
            .map_err(|source| sqlite(path, source))?;
        let rows: Vec<Row> = statement
            .query_map([], Row::read)
            .and_then(Iterator::collect)
            .map_err(|source| sqlite(path, source))?;
        rows.into_iter().map(|row| self.decode(row)).collect()
    }

    /// Forgets a session, its draft, and the items it took up.
    pub fn delete_session(&self, key: SessionKey) -> Result<(), StateError> {
        let conn = self.conn();
        conn.execute("DELETE FROM drafts WHERE session = ?1", params![key as i64])
            .and_then(|_| {
                conn.execute(
                    "DELETE FROM session_tracker_items WHERE session = ?1",
                    params![key as i64],
                )
            })
            .and_then(|_| conn.execute("DELETE FROM sessions WHERE key = ?1", params![key as i64]))
            .map_err(|source| sqlite(self.path(), source))?;
        Ok(())
    }

    /// The largest saved session key: new keys start above it, so a key is never reused.
    pub fn max_session_key(&self) -> Result<Option<SessionKey>, StateError> {
        self.conn()
            .query_row("SELECT MAX(key) FROM sessions", [], |row| row.get::<_, Option<i64>>(0))
            .map(|key| key.map(|k| k as SessionKey))
            .map_err(|source| sqlite(self.path(), source))
    }

    /// Saves `draft`, replacing the one with its key (and the session's other draft, when it's a session's).
    pub fn put_draft(&self, draft: &Draft) -> Result<(), StateError> {
        let session = draft.target.session().map(|key| key as i64);
        let conn = self.conn();
        if let Some(session) = session {
            conn.execute(
                "DELETE FROM drafts WHERE session = ?1 AND key != ?2",
                params![session, draft.key.as_str()],
            )
            .map_err(|source| sqlite(self.path(), source))?;
        }
        conn.execute(
            "INSERT INTO drafts (key, text, images, target, session, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6) \
             ON CONFLICT (key) DO UPDATE SET text = ?2, images = ?3, target = ?4, session = ?5, updated_at = ?6",
            params![
                draft.key.as_str(),
                draft.text,
                self.json(&draft.images)?,
                self.json(&draft.target)?,
                session,
                draft.updated_at as i64
            ],
        )
        .map_err(|source| sqlite(self.path(), source))?;
        Ok(())
    }

    pub fn delete_draft(&self, key: &DraftKey) -> Result<(), StateError> {
        self.conn()
            .execute("DELETE FROM drafts WHERE key = ?1", params![key.as_str()])
            .map_err(|source| sqlite(self.path(), source))?;
        Ok(())
    }

    /// Every saved draft.
    pub fn drafts(&self) -> Result<Vec<Draft>, StateError> {
        let path = self.path();
        let mut statement = self
            .conn()
            .prepare("SELECT key, text, images, target, updated_at FROM drafts ORDER BY key")
            .map_err(|source| sqlite(path, source))?;
        let rows: Vec<(String, String, String, String, i64)> = statement
            .query_map([], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?))
            })
            .and_then(Iterator::collect)
            .map_err(|source| sqlite(path, source))?;
        rows.into_iter()
            .map(|(key, text, images, target, updated_at)| {
                Ok(Draft {
                    key: DraftKey::parse(&key).ok_or_else(|| self.encoding(format!("draft key {key:?}")))?,
                    text,
                    images: serde_json::from_str(&images).map_err(|e| self.encoding(format!("draft images: {e}")))?,
                    target: serde_json::from_str(&target).map_err(|e| self.encoding(format!("draft target: {e}")))?,
                    updated_at: updated_at as u64,
                })
            })
            .collect()
    }

    /// Records that a session was created in `source` now.
    pub fn use_project(&self, source: &Path, at: u64) -> Result<(), StateError> {
        self.conn()
            .execute(
                "INSERT INTO projects (source, last_used) VALUES (?1, ?2) \
                 ON CONFLICT (source) DO UPDATE SET last_used = ?2",
                params![source.to_string_lossy(), at as i64],
            )
            .map_err(|source| sqlite(self.path(), source))?;
        Ok(())
    }

    /// The `limit` most recently used projects, newest first.
    pub fn recent_projects(&self, limit: usize) -> Result<Vec<RecentProject>, StateError> {
        let path = self.path();
        let mut statement = self
            .conn()
            .prepare("SELECT source, last_used FROM projects ORDER BY last_used DESC, source LIMIT ?1")
            .map_err(|source| sqlite(path, source))?;
        statement
            .query_map(params![limit as i64], |row| {
                Ok(RecentProject {
                    source: PathBuf::from(row.get::<_, String>(0)?),
                    last_used: row.get::<_, i64>(1)? as u64,
                })
            })
            .and_then(Iterator::collect)
            .map_err(|source| sqlite(path, source))
    }

    fn decode(&self, row: Row) -> Result<Record, StateError> {
        let placement: Placement =
            serde_json::from_str(&row.placement).map_err(|e| self.encoding(format!("session state: {e}")))?;
        let item: Option<TrackerItem> = row
            .item
            .map(|item| serde_json::from_str(&item))
            .transpose()
            .map_err(|e| self.encoding(format!("session item: {e}")))?;
        let mode = match row.mode.as_str() {
            "sandbox" => LaunchMode::Sandbox,
            "host" => LaunchMode::Host,
            other => return Err(self.encoding(format!("session mode {other:?}"))),
        };
        Ok(Record {
            key: row.key as SessionKey,
            project: PathBuf::from(row.project),
            mode,
            title: row.title,
            item,
            placement,
            created_at: row.created_at as u64,
            updated_at: row.updated_at as u64,
            message_at: row.message_at.map(|t| t as u64),
        })
    }
}

fn mode_name(mode: LaunchMode) -> &'static str {
    match mode {
        LaunchMode::Sandbox => "sandbox",
        LaunchMode::Host => "host",
    }
}

/// A `sessions` row as stored.
struct Row {
    key: i64,
    project: String,
    mode: String,
    title: Option<String>,
    item: Option<String>,
    placement: String,
    created_at: i64,
    updated_at: i64,
    message_at: Option<i64>,
}

impl Row {
    fn read(row: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(Row {
            key: row.get(0)?,
            project: row.get(1)?,
            mode: row.get(2)?,
            title: row.get(3)?,
            item: row.get(4)?,
            placement: row.get(5)?,
            created_at: row.get(6)?,
            updated_at: row.get(7)?,
            message_at: row.get(8)?,
        })
    }
}

/// Checks a draft's size before it's saved.
pub fn check_draft(text: &str) -> Result<(), DraftTooLarge> {
    match text.len() > DRAFT_LIMIT {
        true => Err(DraftTooLarge {
            size: text.len(),
            limit: DRAFT_LIMIT,
        }),
        false => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::{Lifecycle, PendingWorkerStatus, Run, Step, StepError, WorkerPlacement};

    fn open(dir: &tempfile::TempDir) -> State {
        State::open(&dir.path().join("piton.db")).unwrap()
    }

    fn record(key: SessionKey, placement: Placement) -> Record {
        Record {
            key,
            project: "/p/app".into(),
            mode: LaunchMode::Host,
            title: Some("Fix login".into()),
            item: Some(TrackerItem {
                id: "github:o/r#1".parse().unwrap(),
                reference: Some("#1".into()),
                title: "Fix login".into(),
                url: None,
            }),
            placement,
            created_at: 5,
            updated_at: 6,
            message_at: None,
        }
    }

    #[test]
    fn sessions_round_trip_in_every_placement_and_keys_grow() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        assert_eq!(state.max_session_key().unwrap(), None);
        let file = PathBuf::from("/s/a.jsonl");
        let placements = [
            Placement::Source {
                lifecycle: Lifecycle::Live { file: file.clone() },
            },
            Placement::Source {
                lifecycle: Lifecycle::Failed {
                    run: Run::First {
                        file: Some(file.clone()),
                        choice: crate::pi::models::ModelChoice::new(
                            Some(crate::pi::models::ModelRef::new("faux", "faux-1")),
                            Some(crate::pi::models::ThinkingLevel::Minimal),
                        ),
                    },
                    step: Step::Prompt,
                    error: StepError::Prompt { message: "no".into() },
                },
            },
            Placement::Worker {
                worker: WorkerPlacement::Pending {
                    status: PendingWorkerStatus::Failed {
                        step: Step::Worker,
                        error: StepError::Interrupted { step: Step::Worker },
                    },
                    choice: Default::default(),
                },
            },
            Placement::Worker {
                worker: WorkerPlacement::Active {
                    name: "fix".into(),
                    lifecycle: Lifecycle::Creating {
                        run: Run::Resume { file: file.clone() },
                        step: Step::Launch,
                    },
                },
            },
            Placement::Worker {
                worker: WorkerPlacement::Archived {
                    name: "fix".into(),
                    file,
                },
            },
        ];
        let saved: Vec<Record> = placements
            .into_iter()
            .enumerate()
            .map(|(key, placement)| record(key as SessionKey + 1, placement))
            .map(|mut record| {
                // Some with their conversation's last message time, some without.
                record.message_at = (record.key % 2 == 0).then_some(1_700_000_000_000 + record.key);
                record
            })
            .collect();
        for record in &saved {
            state.put_session(record).unwrap();
        }
        assert_eq!(state.sessions().unwrap(), saved);
        assert_eq!(state.max_session_key().unwrap(), Some(5));
        let draft = |key: &str, text: &str, target| Draft {
            key: DraftKey::parse(key).unwrap(),
            text: text.into(),
            images: vec![crate::session::attachments::Attachment {
                id: "a1".into(),
                mime_type: crate::session::attachments::ImageType::Png,
                size: 3,
            }],
            target,
            updated_at: 9,
        };
        let new = draft(
            "n1",
            "half a thought",
            crate::session::DraftTarget::NewSession {
                project: "/p/app".into(),
                checkout: crate::session::NewCheckout::NewWorker,
                mode: LaunchMode::Sandbox,
                item: None,
                choice: Default::default(),
            },
        );
        let session = |key| crate::session::DraftTarget::Session { session: key };
        state.put_draft(&new).unwrap();
        state.put_draft(&draft("s1", "composer", session(1))).unwrap();
        // A session has one draft: another key for it replaces the first.
        state.put_draft(&draft("s2", "composer again", session(1))).unwrap();
        assert_eq!(
            state.drafts().unwrap(),
            vec![new.clone(), draft("s2", "composer again", session(1))]
        );
        state.delete_draft(&new.key).unwrap();
        state.delete_session(1).unwrap();
        assert_eq!(state.sessions().unwrap(), saved[1..]);
        assert_eq!(state.drafts().unwrap(), vec![]);
    }

    #[test]
    fn an_unknown_state_is_an_encoding_error() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        state
            .put_session(&record(
                1,
                Placement::Source {
                    lifecycle: Lifecycle::Stopped {
                        file: "/s.jsonl".into(),
                    },
                },
            ))
            .unwrap();
        state
            .conn()
            .execute("UPDATE sessions SET placement = '{\"kind\":\"zombie\"}'", [])
            .unwrap();
        assert!(matches!(state.sessions(), Err(StateError::Encoding { .. })));
    }

    #[test]
    fn recent_projects_newest_first() {
        let dir = tempfile::tempdir().unwrap();
        let state = open(&dir);
        state.use_project(Path::new("/a"), 1).unwrap();
        state.use_project(Path::new("/b"), 2).unwrap();
        state.use_project(Path::new("/a"), 3).unwrap();
        let recent: Vec<_> = state
            .recent_projects(10)
            .unwrap()
            .into_iter()
            .map(|p| p.source)
            .collect();
        assert_eq!(recent, [PathBuf::from("/a"), PathBuf::from("/b")]);
        assert_eq!(state.recent_projects(1).unwrap().len(), 1);
    }

    #[test]
    fn drafts_are_bounded() {
        assert!(check_draft("short").is_ok());
        assert!(matches!(
            check_draft(&"x".repeat(DRAFT_LIMIT + 1)),
            Err(DraftTooLarge { limit: DRAFT_LIMIT, .. })
        ));
    }
}
