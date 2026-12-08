//! `config.host.toml` and `config.host.local.toml` in the global tier: how the daemon runs on this host, and this
//! host's preferences the apps change. `config.host.local.toml` wins per key. The pi package reads `[debugging]` on
//! whichever machine pi runs.

use serde::{Deserialize, Serialize};

use super::{
    duration::{ConfigDuration, Timeout},
    tables::nearer,
};

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct HostFile {
    /// The daemon's socket: a test and development override.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub socket: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log: Option<String>,
    /// Where the apps may browse and start sessions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub roots: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub favorites: Option<Vec<String>>,
    /// How long an approval (a blocked command, a held connection) waits for an answer before the action doesn't happen.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval_timeout: Option<Timeout>,
    /// Hold the Mac awake while sessions are live.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keep_awake: Option<bool>,
    #[serde(default, skip_serializing_if = "PiTable::is_empty")]
    pub pi: PiTable,
    #[serde(default, skip_serializing_if = "EnvTable::is_empty")]
    pub env: EnvTable,
    #[serde(default, skip_serializing_if = "StopTable::is_empty")]
    pub stop: StopTable,
    /// The external programs piton runs, each used only when enabled and available (`crate::integrations`).
    #[serde(default, skip_serializing_if = "IntegrationsTable::is_empty")]
    pub integrations: IntegrationsTable,
    #[serde(default, skip_serializing_if = "DebuggingTable::is_empty")]
    pub debugging: DebuggingTable,
    #[serde(default, skip_serializing_if = "ZonesTable::is_empty")]
    pub zones: ZonesTable,
    #[serde(default, skip_serializing_if = "VerbsTable::is_empty")]
    pub verbs: VerbsTable,
}

/// `[verbs]`: the pairs a run's verbs are picked from (`session/runs.rs`):
///
/// ```toml
/// [verbs]
/// use_defaults = true                          # add to the defaults (true) or replace them (false); unset: true
/// pairs = [["Brewing coffee", "Brewed coffee"]]  # [active, done]
/// ```
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct VerbsTable {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub use_defaults: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pairs: Option<Vec<[String; 2]>>,
}

/// `[zones]`: where the context panel's bars turn yellow and red, in percent of what they measure:
///
/// ```toml
/// [zones.window]                  # the context window; unset: 80 and 90
/// warning = 80
/// danger = 90
/// [zones.limits]                  # the account's 5-hour and weekly limits; unset: 70 and 90
/// warning = 70
/// danger = 90
/// ```
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ZonesTable {
    #[serde(default, skip_serializing_if = "ZoneTable::is_empty")]
    pub window: ZoneTable,
    #[serde(default, skip_serializing_if = "ZoneTable::is_empty")]
    pub limits: ZoneTable,
}

/// One bar's thresholds: from `warning` percent it's yellow, from `danger` red.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ZoneTable {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub danger: Option<u8>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct PiTable {
    /// pi executable and leading arguments.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    /// The pi package's folder, instead of the one bundled with Piton: a development install's checkout `pi/`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub package: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct EnvTable {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub login_shell: Option<bool>,
}

/// How a session's pi is stopped.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct StopTable {
    /// After closing pi's stdin, how long before SIGTERM.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminate_after: Option<ConfigDuration>,
    /// After SIGTERM, how long before SIGKILL.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kill_after: Option<ConfigDuration>,
}

/// `[integrations.<name>]` for each external program.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct IntegrationsTable {
    #[serde(default, skip_serializing_if = "IntegrationTable::is_empty")]
    pub mise: IntegrationTable,
    #[serde(default, skip_serializing_if = "IntegrationTable::is_empty")]
    pub fnox: IntegrationTable,
    #[serde(default, skip_serializing_if = "TailscaleTable::is_empty")]
    pub tailscale: TailscaleTable,
}

