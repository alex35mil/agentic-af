//! piton's configuration: the only code that reads or writes its files. Everything else (the daemon, the apps through
//! it, and the pi package and Neovim plugin through `piton config`) uses this module's API.
//!
//! - [`model`]: what configuration is, with no I/O: where files live, which levels apply to a workspace, each table's
//!   schema, scope, checks, and merge rule, and the daemon's options.
//! - [`read`]: files into the model: one file's parts, a chain merged per part, the global tier's tables.
//! - [`write`]: the model into files: changes kept in a person's layout, to the right file, checked before writing.
//! - [`check`]: read-only diagnostics beyond errors.
//!
//! Each `.piton/` level and the global tier has one `config.toml` and its `config.local.toml` (this machine's values,
//! never shared), read in that order; `mcp[.local].json` and `policies.md` stay separate files.

mod check;
mod model;

/// The tables' schemas, for code that reads a resolved table (the tracker reader).
pub mod tables {
    pub use super::model::tables::{forge, integration, tracker};
}
mod read;
mod write;

use std::path::PathBuf;

#[cfg(test)]
pub use self::model::{
    client as model_client_file_for_tests,
    client::ColumnWidth,
    keyboard::{
        ACTIONS as KEYBOARD_ACTIONS, CONTEXTS as KEYBOARD_CONTEXTS, KEYS as KEY_NAMES, Modifier,
        ROW_KINDS as KEYBOARD_ROW_KINDS,
    },
    level::LevelKind,
    tables::{SandboxTable, TrustTable},
    theme as theme_value,
};
#[cfg(test)]
pub use self::read::resolve::McpServer;
pub use self::{
    check::portability::warnings as portability_warnings,
    model::{
        client::{AppearanceGroup, Device, DeviceSection, PerDevice, SessionCards, SessionWidget, SessionWidgets},
        daemon::{
            Build, DaemonConfig, IntegrationChoice, IntegrationConfig, TailnetConfig, Zones, ZonesConfig,
            default_socket,
        },
        duration::{ConfigDuration, Timeout},
        grants::{GrantEntry, GrantFilter, Grants},
        key::Location,
        keyboard::{Binding, BlockDevice, ContextName, KeySequence, KeymapBlock},
        paths::{AGENTS_DIR, LOCAL_DIR, PITON_DIR, Paths, Scope, Sharing, expand_home, home},
        tables::{
            AllGrant, ClaudeCodeOptions, ClaudeLogin, CommandGrant, CommandPattern, CommandRuntime, Effect, FileAccess,
            Grant, GrantEntries, Listed, NetworkTarget, Origin, PathKey, PermissionMode, Preset, Profile, Reconfirm,
            ServiceKey, ServiceName, Silence, SilenceTarget, WorkerPermission, WorkerPermissions, Workflows,
        },
        theme::{
            Catalog as ThemeCatalog, CornerStyle, ResolvedTheme, ThemeSummary, contrast::check as check_contrast,
            resolve as resolve_theme,
        },
    },
    read::{
        global::{
            GlobalConfig, GlobalResolved, client, daemon, daemon_lenient, global, global_candidates, host, own_files,
            resolve_global, themes, themes_dir,
        },
        parse::validate_table,
        resolve::{
            LaunchConfig, Resolved, ResolvedMcp, Role, RoleOff, Runtime, TrustInputs, launch_levels, resolve,
            resolve_launch, resolve_workflows, trust_inputs,
        },
    },
    write::{
        edit::{EditError, Placement},
        file::{ConfigFile, KeyChange, KeyPath, WriteLevel, set_global},
        keymap::{BindingChange, BindingEdit, BlockTarget, edit_keymap},
    },
};

/// Why configuration can't be used.
#[derive(Debug, thiserror::Error)]
pub enum ConfigError {
    #[error("can't read {path}: {source}")]
    Read { path: PathBuf, source: std::io::Error },
    /// A value the file's schema refuses, with where it is when that's known (a whole-file syntax error carries toml's
    /// own message with its line instead).
    #[error("invalid {path}: {}{reason}", located(.at))]
    Invalid {
        path: PathBuf,
        at: Option<Location>,
        reason: String,
    },
    #[error("{path}: `{key}` belongs in a project's .piton/, not the global tier")]
    ProjectOnly { path: PathBuf, key: String },
    /// A secret, in a file that isn't `config.local.toml`.
    #[error("{path}: `{key}` belongs in config.local.toml, which isn't committed")]
    LocalOnly { path: PathBuf, key: String },
    /// A key the user sets for themselves (one that loosens the sandbox, a personal value), in a project's
    /// `config.toml`, which travels with the repository.
    #[error(
        "{path}: `{key}` can't be set in a project's config.toml, which travels with the repository; set it in that \
         folder's config.local.toml or the global config.toml"
    )]
    NotInProjectConfig { path: PathBuf, key: String },
    #[error("{path}: `{key}` {reason}")]
    Conflict { path: PathBuf, key: String, reason: String },
}

impl ConfigError {
    /// An invalid file, with no location in it.
    pub fn invalid(path: impl Into<PathBuf>, reason: impl Into<String>) -> Self {
        ConfigError::Invalid {
            path: path.into(),
            at: None,
            reason: reason.into(),
        }
    }
}

/// `line 4, tracker.provider: ` before a message, or nothing.
fn located(at: &Option<Location>) -> String {
    match at {
        Some(at) => format!("{at}: "),
        None => String::new(),
    }
}
