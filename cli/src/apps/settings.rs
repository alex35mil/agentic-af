//! The settings list the apps show and change: keys of the global tier's files (configuration). One catalog says, for
//! each key, which file it lives in (its scope), its type, whether a change applies to the next launch or needs a
//! restart, and whether the apps may change it. Reads and writes go through [`crate::config`]; this module only
//! describes the list.

use std::collections::BTreeMap;

use serde::Serialize;
use serde_json::{Value, json};

use crate::config::{
    DaemonConfig, Device, DeviceSection, EditError, GlobalConfig, KeyChange, Paths, PerDevice, Placement, Resolved,
    Scope, Sharing,
};

/// When a changed value takes effect.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Applies {
    /// At once, or for the next launch.
    Live,
    /// When the daemon restarts.
    Restart,
}

/// The value's shape, for validating a change and for the apps' controls.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ValueType {
    Bool,
    Text,
    TextList,
    Integer,
    /// A length of time as text (`"10s"`); `"never"` too when `never`.
    Duration {
        never: bool,
    },
    Choice {
        options: &'static [&'static str],
    },
    /// Several of the listed options.
    ChoiceList {
        options: &'static [&'static str],
    },
    /// A table of keys (paths, hosts, names) to one of the listed values: one row per entry.
    Map {
        values: &'static [&'static str],
    },
    /// The session's widgets: a list of the listed names, each once, each its name or a table with its `name` and
    /// options (`extended`).
    SessionWidgets {
        names: &'static [&'static str],
    },
}

#[derive(Debug)]
pub struct Entry {
    /// The key as written in its file (`stop.kill_after` is `[stop] kill_after`).
    pub key: &'static str,
    /// The file family it lives in.
    pub scope: Scope,
    pub value_type: ValueType,
    pub applies: Applies,
    /// `socket` is a test and development override the apps don't change.
    pub editable: bool,
    /// The value when no file sets it, from the daemon's defaults.
    default: fn(&DaemonConfig) -> Value,
}

const fn entry_of(
    scope: Scope,
    key: &'static str,
    value_type: ValueType,
    applies: Applies,
    default: fn(&DaemonConfig) -> Value,
) -> Entry {
    Entry {
        key,
        scope,
        value_type,
        applies,
        editable: true,
        default,
    }
}

const fn host(
    key: &'static str,
    value_type: ValueType,
    applies: Applies,
    default: fn(&DaemonConfig) -> Value,
) -> Entry {
    entry_of(Scope::Host, key, value_type, applies, default)
}

const fn project(key: &'static str, value_type: ValueType, default: fn(&DaemonConfig) -> Value) -> Entry {
    entry_of(Scope::Project, key, value_type, Applies::Live, default)
}

fn empty(_: &DaemonConfig) -> Value {
    json!([])
}

fn null(_: &DaemonConfig) -> Value {
    Value::Null
}

use Applies::{Live, Restart};
use ValueType::{Bool, Integer, Text, TextList};

const DURATION: ValueType = ValueType::Duration { never: false };

/// The values of `[sandbox.filesystem]`.
const FILE_ACCESS: &[&str] = &["read", "write", "deny"];
/// The values of every other `[sandbox]` map.
const EFFECTS: &[&str] = &["allow", "deny"];

fn empty_map(_: &DaemonConfig) -> Value {
    json!({})
}

pub static CATALOG: &[Entry] = &[
    host("keep_awake", Bool, Live, |c| json!(c.keep_awake)),
    host("roots", TextList, Live, empty),
    host("favorites", TextList, Live, empty),
    host("approval_timeout", ValueType::Duration { never: true }, Live, |c| {
        json!(c.approval_timeout)
    }),
    Entry {
        key: "socket",
        scope: Scope::Host,
        value_type: Text,
        applies: Restart,
        editable: false,
        default: |c| json!(c.socket),
    },
    host("log", Text, Restart, |c| json!(c.log)),
    host("pi.command", TextList, Live, |c| json!(c.pi.command)),
    host("pi.args", TextList, Live, |c| json!(c.pi.args)),
    host("env.login_shell", Bool, Restart, |c| json!(c.env.login_shell)),
    host("stop.terminate_after", DURATION, Live, |c| {
        json!(c.stop.terminate_after)
    }),
    host("stop.kill_after", DURATION, Live, |c| json!(c.stop.kill_after)),
    // The widgets' bars, in percent; the file's check keeps each in 1...100 and warning below danger.
    host("zones.window.warning", Integer, Live, |c| json!(c.zones.window.warning)),
    host("zones.window.danger", Integer, Live, |c| json!(c.zones.window.danger)),
    host("zones.limits.warning", Integer, Live, |c| json!(c.zones.limits.warning)),
    host("zones.limits.danger", Integer, Live, |c| json!(c.zones.limits.danger)),
    // Unset (`null`): used when installed. See `crate::integrations`.
    host("integrations.mise.enabled", Bool, Restart, null),
    host("integrations.mise.command", TextList, Restart, |c| {
        json!(c.integrations.mise.command)
    }),
    host("integrations.fnox.enabled", Bool, Restart, null),
    host("integrations.fnox.command", TextList, Restart, |c| {
        json!(c.integrations.fnox.command)
    }),
    host("integrations.tailscale.enabled", Bool, Restart, null),
    host("integrations.tailscale.command", TextList, Restart, |c| {
        json!(c.integrations.tailscale.command)
    }),
    host("integrations.tailscale.port", Integer, Restart, |c| {
        json!(c.integrations.tailnet.port)
    }),
    host("integrations.tailscale.heartbeat", DURATION, Restart, |c| {
        json!(c.integrations.tailnet.heartbeat)
    }),
    host("integrations.tailscale.retry", DURATION, Restart, |c| {
        json!(c.integrations.tailnet.retry)
    }),
    host(
        "debugging.log_level",
        ValueType::Choice {
            options: &["info", "debug"],
        },
        Live,
        |c| json!(c.logging.mode),
    ),
    // Unset (`null`): the built-in theme, the system's appearance, the theme's palettes and fonts.
    entry_of(Scope::Client, "appearance.theme", Text, Live, null),
    entry_of(
        Scope::Client,
        "appearance.mode",
        ValueType::Choice {
            options: &["system", "light", "dark"],
        },
        Live,
        |_| json!("system"),
    ),
    entry_of(Scope::Client, "appearance.light_palette", Text, Live, null),
    entry_of(Scope::Client, "appearance.dark_palette", Text, Live, null),
    // The user's fonts: overrides of the font tokens for every theme.
    entry_of(Scope::Client, TEXT_FONT, Text, Live, null),
    entry_of(Scope::Client, CODE_FONT, Text, Live, null),
    // The corner style and each style's sizes: overrides of the shape tokens for every theme. Unset: the theme's.
    entry_of(
        Scope::Client,
        CORNER_STYLE,
        ValueType::Choice {
            options: &crate::config::CornerStyle::NAMES,
        },
        Live,
        null,
    ),
    entry_of(Scope::Client, CORNER_ROUND_S, Integer, Live, null),
    entry_of(Scope::Client, CORNER_ROUND_M, Integer, Live, null),
    entry_of(Scope::Client, CORNER_ROUND_L, Integer, Live, null),
    entry_of(Scope::Client, CORNER_CHAMFER_S, Integer, Live, null),
    entry_of(Scope::Client, CORNER_CHAMFER_M, Integer, Live, null),
    entry_of(Scope::Client, CORNER_CHAMFER_L, Integer, Live, null),
    // Unset (`null`): the apps' default width. The range is the file's check (`ColumnWidth::RANGE`).
    entry_of(Scope::Client, COLUMN_MAX_WIDTH, Integer, Live, null),
    entry_of(
        Scope::Client,
        SESSION_CARDS,
        ValueType::Choice {
            options: &crate::config::SessionCards::NAMES,
        },
        Live,
        // Unset (`null`): the apps' normal cards.
        null,
    ),
    // Unset (`null`): every widget, in the apps' order; none extended.
    entry_of(
        Scope::Client,
        SESSION_WIDGETS,
        ValueType::SessionWidgets {
            names: &crate::config::SessionWidget::NAMES,
        },
        Live,
        null,
    ),
    project(
        "sandbox.presets",
        ValueType::ChoiceList {
            options: &crate::config::Preset::NAMES,
        },
        empty,
    ),
    project(
        "sandbox.profile",
        ValueType::Choice {
            options: &["strict", "standard", "yolo"],
        },
        |_| json!("standard"),
    ),
    // Unset (`null`): the profile's value.
    project("sandbox.allow_tcp_listening", Bool, null),
    project("sandbox.allow_git_control_files", Bool, null),
    project("sandbox.allow_launching_apps", Bool, null),
    project("sandbox.filesystem", ValueType::Map { values: FILE_ACCESS }, empty_map),
    project(
        "sandbox.network.connections",
        ValueType::Map { values: EFFECTS },
        empty_map,
    ),
    project(
        "sandbox.network.unix_socket_connections",
        ValueType::Map { values: EFFECTS },
        empty_map,
    ),
    project(
        "sandbox.network.unix_socket_bindings",
        ValueType::Map { values: EFFECTS },
        empty_map,
    ),
    project("sandbox.macos.services", ValueType::Map { values: EFFECTS }, empty_map),
    // Not `sandbox.silence`: its entries are tables (`{ target, process }`), edited in the file; a notice names each.
    project("workers.skip", TextList, empty),
    project("workers.permissions.create_by_agent", WORKER_PERMISSION, ask),
    project("workers.permissions.delete_by_agent", WORKER_PERMISSION, ask),
    project("workers.permissions.protected_files_update", WORKER_PERMISSION, ask),
    // Unset (`null`): pi's default model.
    project("models.titles", Text, null),
];

