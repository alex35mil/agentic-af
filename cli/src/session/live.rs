//! A live pi as the daemon reports it: to the CLI (`piton ls`, `piton worker ls`) and, as a session's `live` state, to
//! the apps.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::launch::LaunchMode;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveInfo {
    /// piton's session key: the Piton session's, or a bare pi's (one `piton attach` launched).
    pub key: u64,
    /// pi's current session id and file (they change on `new_session` / `switch_session`).
    pub id: Option<String>,
    pub file: Option<String>,
    pub workspace: PathBuf,
    /// What `workspace` is: a project's own checkout, or a worker of one. The apps group sessions by project.
    #[serde(rename = "checkout")]
    pub relation: crate::project::Relation,
    pub mode: LaunchMode,
    pub status: SessionStatus,
    pub clients: usize,
    pub pid: Option<u32>,
    /// The session name, or the first line of the first user message.
    pub title: Option<String>,
}

impl LiveInfo {
    /// What the session list adds for a live session: what its pi is doing now.
    pub fn state(&self) -> LiveState {
        LiveState {
            status: self.status,
            clients: self.clients,
            pid: self.pid,
            pi_id: self.id.clone(),
            pi_file: self.file.clone(),
        }
    }
}

/// A live session's pi, in the session list.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveState {
    pub status: SessionStatus,
    pub clients: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pi_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pi_file: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionStatus {
    Idle,
    Working,
    NeedsInput,
    Stopping,
}
