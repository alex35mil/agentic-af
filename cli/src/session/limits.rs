//! A model provider's rate-limit windows, as sessions report them, and the newest report per account.
//!
//! The pi package's status extension publishes `status:limits` with the provider's 5-hour and weekly use, each window's
//! reset time, the provider, and when the report arrived (`at`): it re-publishes a stored report with its original `at`,
//! so of several reports for one account the newest `at` wins, whichever session reported it and whenever the daemon
//! saw it. Providers report usage only in a turn's own response, so nothing here asks a vendor for anything.
//!
//! A report belongs to a [`super::scope::LimitsScope`]: the account its session's credential comes from. Reports of
//! one scope replace each other; another scope's never do.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use super::{SessionKey, scope::LimitsScope};

/// One window's use: whole percent, and when it resets (Unix seconds), when the provider said.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Window {
    pub used: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
}

/// A provider's report: the windows it sent (at least one), and when it arrived (Unix ms).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub provider: String,
    pub five_hour: Option<Window>,
    pub weekly: Option<Window>,
    pub at: u64,
}

/// What `status:limits` holds, as the status extension writes it.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StatusText {
    h5: Option<f64>,
    h5_reset: Option<f64>,
    wk: Option<f64>,
    wk_reset: Option<f64>,
    provider: Option<String>,
    at: Option<f64>,
}

impl Report {
    /// The report in a `status:limits` text. `None` for anything else: unparsable text, no provider or `at` (an older
    /// status extension: its reports can't be ordered), or neither window.
    pub fn parse(text: &str) -> Option<Self> {
        let raw: StatusText = serde_json::from_str(text).ok()?;
        let whole = |n: f64| (n.is_finite() && n >= 0.0).then_some(n.round() as u64);
        let window = |used: Option<f64>, reset: Option<f64>| {
            used.and_then(whole).map(|used| Window {
                used: u32::try_from(used).unwrap_or(u32::MAX),
                resets_at: reset.and_then(whole),
            })
        };
        let five_hour = window(raw.h5, raw.h5_reset);
        let weekly = window(raw.wk, raw.wk_reset);
        if five_hour.is_none() && weekly.is_none() {
            return None;
        }
        Some(Report {
            provider: raw.provider.filter(|p| !p.is_empty())?,
            five_hour,
            weekly,
            at: raw.at.and_then(whole)?,
        })
    }
}

/// A window as a panel shows it at a moment: its use, or reset (its reset time passed since the report, so the
/// report's use is no longer true; the next report says what it is now).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum WindowNow {
    Used {
        used: u32,
        #[serde(skip_serializing_if = "Option::is_none")]
        resets_at: Option<u64>,
        /// Where `used` stands against `[zones.limits]`.
        zone: super::context::Zone,
    },
    Reset {
        /// When it reset (Unix seconds).
        at: u64,
    },
}

impl Window {
    /// The window at `now_ms`, its use zoned by `zones`.
    pub fn at(self, now_ms: u64, zones: crate::config::Zones) -> WindowNow {
        match self.resets_at {
            Some(reset) if reset.saturating_mul(1000) <= now_ms => WindowNow::Reset { at: reset },
            Some(_) | None => WindowNow::Used {
                used: self.used,
                resets_at: self.resets_at,
                zone: super::context::Zone::of(f64::from(self.used), zones),
            },
        }
    }
}

/// The newest report and which session it came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Kept {
    pub report: Report,
    pub session: SessionKey,
}

/// The newest report per scope. One per daemon (`daemon/limits.rs`), fed by every session's `status:limits`.
#[derive(Debug, Default)]
pub struct Limits {
    kept: BTreeMap<LimitsScope, Kept>,
}

impl Limits {
    /// A session reported `report` for `scope`: kept when it's newer than what the scope has. Says whether it changed.
    pub fn offer(&mut self, scope: LimitsScope, session: SessionKey, report: Report) -> bool {
        match self.kept.get(&scope) {
            Some(kept) if kept.report.at >= report.at => false,
            Some(_) | None => {
                self.kept.insert(scope, Kept { report, session });
                true
            }
        }
    }

    pub fn get(&self, scope: &LimitsScope) -> Option<&Kept> {
        self.kept.get(scope)
    }