/// The text font override's key: a token's key is quoted.
pub const TEXT_FONT: &str = "appearance.tokens.\"font.body.family\"";
/// The code font override's key.
pub const CODE_FONT: &str = "appearance.tokens.\"font.mono.family\"";
/// The corner style override's key.
pub const CORNER_STYLE: &str = "appearance.tokens.\"shape.corner\"";
/// Each corner style's size overrides' keys: a control's, an overlay's, a panel's.
pub const CORNER_ROUND_S: &str = "appearance.tokens.\"corner.round.s\"";
pub const CORNER_ROUND_M: &str = "appearance.tokens.\"corner.round.m\"";
pub const CORNER_ROUND_L: &str = "appearance.tokens.\"corner.round.l\"";
pub const CORNER_CHAMFER_S: &str = "appearance.tokens.\"corner.chamfer.s\"";
pub const CORNER_CHAMFER_M: &str = "appearance.tokens.\"corner.chamfer.m\"";
pub const CORNER_CHAMFER_L: &str = "appearance.tokens.\"corner.chamfer.l\"";

/// The conversation column's maximum width.
pub const COLUMN_MAX_WIDTH: &str = "layout.column_max_width";
/// The session list's card density.
pub const SESSION_CARDS: &str = "layout.session_cards";
/// The session's widgets, in order, with their options.
pub const SESSION_WIDGETS: &str = "session.widgets";

/// A `[workers.permissions]` key: unset asks.
const WORKER_PERMISSION: ValueType = ValueType::Choice {
    options: &["ask", "allow", "deny"],
};

fn ask(_: &DaemonConfig) -> Value {
    json!("ask")
}

/// The entry for `key` in `scope`.
pub fn entry(scope: Scope, key: &str) -> Option<&'static Entry> {
    CATALOG.iter().find(|entry| entry.scope == scope && entry.key == key)
}

/// One setting as the apps see it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SettingInfo {
    pub key: &'static str,
    pub scope: Scope,
    /// The value in effect: the file's (for a client setting, on the connection's device), else the default.
    pub value: Value,
    /// Where the value is set.
    pub location: Location,
    pub value_type: ValueType,
    pub applies: AppliesInfo,
    pub editable: bool,
    /// Something the user should fix, shown with the setting: an integration enabled but not installed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
}

/// Where a setting's value is set: which file of its scope's pair, or which device sections of the client file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Location {
    /// A host or project setting: the file of the pair that sets it; `None` when neither does (the default applies).
    File { placement: Option<Sharing> },
    /// A client setting: the value of every section the file sets, and the one in effect on the connection's device
    /// (`None`: no section applies, the default does).
    Devices {
        sections: BTreeMap<DeviceSection, Value>,
        section: Option<DeviceSection>,
    },
}

/// When a change takes effect, and for a restart-only key whether it changed since the daemon started.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AppliesInfo {
    Live,
    Restart { pending: bool },
}