/// One integration: whether to use it (unset: when it's available) and how to run it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct IntegrationTable {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    /// The executable and leading arguments, found through the login shell's PATH.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
}

impl IntegrationTable {
    fn merge(&mut self, n: Self) {
        nearer(&mut self.enabled, n.enabled);
        nearer(&mut self.command, n.command);
    }
}

/// `[integrations.tailscale]`: the integration, and how the apps are served on the tailnet while it's used.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct TailscaleTable {
    /// Whether Tailscale is used, and so whether the apps are served on the tailnet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    /// How often to ping each app.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub heartbeat: Option<ConfigDuration>,
    /// While Tailscale isn't up, how often to try again to listen.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry: Option<ConfigDuration>,
}

impl TailscaleTable {
    /// The keys every integration has.
    pub fn integration(&self) -> IntegrationTable {
        IntegrationTable {
            enabled: self.enabled,
            command: self.command.clone(),
        }
    }

    fn merge(&mut self, n: Self) {
        nearer(&mut self.enabled, n.enabled);
        nearer(&mut self.command, n.command);
        nearer(&mut self.port, n.port);
        nearer(&mut self.heartbeat, n.heartbeat);
        nearer(&mut self.retry, n.retry);
    }
}

/// Logging, and switches for a development install (the pi package running from a git checkout of piton), the
/// latter documented in docs/development.md.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct DebuggingTable {
    /// Host logging's default level; `piton logging` and the apps switch it until it expires or the daemon restarts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_level: Option<crate::logging::Mode>,
    /// A shipped Deliverable ends with an analysis of the session for workflow problems. Absent: on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_analysis: Option<bool>,
}

macro_rules! is_empty {
    ($($ty:ty),*) => {$(
        impl $ty {
            pub fn is_empty(&self) -> bool {
                *self == Self::default()
            }
        }
    )*};
}
is_empty!(
    PiTable,
    EnvTable,
    StopTable,
    IntegrationsTable,
    IntegrationTable,
    TailscaleTable,
    DebuggingTable,
    ZonesTable,
    ZoneTable,
    VerbsTable
);

impl HostFile {
    /// Values the schema accepts but piton can't use.
    pub fn check(&self) -> Result<(), String> {
        if self.pi.command.as_ref().is_some_and(Vec::is_empty) {
            return Err("pi.command must not be empty".into());
        }
        for (name, integration) in [
            ("mise", &self.integrations.mise),
            ("fnox", &self.integrations.fnox),
            ("tailscale", &self.integrations.tailscale.integration()),
        ] {
            if integration.command.as_ref().is_some_and(Vec::is_empty) {
                return Err(format!("integrations.{name}.command must not be empty"));
            }
        }
        // Each value alone; how warning and danger relate is the merged files' (`check_merged`): a local file may set
        // one of the pair.
        for (name, zone) in [("window", &self.zones.window), ("limits", &self.zones.limits)] {
            if [zone.warning, zone.danger]
                .into_iter()
                .flatten()
                .any(|p| !(1..=100).contains(&p))
            {
                return Err(format!(
                    "zones.{name}: warning and danger are percentages from 1 to 100"
                ));
            }
        }
        if self
            .verbs
            .pairs
            .iter()
            .flatten()
            .flatten()
            .any(|verb| verb.trim().is_empty())
        {
            return Err("verbs.pairs: every verb needs text".into());
        }
        Ok(())
    }

    /// Values that are only wrong together, checked once the local file is folded in: each bar's warning must be
    /// below its danger (the defaults filling what neither file sets).
    pub fn check_merged(&self) -> Result<(), String> {
        let zones = super::daemon::ZonesConfig::new(&self.zones);
        for (name, zones) in [("window", zones.window), ("limits", zones.limits)] {
            if zones.warning >= zones.danger {
                return Err(format!(
                    "zones.{name}: warning ({}) must be below danger ({})",
                    zones.warning, zones.danger
                ));
            }
        }
        Ok(())
    }