    /// How many scopes of `provider` have a report: the Limits widget names its scope only when there's more than one.
    pub fn scopes_of(&self, provider: &str) -> usize {
        self.kept.keys().filter(|scope| scope.provider() == provider).count()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::scope::Source;

    fn scope(dir: &str) -> LimitsScope {
        LimitsScope::new("claude-code", Source::LoginDir { path: dir.into() })
    }

    fn report(at: u64, h5: u32) -> Report {
        Report {
            provider: "claude-code".into(),
            five_hour: Some(Window {
                used: h5,
                resets_at: Some(10),
            }),
            weekly: None,
            at,
        }
    }

    #[test]
    fn parses_the_status_extensions_text() {
        let full = r#"{"h5":26,"h5Reset":1793359800,"wk":61,"wkReset":1793588400,"provider":"claude-code","at":1793350000000}"#;
        let parsed = Report::parse(full).unwrap();
        assert_eq!(parsed.provider, "claude-code");
        assert_eq!(parsed.at, 1_793_350_000_000);
        assert_eq!(
            parsed.five_hour,
            Some(Window {
                used: 26,
                resets_at: Some(1_793_359_800)
            })
        );
        assert_eq!(parsed.weekly.map(|w| w.used), Some(61));
        let one = Report::parse(r#"{"wk":61,"provider":"openai-codex","at":5}"#).unwrap();
        assert_eq!((one.five_hour, one.weekly.map(|w| w.resets_at)), (None, Some(None)));
        for refused in [
            r#"{"h5":26,"h5Reset":1}"#,
            r#"{"h5":26,"provider":"claude-code"}"#,
            r#"{"provider":"claude-code","at":5}"#,
            r#"{"h5":-1,"provider":"claude-code","at":5}"#,
            "not json",
        ] {
            assert_eq!(Report::parse(refused), None, "{refused}");
        }
    }

    /// The newest report wins by when the provider sent it, not by when the daemon saw it: an old one published again
    /// (a session start, a model switch) doesn't replace a newer one.
    #[test]
    fn the_newest_report_per_scope_wins() {
        let mut limits = Limits::default();
        assert!(limits.offer(scope("/a"), 1, report(100, 80)));
        assert!(
            !limits.offer(scope("/a"), 2, report(50, 26)),
            "an older report re-published"
        );
        assert!(!limits.offer(scope("/a"), 2, report(100, 26)), "the same moment");
        assert_eq!(
            limits.get(&scope("/a")).map(|k| (k.session, k.report.at)),
            Some((1, 100))
        );
        assert!(limits.offer(scope("/a"), 2, report(150, 90)));
        assert_eq!(limits.get(&scope("/a")).map(|k| k.session), Some(2));
    }

    #[test]
    fn scopes_never_share_reports() {
        let mut limits = Limits::default();
        limits.offer(scope("/personal"), 1, report(100, 80));
        limits.offer(scope("/work"), 2, report(200, 10));
        assert_eq!(limits.get(&scope("/personal")).map(|k| k.report.at), Some(100));
        assert_eq!(limits.scopes_of("claude-code"), 2);
        assert_eq!(limits.scopes_of("openai-codex"), 0);
    }

    #[test]
    fn a_window_past_its_reset_reads_as_reset() {
        let window = Window {
            used: 92,
            resets_at: Some(1_000),
        };
        let zones = crate::config::ZonesConfig::default().limits;
        assert_eq!(
            window.at(999_999, zones),
            WindowNow::Used {
                used: 92,
                resets_at: Some(1_000),
                zone: super::super::context::Zone::Danger,
            }
        );
        assert_eq!(window.at(1_000_000, zones), WindowNow::Reset { at: 1_000 });
        let unknown = Window {
            used: 5,
            resets_at: None,
        };
        assert_eq!(
            unknown.at(u64::MAX, zones),
            WindowNow::Used {
                used: 5,
                resets_at: None,
                zone: super::super::context::Zone::Normal,
            }
        );
        assert_eq!(
            Window {
                used: 75,
                resets_at: None
            }
            .at(0, zones),
            WindowNow::Used {
                used: 75,
                resets_at: None,
                zone: super::super::context::Zone::Warning
            },
            "the default limits' warning from 70"
        );
    }
}