/// A setting's identity in the list: its scope and key.
type Id = (Scope, &'static str);

/// What the files said at the last good read, and why they can't be used now if they can't.
#[derive(Debug)]
pub struct Snapshot {
    /// Values as the files set them (a client setting with its device sections), else the default.
    values: BTreeMap<Id, Value>,
    placements: BTreeMap<Id, Option<Sharing>>,
    /// Restart-only values the daemon started with.
    started: BTreeMap<Id, Value>,
    /// Warnings by setting: each enabled integration that isn't installed, on its `enabled` key; a `socket` a release build
    /// ignores.
    warnings: BTreeMap<Id, String>,
    /// The client file's keymap blocks at the last good read.
    pub keyboard_shortcuts: Vec<crate::config::KeymapBlock>,
    /// The client file's `[appearance]` at the last good read: the theme selection and overrides.
    appearance: crate::config::AppearanceGroup,
    /// The themes at the last good read of `themes/`.
    themes: crate::config::ThemeCatalog,
    /// Why some file's latest version can't be used (its values are the last good ones).
    pub error: Option<String>,
}

impl Snapshot {
    /// Reads the global files as the daemon starts. `integrations` is each integration's state the daemon decided at
    /// start.
    pub fn new(paths: &Paths, integrations: &crate::integrations::Integrations) -> Self {
        let mut snapshot = Self {
            values: BTreeMap::new(),
            placements: BTreeMap::new(),
            started: BTreeMap::new(),
            warnings: integration_warnings(integrations),
            keyboard_shortcuts: Vec::new(),
            appearance: crate::config::AppearanceGroup::default(),
            themes: crate::config::ThemeCatalog::built_in(),
            error: None,
        };
        snapshot.reload(paths);
        snapshot.started = snapshot.restart_values();
        snapshot
    }

    fn restart_values(&self) -> BTreeMap<Id, Value> {
        CATALOG
            .iter()
            .filter(|entry| entry.applies == Restart)
            .filter_map(|entry| {
                let id = (entry.scope, entry.key);
                self.values.get(&id).map(|value| (id, value.clone()))
            })
            .collect()
    }

    /// Rereads the global files. Each scope's file is read on its own: one that can't be used keeps its last good
    /// values and says why; the others update.
    pub fn reload(&mut self, paths: &Paths) {
        let GlobalConfig { host, client, project } = crate::config::global(paths);
        let defaults = DaemonConfig::defaults(paths.clone());
        // A release build ignores the host file's `socket`: the row keeps the file's value and says so.
        let socket_note = host
            .as_ref()
            .ok()
            .and_then(|host| DaemonConfig::new(host, paths.clone()).ignored_socket_note());
        match socket_note {
            Some(note) => self.warnings.insert((Scope::Host, "socket"), note),
            None => self.warnings.remove(&(Scope::Host, "socket")),
        };
        let mut errors = Vec::new();
        if let Ok(client) = &client {
            self.keyboard_shortcuts = client.keyboard.shortcuts.clone();
            self.appearance = client.appearance.clone();
        }
        match crate::config::themes(paths) {
            Ok(themes) => self.themes = themes,
            Err(e) => errors.push(e.to_string()),
        }
        let scopes: [(Scope, Result<Value, String>); 3] = [
            (
                Scope::Host,
                host.map(|host| file_value(&host)).map_err(|e| e.to_string()),
            ),
            (
                Scope::Client,
                client.map(|client| file_value(&client)).map_err(|e| e.to_string()),
            ),
            (Scope::Project, project_value(project)),
        ];
        for (scope, value) in scopes {
            let placements = paths.global_files(scope).read().map_err(|e| e.to_string());
            match (value, placements) {
                (Ok(value), Ok(placements)) => {
                    for entry in CATALOG.iter().filter(|entry| entry.scope == scope) {
                        let id = (scope, entry.key);
                        let current = lookup(&value, entry.key)
                            .cloned()
                            .unwrap_or_else(|| (entry.default)(&defaults));
                        self.values.insert(id, current);
                        self.placements.insert(id, placements.of(entry.key));
                    }
                }
                (Err(error), _) | (_, Err(error)) => errors.push(error),
            }
        }
        self.error = (!errors.is_empty()).then(|| errors.join("; "));
    }

    /// Refuses a change to a value the apps show read-only because the file gives it options.
    pub fn check_editable(&self, change: &Change) -> Result<(), SetError> {
        let current = self.values.get(&(change.scope, change.key));
        match (entry(change.scope, change.key), current) {
            (Some(entry), Some(value)) if has_options(entry.value_type, value) => {
                Err(SetError::NotEditable { key: entry.key })
            }
            (Some(_) | None, _) => Ok(()),
        }
    }

    /// The theme `device` draws with: the selection and overrides resolved against the themes. When it can't be
    /// resolved (a theme or palette that doesn't exist, a reference that doesn't fit), why: the app keeps the last
    /// theme it drew with.
    pub fn theme(&self, device: Device) -> ThemeState {
        let resolved = crate::config::resolve_theme(&self.themes, &self.appearance.selection(device), device)
            .map_err(|e| e.to_string());
        let contrast = match &resolved {
            Ok(theme) => contrast_warnings(theme),
            Err(_) => Vec::new(),
        };
        ThemeState {
            resolved,
            contrast,
            themes: self.themes.summaries(),
        }
    }

    /// The list as a client on `device` sees it: client settings resolved for that device.
    pub fn info(&self, device: Device) -> Vec<SettingInfo> {
        CATALOG
            .iter()
            .map(|entry| {
                let id = (entry.scope, entry.key);
                let written = self.values.get(&id).cloned().unwrap_or(Value::Null);
                let (value, location) = match entry.scope {
                    Scope::Host | Scope::Project => (
                        written,
                        Location::File {
                            placement: self.placements.get(&id).copied().flatten(),
                        },
                    ),
                    Scope::Client => resolve_client(&written, device),
                };
                let applies = match entry.applies {
                    Live => AppliesInfo::Live,
                    Restart => AppliesInfo::Restart {
                        pending: self.started.get(&id).is_some_and(|started| *started != value),
                    },
                };
                SettingInfo {
                    key: entry.key,
                    scope: entry.scope,
                    location,
                    value_type: entry.value_type,
                    applies,
                    editable: entry.editable && !has_options(entry.value_type, &value),
                    warning: self.warnings.get(&id).cloned(),
                    value,
                }
            })
            .collect()
    }
}

/// What the apps need to draw and to choose a theme.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ThemeState {
    /// The theme in effect on the connection's device, or why the selection can't be used.
    #[serde(flatten, serialize_with = "resolved")]
    pub resolved: Result<crate::config::ResolvedTheme, String>,
    /// Pairs the resolved palettes don't keep readable (`contrast::PAIRS`): a warning, never a refusal.
    pub contrast: Vec<String>,
    /// Every theme, for the selects.
    pub themes: Vec<crate::config::ThemeSummary>,
}

/// One line per pair a palette of `theme` falls short on, naming the palette (each once when light and dark share one).
fn contrast_warnings(theme: &crate::config::ResolvedTheme) -> Vec<String> {
    let palettes = match theme.light.id == theme.dark.id {
        true => vec![&theme.dark],
        false => vec![&theme.light, &theme.dark],
    };
    palettes
        .into_iter()
        .flat_map(|palette| {
            crate::config::check_contrast(palette).into_iter().map(move |s| {
                format!(
                    "{}: {} reads at {:.1}:1 (needs {}:1)",
                    palette.name, s.label, s.ratio, s.minimum
                )
            })
        })
        .collect()
}

/// `{"resolved": ...}` or `{"error": ...}`.
fn resolved<S: serde::Serializer>(
    value: &Result<crate::config::ResolvedTheme, String>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    use serde::ser::SerializeMap;
    let mut map = serializer.serialize_map(Some(1))?;
    match value {
        Ok(theme) => map.serialize_entry("resolved", theme)?,
        Err(error) => map.serialize_entry("error", error)?,
    }
    map.end()
}

/// The warning for each integration enabled but not installed, on its `enabled` key.
fn integration_warnings(integrations: &crate::integrations::Integrations) -> BTreeMap<Id, String> {
    use crate::integrations::{Integration, IntegrationState};
    Integration::ALL
        .iter()
        .filter_map(|&integration| {
            let key = integration.enabled_key();
            match integrations.get(integration) {
                IntegrationState::Unavailable(unavailable) => Some(((Scope::Host, key), unavailable.to_string())),
                IntegrationState::Off(_) | IntegrationState::Used(_) => None,
            }
        })
        .collect()
}

/// A client setting's value as the file writes it (`null`: unset), read per device section.
fn per_device(written: &Value) -> Option<PerDevice<Value>> {
    match written {
        Value::Null => None,
        // The file was parsed with this schema, so its value reads back.
        Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_) | Value::Object(_) => {
            serde_json::from_value(written.clone()).ok()
        }
    }
}