    /// Folds the local file in: per key, its value wins.
    pub fn merge(&mut self, n: Self) {
        nearer(&mut self.socket, n.socket);
        nearer(&mut self.log, n.log);
        nearer(&mut self.roots, n.roots);
        nearer(&mut self.favorites, n.favorites);
        nearer(&mut self.approval_timeout, n.approval_timeout);
        nearer(&mut self.keep_awake, n.keep_awake);
        nearer(&mut self.pi.command, n.pi.command);
        nearer(&mut self.pi.args, n.pi.args);
        nearer(&mut self.pi.package, n.pi.package);
        nearer(&mut self.env.login_shell, n.env.login_shell);
        nearer(&mut self.stop.terminate_after, n.stop.terminate_after);
        nearer(&mut self.stop.kill_after, n.stop.kill_after);
        self.integrations.mise.merge(n.integrations.mise);
        self.integrations.fnox.merge(n.integrations.fnox);
        self.integrations.tailscale.merge(n.integrations.tailscale);
        nearer(&mut self.debugging.log_level, n.debugging.log_level);
        nearer(&mut self.debugging.session_analysis, n.debugging.session_analysis);
        nearer(&mut self.zones.window.warning, n.zones.window.warning);
        nearer(&mut self.zones.window.danger, n.zones.window.danger);
        nearer(&mut self.zones.limits.warning, n.zones.limits.warning);
        nearer(&mut self.zones.limits.danger, n.zones.limits.danger);
        nearer(&mut self.verbs.use_defaults, n.verbs.use_defaults);
        nearer(&mut self.verbs.pairs, n.verbs.pairs);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_local_file_wins_per_key() {
        let mut base: HostFile =
            toml::from_str("roots = [\"~/a\"]\n[stop]\nterminate_after = \"1s\"\nkill_after = \"2s\"\n").unwrap();
        base.merge(toml::from_str("keep_awake = false\n[stop]\nterminate_after = \"9s\"\n").unwrap());
        assert_eq!(
            (base.stop.terminate_after, base.stop.kill_after),
            (
                Some(ConfigDuration::from_millis(9_000)),
                Some(ConfigDuration::from_millis(2_000))
            )
        );
        assert_eq!(base.roots.as_deref(), Some(&["~/a".to_string()][..]));
        assert_eq!(base.keep_awake, Some(false));
    }

    #[test]
    fn verbs_parse_merge_and_refuse_empty_ones() {
        let mut file: HostFile = toml::from_str("[verbs]\npairs = [[\"Brewing\", \"Brewed\"]]\n").unwrap();
        assert_eq!(file.check(), Ok(()));
        file.merge(toml::from_str("[verbs]\nuse_defaults = false\n").unwrap());
        assert_eq!(file.verbs.use_defaults, Some(false));
        assert_eq!(
            file.verbs.pairs,
            Some(vec![["Brewing".to_string(), "Brewed".to_string()]])
        );
        let empty: HostFile = toml::from_str("[verbs]\npairs = [[\"Brewing\", \" \"]]\n").unwrap();
        assert!(empty.check().unwrap_err().contains("verbs.pairs"));
        assert!(toml::from_str::<HostFile>("[verbs]\npairs = [[\"one\"]]\n").is_err());
    }

    #[test]
    fn empty_commands_are_refused() {
        let file: HostFile = toml::from_str("[pi]\ncommand = []\n").unwrap();
        assert!(file.check().is_err());
        let file: HostFile = toml::from_str("[integrations.mise]\ncommand = []\n").unwrap();
        assert!(file.check().unwrap_err().contains("integrations.mise.command"));
        let file: HostFile = toml::from_str("[integrations.tailscale]\ncommand = []\n").unwrap();
        assert!(file.check().unwrap_err().contains("integrations.tailscale.command"));
    }

    #[test]
    fn zones_are_checked_alone_then_together() {
        let file: HostFile = toml::from_str("[zones.window]\nwarning = 60\n").unwrap();
        assert_eq!((file.check(), file.check_merged()), (Ok(()), Ok(())));
        // Alone, against the defaults: warning 95 over the default danger 90.
        let file: HostFile = toml::from_str("[zones.window]\nwarning = 95\n").unwrap();
        assert_eq!(file.check(), Ok(()), "one of the pair is fine in one file");
        assert!(
            file.check_merged()
                .unwrap_err()
                .contains("zones.window: warning (95) must be below danger (90)")
        );
        // The local file sets one of the pair: the merged pair is what's checked.
        let mut shared: HostFile = toml::from_str("[zones.window]\nwarning = 95\ndanger = 99\n").unwrap();
        shared.merge(toml::from_str("[zones.window]\ndanger = 90\n").unwrap());
        assert!(shared.check_merged().is_err(), "95 over the local 90");
        let mut shared: HostFile = toml::from_str("[zones.window]\nwarning = 60\n").unwrap();
        shared.merge(toml::from_str("[zones.window]\ndanger = 75\n").unwrap());
        assert_eq!(
            shared.check_merged(),
            Ok(()),
            "75 over the shared 60, not the default 80"
        );
        let file: HostFile = toml::from_str("[zones.limits]\ndanger = 0\n").unwrap();
        assert!(file.check().unwrap_err().contains("zones.limits"));
        let file: HostFile = toml::from_str("[zones.limits]\ndanger = 101\n").unwrap();
        assert!(file.check().is_err());
        assert!(
            toml::from_str::<HostFile>("[zones.window]\nwarning = 300\n").is_err(),
            "not a percentage"
        );
    }

    #[test]
    fn integrations_merge_per_key() {
        let mut base: HostFile = toml::from_str(
            "[integrations.mise]\nenabled = true\ncommand = [\"/a/mise\"]\n[integrations.tailscale]\nport = 1\nretry = \"1s\"\n",
        )
        .unwrap();
        base.merge(
            toml::from_str("[integrations.mise]\nenabled = false\n[integrations.tailscale]\nport = 2\n").unwrap(),
        );
        assert_eq!(base.integrations.mise.enabled, Some(false));
        assert_eq!(base.integrations.mise.command, Some(vec!["/a/mise".to_string()]));
        assert_eq!(base.integrations.tailscale.port, Some(2));
        assert_eq!(
            base.integrations.tailscale.retry,
            Some(ConfigDuration::from_millis(1_000))
        );
    }

    /// The keys this file had before are plain unknown keys.
    #[test]
    fn earlier_keys_are_unknown() {
        for text in [
            "[env]\nmise = false\n",
            "[tailnet]\nport = 1\n",
            "[tools.mise]\nenabled = true\n",
            "[development]\nsession_analysis = false\n",
            "logging = \"debug\"\n",
            "empty_grace_ms = 1\n",
            "confirmation_timeout_ms = 1\n",
            "[stop]\ngrace_ms = 1\n",
            "[integrations.tailscale]\nheartbeat_ms = 1\n",
            "[integrations.mise]\nport = 1\n",
        ] {
            assert!(toml::from_str::<HostFile>(text).is_err(), "{text:?}");
        }
    }

    #[test]
    fn durations_are_strings_and_only_the_question_may_never_time_out() {
        let file: HostFile = toml::from_str("approval_timeout = \"never\"\n[stop]\nkill_after = \"30s\"\n").unwrap();
        assert_eq!(file.approval_timeout, Some(Timeout::Never));
        assert!(toml::from_str::<HostFile>("[stop]\nkill_after = \"never\"\n").is_err());
        assert!(toml::from_str::<HostFile>("approval_timeout = 600000\n").is_err());
        assert!(toml::from_str::<HostFile>("approval_timeout = \"0s\"\n").is_err());
        assert!(toml::from_str::<HostFile>("[integrations.tailscale]\nretry = \"never\"\n").is_err());
    }
}