/// A client setting as `device` sees it: its value there (`null`: the default) and every section the file sets.
fn resolve_client(written: &Value, device: Device) -> (Value, Location) {
    let value = per_device(written);
    let sections = DeviceSection::ALL
        .iter()
        .filter_map(|section| {
            value
                .as_ref()
                .and_then(|value| value.get(*section))
                .map(|v| (*section, v.clone()))
        })
        .collect();
    let resolved = value.as_ref().and_then(|value| value.resolve(device));
    (
        resolved.map_or(Value::Null, |(value, _)| value.clone()),
        Location::Devices {
            sections,
            section: resolved.map(|(_, section)| section),
        },
    )
}

/// A file's values in its own shape.
fn file_value<T: Serialize>(file: &T) -> Value {
    serde_json::to_value(file).unwrap_or_else(|_| json!({}))
}

/// The global `config.toml`'s tables the apps show, in the file's shape.
fn project_value(project: Result<Resolved, crate::config::ConfigError>) -> Result<Value, String> {
    let project = project.map_err(|e| e.to_string())?;
    let sandbox = project.sandbox.map_err(|e| e.to_string())?;
    let workers = project.workers.map_err(|e| e.to_string())?;
    let models = project.models.map_err(|e| e.to_string())?;
    Ok(json!({"sandbox": file_value(&sandbox), "workers": file_value(&workers), "models": file_value(&models)}))
}

fn lookup<'a>(value: &'a Value, key: &str) -> Option<&'a Value> {
    catalog_key(key)
        .parts()
        .iter()
        .try_fold(value, |value, part| value.get(part))
}

#[derive(Debug, thiserror::Error)]
pub enum SetError {
    #[error("unknown setting {key:?} in {scope:?}")]
    Unknown { scope: Scope, key: String },
    #[error("{key} can't be changed from the apps")]
    NotEditable { key: &'static str },
    #[error("{key}: expected {expected}")]
    WrongType { key: &'static str, expected: &'static str },
    #[error("{key} has no Local choice: a client setting is set per device section")]
    NoLocal { key: &'static str },
    #[error("{key} is a client setting: say which device section to set")]
    NoSection { key: &'static str },
    #[error("{key} isn't a client setting: it has no device sections")]
    NotPerDevice { key: &'static str },
    #[error(transparent)]
    Edit(#[from] EditError),
}

/// A validated change to a global file.
#[derive(Debug)]
pub struct Change {
    pub scope: Scope,
    pub key: &'static str,
    /// The new value; `None` returns it to the default (for a client setting, removes the section).
    pub value: Option<Value>,
    pub target: Target,
}

/// Where a change goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    /// A host or project setting: the file of its pair.
    File(Placement),
    /// A client setting: one device section, set from a client on `device` (see [`PerDevice::with_section`]).
    Section { section: DeviceSection, device: Device },
}

/// How the apps say where a change goes: `local` for a host or project setting, `section` for a client one. The
/// device is the connection's own.
#[derive(Debug, Clone, Copy)]
pub struct Destination {
    pub local: Option<bool>,
    pub section: Option<DeviceSection>,
    pub device: Device,
}

/// Checks a change from the apps: the key exists in its scope and may change, the value has its type (`null` resets
/// it), and the destination fits the scope: `local` only for a host or project setting, a `section` always and only
/// for a client one.
pub fn validate(scope: Scope, key: &str, value: &Value, destination: Destination) -> Result<Change, SetError> {
    let entry = entry(scope, key).ok_or_else(|| SetError::Unknown {
        scope,
        key: key.to_string(),
    })?;
    if !entry.editable {
        return Err(SetError::NotEditable { key: entry.key });
    }
    let value = match value {
        Value::Null => None,
        Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_) | Value::Object(_) => {
            Some(check_type(entry, value)?)
        }
    };
    let target = match (scope, destination.local, destination.section) {
        (Scope::Host | Scope::Project, _, Some(_)) => return Err(SetError::NotPerDevice { key: entry.key }),
        (Scope::Host | Scope::Project, None, None) => Target::File(Placement::Current),
        (Scope::Host | Scope::Project, Some(true), None) => Target::File(Placement::Move(Sharing::Local)),
        (Scope::Host | Scope::Project, Some(false), None) => Target::File(Placement::Move(Sharing::Shared)),
        (Scope::Client, Some(_), _) => return Err(SetError::NoLocal { key: entry.key }),
        (Scope::Client, None, None) => return Err(SetError::NoSection { key: entry.key }),
        (Scope::Client, None, Some(section)) => Target::Section {
            section,
            device: destination.device,
        },
    };
    Ok(Change {
        scope,
        key: entry.key,
        value,
        target,
    })
}

/// A catalog key as a key path: a TOML dotted key (a token's key is quoted).
fn catalog_key(key: &str) -> crate::config::KeyPath {
    crate::config::KeyPath::parse(key).expect("catalog keys are TOML keys")
}

/// A choice list with an entry that isn't a name, such as
/// `presets = [{ name = "pi-claude-code", login = "keychain" }]`: the apps' list control can't show the options, so the
/// value is edited in the file. The session's widgets have their own control, options included.
fn has_options(value_type: ValueType, value: &Value) -> bool {
    match value_type {
        ValueType::ChoiceList { .. } => value.as_array().is_some_and(|items| items.iter().any(Value::is_object)),
        Bool
        | Text
        | TextList
        | Integer
        | ValueType::Duration { .. }
        | ValueType::Choice { .. }
        | ValueType::Map { .. }
        | ValueType::SessionWidgets { .. } => false,
    }
}

/// The value has the entry's type, so the apps' controls and the file agree; it's returned in the file's form (the
/// session's widgets as the file writes them: a widget with no option set by its name).
fn check_type(entry: &Entry, value: &Value) -> Result<Value, SetError> {
    let integer = |value: &Value| value.as_i64().is_some_and(|n| n >= 0);
    let (ok, expected) = match entry.value_type {
        Bool => (value.is_boolean(), "true or false"),
        Text => (value.is_string(), "a string"),
        TextList => (
            value.as_array().is_some_and(|items| items.iter().all(Value::is_string)),
            "a list of strings",
        ),
        Integer => (integer(value), "a whole number"),
        ValueType::Duration { never: false } => (
            value
                .as_str()
                .is_some_and(|text| text.parse::<crate::config::ConfigDuration>().is_ok()),
            "a duration like \"10s\"",
        ),
        ValueType::Duration { never: true } => (
            value
                .as_str()
                .is_some_and(|text| text.parse::<crate::config::Timeout>().is_ok()),
            "a duration like \"10s\", or \"never\"",
        ),
        ValueType::Choice { options } => (
            value.as_str().is_some_and(|choice| options.contains(&choice)),
            "one of the listed choices",
        ),
        ValueType::ChoiceList { options } => (
            value.as_array().is_some_and(|items| {
                items
                    .iter()
                    .all(|item| item.as_str().is_some_and(|c| options.contains(&c)))
            }),
            "a list of the listed choices",
        ),
        ValueType::Map { values } => (
            value.as_object().is_some_and(|map| {
                map.iter()
                    .all(|(key, v)| !key.is_empty() && v.as_str().is_some_and(|v| values.contains(&v)))
            }),
            "a table of keys to the listed values",
        ),
        ValueType::SessionWidgets { .. } => {
            return <crate::config::SessionWidgets as serde::Deserialize>::deserialize(value)
                .map(|widgets| file_value(&widgets))
                .map_err(|_| SetError::WrongType {
                    key: entry.key,
                    expected: "a list of widgets, each its name or a table with its name and options, each once",
                });
        }
    };
    match ok {
        true => Ok(value.clone()),
        false => Err(SetError::WrongType {
            key: entry.key,
            expected,
        }),
    }
}

/// Writes a change to its global file. A client setting's section change rewrites the setting's whole value from the
/// file's current one.
pub fn write(paths: &Paths, change: &Change) -> Result<(), SetError> {
    let key = catalog_key(change.key);
    match change.target {
        Target::File(placement) => {
            let edit = KeyChange {
                key,
                value: change.value.clone(),
            };
            crate::config::set_global(paths, change.scope, &edit, placement)?;
        }
        Target::Section { section, device } => {
            let file = crate::config::client(paths).map_err(EditError::from)?;
            let current = lookup(&file_value(&file), change.key).and_then(per_device);
            let value =
                PerDevice::with_section(current, section, change.value.clone(), device).map(|value| file_value(&value));
            crate::config::set_global(paths, Scope::Client, &KeyChange { key, value }, Placement::Current)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::*;

    fn paths(dir: &Path) -> Paths {
        Paths {
            home: dir.to_path_buf(),
            global: dir.join("piton"),
        }
    }

    fn info<'a>(list: &'a [SettingInfo], scope: Scope, key: &str) -> &'a SettingInfo {
        list.iter().find(|s| s.scope == scope && s.key == key).unwrap()
    }

    /// A host or project setting's file destination: `local` as the apps send it.
    fn file(local: Option<bool>) -> Destination {
        Destination {
            local,
            section: None,
            device: Device::Mac,
        }
    }

    /// A client setting's section, from a client on `device`.
    fn section(section: DeviceSection, device: Device) -> Destination {
        Destination {
            local: None,
            section: Some(section),
            device,
        }
    }

    fn placement(setting: &SettingInfo) -> Option<Sharing> {
        match &setting.location {
            Location::File { placement } => *placement,
            Location::Devices { .. } => panic!("{} is a client setting", setting.key),
        }
    }

    /// Every integration off: no warnings.
    fn no_tools() -> crate::integrations::Integrations {
        use crate::integrations::{IntegrationState, OffReason};
        crate::integrations::Integrations {
            mise: IntegrationState::Off(OffReason::Disabled),
            fnox: IntegrationState::Off(OffReason::Disabled),
            tailscale: IntegrationState::Off(OffReason::Disabled),
        }
    }

    /// An integration enabled but not installed shows its warning on its `enabled` key, and nowhere else.
    #[test]
    fn unavailable_integrations_are_warned_about() {
        use crate::integrations::{Integration, IntegrationState, Unavailable};
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        let mut integrations = no_tools();
        integrations.tailscale = IntegrationState::Unavailable(Unavailable {
            integration: Integration::Tailscale,
            program: "tailscale".into(),
        });
        let list = Snapshot::new(&paths, &integrations).info(Device::Mac);
        let warning = info(&list, Scope::Host, "integrations.tailscale.enabled")
            .warning
            .clone()
            .unwrap();
        assert!(warning.contains("[integrations.tailscale] enabled = true"), "{warning}");
        assert_eq!(list.iter().filter(|s| s.warning.is_some()).count(), 1);
    }

    #[test]
    fn every_catalog_key_is_a_key_of_its_file() {
        // Writing each key to an empty file of its scope must parse: the catalog can't name a key the schema lacks.
        // And the list shows what the file sets: every file it reads reaches the apps.
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        let defaults = DaemonConfig::defaults(paths.clone());
        for entry in CATALOG {
            // Not the default, so reading it back proves the file's value reached the list.
            let default = (entry.default)(&defaults);
            let sample = match entry.value_type {
                ValueType::ChoiceList { options } => json!([options[0]]),
                ValueType::SessionWidgets { names } => json!([{ "name": names[0], "extended": true }, names[1]]),
                Bool => json!(default != json!(true)),
                Text => json!("/x"),
                // `workers.skip` takes relative paths.
                TextList if entry.key == "workers.skip" => json!(["x"]),
                TextList => json!(["~/x"]),
                // Keys by table: a host, a Mach service, or a path.
                ValueType::Map { values } if entry.key == "sandbox.network.connections" => {
                    json!({ "github.com:22": values[0] })
                }
                ValueType::Map { values } if entry.key == "sandbox.macos.services" => {
                    json!({ "com.example.agent": values[0] })
                }
                ValueType::Map { values } => json!({ "~/x": values[0] }),
                // In its range: the file's check refuses the others.
                Integer if entry.key == COLUMN_MAX_WIDTH => json!(crate::config::ColumnWidth::RANGE.start() + 1),
                Integer => json!(default.as_u64().unwrap_or(0) + 1),
                // Not the default of any duration key.
                ValueType::Duration { .. } => json!("42s"),
                ValueType::Choice { options } => {
                    json!(
                        options
                            .iter()
                            .find(|option| json!(option) != default)
                            .unwrap_or(&options[0])
                    )
                }
            };
            // `check_type` is what `validate` uses; calling it directly covers the non-editable `socket` too.
            check_type(entry, &sample).unwrap_or_else(|e| panic!("{}: {e}", entry.key));
            let _ = std::fs::remove_file(&paths.global_files(entry.scope).shared);
            let target = match entry.scope {
                Scope::Host | Scope::Project => Target::File(Placement::Current),
                Scope::Client => Target::Section {
                    section: DeviceSection::Default,
                    device: Device::Mac,
                },
            };
            let change = Change {
                scope: entry.scope,
                key: entry.key,
                value: Some(sample.clone()),
                target,
            };
            write(&paths, &change).unwrap_or_else(|e| panic!("{}: {e}", entry.key));
            let snapshot = Snapshot::new(&paths, &no_tools());
            assert_eq!(snapshot.error, None, "{}", entry.key);
            assert_eq!(
                info(&snapshot.info(Device::Mac), entry.scope, entry.key).value,
                sample,
                "{}",
                entry.key
            );
        }
    }

    /// A map is written whole as its table, its keys quoted; a value outside the list, or a key the file refuses, is
    /// refused, leaving the file as it was; clearing it (`null`) removes the table.
    #[test]
    fn maps_are_set_refused_or_cleared() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        let set = |value: Value| -> Result<SettingInfo, SetError> {
            let change = validate(Scope::Project, "sandbox.filesystem", &value, file(None))?;
            write(&paths, &change)?;
            let snapshot = Snapshot::new(&paths, &no_tools());
            assert_eq!(snapshot.error, None);
            Ok(info(&snapshot.info(Device::Mac), Scope::Project, "sandbox.filesystem").clone())
        };
        let map = json!({ "~/.cache/x": "write", "~/secrets": "deny" });
        let on = set(map.clone()).unwrap();
        assert_eq!(on.value, map);
        assert_eq!(placement(&on), Some(Sharing::Shared));
        let text = std::fs::read_to_string(paths.global.join("config.toml")).unwrap();
        assert!(text.contains("\"~/.cache/x\" = \"write\""), "{text}");
        assert!(matches!(
            set(json!({ "~/x": "allow" })),
            Err(SetError::WrongType { .. })
        ));
        assert!(set(json!({ "relative": "write" })).is_err(), "the file's own check");
        assert_eq!(
            info(
                &Snapshot::new(&paths, &no_tools()).info(Device::Mac),
                Scope::Project,
                "sandbox.filesystem"
            )
            .value,
            map,
            "left as it was"
        );
        let off = set(Value::Null).unwrap();
        assert_eq!(off.value, json!({}));
        assert_eq!(placement(&off), None, "no file sets it");
    }

    #[test]
    fn changes_are_typed_and_reported_with_their_placement() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        std::fs::write(paths.global.join("config.host.toml"), "roots = [\"~/a\"]\n").unwrap();
        let mut snapshot = Snapshot::new(&paths, &no_tools());

        assert!(matches!(
            validate(Scope::Host, "nope", &json!(1), file(None)),
            Err(SetError::Unknown { .. })
        ));
        assert!(matches!(
            validate(Scope::Client, "roots", &json!([]), file(None)),
            Err(SetError::Unknown { .. })
        ));
        assert!(matches!(
            validate(Scope::Host, "socket", &json!("/s"), file(None)),
            Err(SetError::NotEditable { .. })
        ));
        assert!(matches!(
            validate(Scope::Host, "roots", &json!("~/a"), file(None)),
            Err(SetError::WrongType { .. })
        ));
        assert!(matches!(
            validate(Scope::Host, "debugging.log_level", &json!("loud"), file(None)),
            Err(SetError::WrongType { .. })
        ));
        // Durations are text in their grammar; only the question's timeout may be `never`.
        for (key, value) in [
            ("stop.kill_after", json!(10000)),
            ("stop.kill_after", json!("10")),
            ("stop.kill_after", json!("never")),
            ("stop.kill_after", json!("0s")),
            ("approval_timeout", json!("1m30s")),
        ] {
            assert!(
                matches!(
                    validate(Scope::Host, key, &value, file(None)),
                    Err(SetError::WrongType { .. })
                ),
                "{key} = {value}"
            );
        }
        assert!(validate(Scope::Host, "approval_timeout", &json!("never"), file(None)).is_ok());
        // A client setting is set per device section: no Local, and a section is required; only it takes one.
        let font = "appearance.theme";
        assert!(matches!(
            validate(Scope::Client, font, &json!("Inter"), file(Some(true))),
            Err(SetError::NoLocal { .. })
        ));
        assert!(matches!(
            validate(Scope::Client, font, &json!("Inter"), file(None)),
            Err(SetError::NoSection { .. })
        ));
        assert!(matches!(
            validate(
                Scope::Host,
                "roots",
                &json!([]),
                section(DeviceSection::Mac, Device::Mac)
            ),
            Err(SetError::NotPerDevice { .. })
        ));

        write(
            &paths,
            &validate(Scope::Host, "roots", &json!(["~/b"]), file(Some(true))).unwrap(),
        )
        .unwrap();
        write(
            &paths,
            &validate(Scope::Host, "integrations.tailscale.port", &json!(9000), file(None)).unwrap(),
        )
        .unwrap();
        write(
            &paths,
            &validate(Scope::Host, "keep_awake", &json!(false), file(None)).unwrap(),
        )
        .unwrap();
        write(
            &paths,
            &validate(Scope::Host, "approval_timeout", &json!("10m"), file(None)).unwrap(),
        )
        .unwrap();
        snapshot.reload(&paths);
        assert_eq!(snapshot.error, None);

        let list = snapshot.info(Device::Mac);
        let roots = info(&list, Scope::Host, "roots");
        assert_eq!(roots.value, json!(["~/b"]));
        assert_eq!(placement(roots), Some(Sharing::Local));
        assert_eq!(
            info(&list, Scope::Client, font).location,
            Location::Devices {
                sections: BTreeMap::new(),
                section: None
            }
        );
        assert_eq!(
            info(&list, Scope::Host, "integrations.tailscale.port").applies,
            AppliesInfo::Restart { pending: true }
        );
        assert_eq!(
            info(&list, Scope::Host, "integrations.tailscale.retry").applies,
            AppliesInfo::Restart { pending: false }
        );
        assert_eq!(info(&list, Scope::Host, "keep_awake").value, json!(false));
        assert_eq!(
            info(&list, Scope::Host, "integrations.tailscale.enabled").value,
            json!(null)
        );
        assert_eq!(info(&list, Scope::Host, "approval_timeout").value, json!("10m"));
        assert_eq!(info(&list, Scope::Host, "stop.kill_after").value, json!("3s"));

        // A value the schema refuses never reaches the file.
        let before = std::fs::read_to_string(paths.global.join("config.host.toml")).unwrap();
        assert!(
            before.contains("port = 9000")
                && before.contains("keep_awake = false")
                && before.contains("approval_timeout = \"10m\""),
            "{before}"
        );
        assert!(
            write(
                &paths,
                &validate(Scope::Host, "integrations.tailscale.port", &json!(70000), file(None)).unwrap()
            )
            .is_err()
        );
        assert_eq!(
            std::fs::read_to_string(paths.global.join("config.host.toml")).unwrap(),
            before
        );

        // A broken hand edit keeps that file's last good values and says why; the other files still update.
        std::fs::write(paths.global.join("config.host.local.toml"), "roots = [\n").unwrap();
        std::fs::write(
            paths.global.join("config.client.toml"),
            "[appearance]\ntheme = \"neon\"\n",
        )
        .unwrap();
        snapshot.reload(&paths);
        assert!(snapshot.error.is_some());
        let list = snapshot.info(Device::Mac);
        assert_eq!(info(&list, Scope::Host, "roots").value, json!(["~/b"]));
        assert_eq!(info(&list, Scope::Client, font).value, json!("neon"));
    }

    /// One client file, seen from each device: the value in effect, every section, and the one that applies. A section
    /// set from a device is in effect there: the narrower sections that would hide it go, other devices' stay. Written
    /// inline, on the setting's line.
    #[test]
    fn client_settings_are_per_device() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let path = paths.global.join("config.client.toml");
        std::fs::write(
            &path,
            "# look\n[appearance]\nmode = \"dark\" # always\ntheme = { default = \"D\", mobile = \"M\", ipad = \"P\" }\n",
        )
        .unwrap();
        let key = "appearance.theme";
        let seen = |device| {
            let snapshot = Snapshot::new(&paths, &no_tools());
            assert_eq!(snapshot.error, None);
            let setting = info(&snapshot.info(device), Scope::Client, key).clone();
            match setting.location {
                Location::Devices { sections, section } => (setting.value, sections, section),
                Location::File { .. } => panic!("a client setting"),
            }
        };
        let (value, sections, in_effect) = seen(Device::Mac);
        assert_eq!((value, in_effect), (json!("D"), Some(DeviceSection::Default)));
        assert_eq!(
            sections,
            BTreeMap::from([
                (DeviceSection::Default, json!("D")),
                (DeviceSection::Mobile, json!("M")),
                (DeviceSection::Ipad, json!("P")),
            ])
        );
        assert_eq!(seen(Device::Iphone).2, Some(DeviceSection::Mobile));
        assert_eq!(
            (seen(Device::Ipad).0, seen(Device::Ipad).2),
            (json!("P"), Some(DeviceSection::Ipad))
        );

        let set = |value: Value, to: DeviceSection, device| {
            write(
                &paths,
                &validate(Scope::Client, key, &value, section(to, device)).unwrap(),
            )
            .unwrap();
        };
        // From the iPad, every device: `ipad` and `mobile` go, so the iPad sees `default`.
        set(json!("E"), DeviceSection::Default, Device::Ipad);
        assert_eq!(
            (seen(Device::Ipad).0, seen(Device::Ipad).2),
            (json!("E"), Some(DeviceSection::Default))
        );
        // From the Mac, every Mac: the others keep `default`.
        set(json!("C"), DeviceSection::Mac, Device::Mac);
        assert_eq!(seen(Device::Mac).0, json!("C"));
        assert_eq!(seen(Device::Iphone).0, json!("E"));
        let text = std::fs::read_to_string(&path).unwrap();
        assert_eq!(
            text,
            "# look\n[appearance]\nmode = \"dark\" # always\ntheme = { default = \"E\", mac = \"C\" }\n"
        );
        // Removing `mac` leaves only `default`: a plain value again. Removing that, nothing.
        set(Value::Null, DeviceSection::Mac, Device::Mac);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.contains("theme = \"E\"\n"), "{text}");
        set(Value::Null, DeviceSection::Default, Device::Mac);
        assert_eq!(seen(Device::Mac), (Value::Null, BTreeMap::new(), None));
        // A section set from scratch is a table on the setting's line, not a `[table]`.
        set(json!("I"), DeviceSection::Iphone, Device::Iphone);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.contains("theme = { iphone = \"I\" }\n"), "{text}");
        assert_eq!(seen(Device::Mac).0, Value::Null, "no section applies to the Mac");
    }

    /// The fonts are overrides of the font tokens for every theme: their keys are quoted, and setting one per device
    /// writes it under `[appearance.tokens]`. The theme the device draws with follows the file.
    #[test]
    fn fonts_are_token_overrides_and_the_theme_follows() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        write(
            &paths,
            &validate(
                Scope::Client,
                CODE_FONT,
                &json!("Berkeley Mono"),
                section(DeviceSection::Ipad, Device::Ipad),
            )
            .unwrap(),
        )
        .unwrap();
        let text = std::fs::read_to_string(paths.global.join("config.client.toml")).unwrap();
        assert!(
            text.contains("\"font.mono.family\" = { ipad = \"Berkeley Mono\" }"),
            "{text}"
        );
        let snapshot = Snapshot::new(&paths, &no_tools());
        assert_eq!(snapshot.error, None);
        assert_eq!(
            info(&snapshot.info(Device::Ipad), Scope::Client, CODE_FONT).value,
            json!("Berkeley Mono")
        );
        let family = |device| match snapshot.theme(device).resolved.unwrap().tokens["font.mono.family"].clone() {
            crate::config::theme_value::ValueWire::Families(families) => families,
            other @ (crate::config::theme_value::ValueWire::Number(_)
            | crate::config::theme_value::ValueWire::Weight(_)
            | crate::config::theme_value::ValueWire::Keyword(_)) => panic!("{other:?}"),
        };
        assert_eq!(family(Device::Ipad), ["Berkeley Mono"]);
        assert_eq!(family(Device::Mac), ["system-mono"]);

        // A theme file, chosen with its palette; one that doesn't exist reports why and lists the themes.
        std::fs::create_dir_all(crate::config::themes_dir(&paths)).unwrap();
        std::fs::write(
            crate::config::themes_dir(&paths).join("neon.toml"),
            "name = \"Neon\"\n[palettes.night]\nname = \"Night\"\nappearance = \"dark\"\ntokens = { \"color.accent.fg\" = \"#FF2BD6\" }\n",
        )
        .unwrap();
        for (key, value) in [("appearance.theme", json!("neon")), ("appearance.mode", json!("dark"))] {
            write(
                &paths,
                &validate(Scope::Client, key, &value, section(DeviceSection::Default, Device::Mac)).unwrap(),
            )
            .unwrap();
        }
        let snapshot = Snapshot::new(&paths, &no_tools());
        let theme = snapshot.theme(Device::Mac);
        let resolved = theme.resolved.unwrap();
        assert_eq!((resolved.theme.as_str(), resolved.dark.id.as_str()), ("neon", "night"));
        assert_eq!(resolved.dark.colors["color.accent.fg"], "#FF2BD6");
        assert_eq!(theme.themes.len(), 2);
        write(
            &paths,
            &validate(
                Scope::Client,
                "appearance.theme",
                &json!("gone"),
                section(DeviceSection::Default, Device::Mac),
            )
            .unwrap(),
        )
        .unwrap();
        let theme = Snapshot::new(&paths, &no_tools()).theme(Device::Mac);
        assert!(theme.resolved.unwrap_err().contains("gone"));
    }

    /// The corner style and each style's sizes are written under `[appearance.tokens]` and change the theme the device
    /// draws with: a style's size applies while corners are in that style. A style the token doesn't take, and the sizes
    /// that follow the style, are refused before anything is written.
    #[test]
    fn the_corner_style_is_set_from_the_apps() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let every = section(DeviceSection::Default, Device::Mac);
        write(
            &paths,
            &validate(Scope::Client, CORNER_STYLE, &json!("round"), every).unwrap(),
        )
        .unwrap();
        write(
            &paths,
            &validate(Scope::Client, CORNER_CHAMFER_L, &json!(12), every).unwrap(),
        )
        .unwrap();
        let text = std::fs::read_to_string(paths.global.join("config.client.toml")).unwrap();
        assert!(text.contains("\"shape.corner\" = \"round\""), "{text}");
        let number = |n: f64| crate::config::theme_value::ValueWire::Number(n);
        let theme = Snapshot::new(&paths, &no_tools()).theme(Device::Mac).resolved.unwrap();
        assert_eq!(
            theme.tokens["shape.corner"],
            crate::config::theme_value::ValueWire::Keyword("round")
        );
        assert_eq!(theme.tokens["corner.chamfer.l"], number(12.0));
        assert_eq!(theme.tokens["corner.l"], number(4.0), "round: the chamfer's size waits");
        write(
            &paths,
            &validate(Scope::Client, CORNER_STYLE, &json!("chamfer"), every).unwrap(),
        )
        .unwrap();
        let theme = Snapshot::new(&paths, &no_tools()).theme(Device::Mac).resolved.unwrap();
        assert_eq!(theme.tokens["corner.l"], number(12.0));
        assert!(matches!(
            validate(Scope::Client, "appearance.tokens.\"corner.l\"", &json!(3), every),
            Err(SetError::Unknown { .. })
        ));
        assert!(matches!(
            validate(Scope::Client, CORNER_STYLE, &json!("rund"), every),
            Err(SetError::WrongType { .. })
        ));
    }

    /// Presets with options are edited in the file: the apps' list control would drop the options.
    #[test]
    fn presets_with_options_are_read_only() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let config = paths.global.join("config.toml");
        std::fs::write(&config, "[sandbox]\npresets = [\"rust\", \"pi-claude-code\"]\n").unwrap();
        let mut snapshot = Snapshot::new(&paths, &no_tools());
        let presets = |s: &Snapshot| info(&s.info(Device::Mac), Scope::Project, "sandbox.presets").clone();
        assert!(presets(&snapshot).editable);
        let change = validate(Scope::Project, "sandbox.presets", &json!(["rust", "swift"]), file(None)).unwrap();
        assert!(snapshot.check_editable(&change).is_ok());

        std::fs::write(
            &config,
            "[sandbox]\npresets = [\"rust\", { name = \"pi-claude-code\", login = \"keychain\" }]\n",
        )
        .unwrap();
        snapshot.reload(&paths);
        let shown = presets(&snapshot);
        assert!(!shown.editable);
        assert_eq!(
            shown.value,
            json!(["rust", {"login": "keychain", "name": "pi-claude-code"}])
        );
        assert!(matches!(
            snapshot.check_editable(&change),
            Err(SetError::NotEditable { .. })
        ));
    }

    /// `models.titles` is shown unset (pi's default) until the global `config.toml` sets it, and a pattern pi can't
    /// take never reaches the file.
    #[test]
    fn the_titles_model_is_a_global_setting() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let titles = |s: &Snapshot| {
            info(&s.info(Device::Mac), Scope::Project, "models.titles")
                .value
                .clone()
        };
        let mut snapshot = Snapshot::new(&paths, &no_tools());
        assert_eq!(titles(&snapshot), Value::Null);
        let set = |value: Value| {
            write(
                &paths,
                &validate(Scope::Project, "models.titles", &value, file(None)).unwrap(),
            )
        };
        set(json!("claude-code/haiku")).unwrap();
        snapshot.reload(&paths);
        assert_eq!(titles(&snapshot), json!("claude-code/haiku"));
        assert!(set(json!("--help")).is_err());
        let text = std::fs::read_to_string(paths.global.join("config.toml")).unwrap();
        assert!(text.contains("titles = \"claude-code/haiku\""), "{text}");
    }

    /// The column width is set per device under `[layout]`; a width outside its range never reaches the file.
    #[test]
    fn the_column_width_is_a_checked_client_setting() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let set = |value: Value| {
            write(
                &paths,
                &validate(
                    Scope::Client,
                    COLUMN_MAX_WIDTH,
                    &value,
                    section(DeviceSection::Mac, Device::Mac),
                )
                .unwrap(),
            )
        };
        set(json!(960)).unwrap();
        let text = std::fs::read_to_string(paths.global.join("config.client.toml")).unwrap();
        assert!(text.contains("[layout]\ncolumn_max_width = { mac = 960 }"), "{text}");
        let snapshot = Snapshot::new(&paths, &no_tools());
        assert_eq!(snapshot.error, None);
        let width = |device| {
            info(&snapshot.info(device), Scope::Client, COLUMN_MAX_WIDTH)
                .value
                .clone()
        };
        assert_eq!(width(Device::Mac), json!(960));
        assert_eq!(width(Device::Iphone), Value::Null, "the apps' default");
        assert!(set(json!(100)).is_err());
        assert_eq!(
            std::fs::read_to_string(paths.global.join("config.client.toml")).unwrap(),
            text,
            "left as it was"
        );
    }

    /// The card density is a client setting per device; unset is the apps' default, and only its options are taken.
    #[test]
    fn session_cards_are_a_choice_per_device() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let set = |value: Value| {
            write(
                &paths,
                &validate(
                    Scope::Client,
                    SESSION_CARDS,
                    &value,
                    section(DeviceSection::Iphone, Device::Iphone),
                )
                .unwrap(),
            )
        };
        assert!(
            validate(
                Scope::Client,
                SESSION_CARDS,
                &json!("tiny"),
                section(DeviceSection::Iphone, Device::Iphone)
            )
            .is_err()
        );
        set(json!("compact")).unwrap();
        let snapshot = Snapshot::new(&paths, &no_tools());
        assert_eq!(snapshot.error, None);
        let cards = |device| info(&snapshot.info(device), Scope::Client, SESSION_CARDS).value.clone();
        assert_eq!(cards(Device::Iphone), json!("compact"));
        assert_eq!(cards(Device::Mac), Value::Null, "the apps' default");
    }

    /// Settings writes the whole list of the section in effect. Extending a widget writes its table, an inline array
    /// even when every entry is a table; switching it back writes its name, so the file is as it was. The list stays
    /// editable with tables in it, and a list the file refuses never reaches it.
    #[test]
    fn widgets_round_trip_through_settings() {
        let dir = tempfile::tempdir().unwrap();
        let paths = paths(dir.path());
        std::fs::create_dir_all(&paths.global).unwrap();
        let path = paths.global.join("config.client.toml");
        // As Piton lays out a list it writes: one entry per line.
        let original = "# mine\n[session]\nwidgets = [\n    \"work\",\n    \"diff\",\n]\n";
        std::fs::write(&path, original).unwrap();
        let set = |value: Value, to: DeviceSection, device| {
            write(
                &paths,
                &validate(Scope::Client, SESSION_WIDGETS, &value, section(to, device))?,
            )
        };
        let every = DeviceSection::Default;
        set(json!([{"name": "work", "extended": true}, "diff"]), every, Device::Mac).unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(
            text.contains("widgets = [\n    { name = \"work\", extended = true },\n    \"diff\",\n]"),
            "{text}"
        );
        // Every entry a table: still the setting's array, not `[[session.widgets]]` blocks.
        set(
            json!([{"name": "work", "extended": true}, {"name": "diff", "extended": true}]),
            every,
            Device::Mac,
        )
        .unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(
            text.contains(
                "widgets = [\n    { name = \"work\", extended = true },\n    { name = \"diff\", extended = true },\n]"
            ),
            "{text}"
        );
        assert!(!text.contains("[["), "{text}");
        let snapshot = Snapshot::new(&paths, &no_tools());
        assert_eq!(snapshot.error, None);
        assert!(info(&snapshot.info(Device::Mac), Scope::Client, SESSION_WIDGETS).editable);
        // Back, sent as tables with the option off: the names again.
        set(
            json!([{"name": "work", "extended": false}, {"name": "diff"}]),
            every,
            Device::Mac,
        )
        .unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original);

        // Per device: each section keeps its own list, written in the file's form.
        set(json!(["work", "limits"]), DeviceSection::Iphone, Device::Iphone).unwrap();
        set(
            json!([{"name": "diff", "extended": true}]),
            DeviceSection::Mac,
            Device::Mac,
        )
        .unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(
            text.contains(
                "widgets = { default = [\"work\", \"diff\"], iphone = [\"work\", \"limits\"], mac = [{ name = \"diff\", extended = true }] }"
            ),
            "{text}"
        );
        let snapshot = Snapshot::new(&paths, &no_tools());
        let seen = |device| {
            info(&snapshot.info(device), Scope::Client, SESSION_WIDGETS)
                .value
                .clone()
        };
        assert_eq!(seen(Device::Mac), json!([{"name": "diff", "extended": true}]));
        assert_eq!(seen(Device::Iphone), json!(["work", "limits"]));
        assert_eq!(seen(Device::Ipad), json!(["work", "diff"]));

        // Refused before anything is written: a repeat, an unknown name, an option a widget doesn't take.
        let before = std::fs::read_to_string(&path).unwrap();
        for bad in [
            json!(["work", "work"]),
            json!(["wrok"]),
            json!([{"name": "limits", "extended": true}]),
        ] {
            assert!(
                matches!(set(bad.clone(), every, Device::Mac), Err(SetError::WrongType { .. })),
                "{bad}"
            );
        }
        assert_eq!(std::fs::read_to_string(&path).unwrap(), before);
    }
}
