//! A run's verbs and lifecycle: from pi's `agent_start` until its `agent_settled`, as pi.nvim shows it. The core picks a
//! verb pair when a run starts ("Cooking spaghetti" while it works, "Cooked" when it's done), so every client shows the
//! same pair, and says how the run ended ("Cooked in 1m 3s", "Aborted", "Failed").
//!
//! A run spans every `agent_start` up to `agent_settled`: a retry starts the agent again without settling first
//! (`docs/pi-findings.md`, "Delivering queued messages"), and keeps the run's pair and start.

use std::time::{Duration, Instant};

/// pi.nvim's pairs at `17684b4` (`lua/pi/config.lua`), without "Opening kournikova.jpg" and "Agently replacing you".
const DEFAULT_PAIRS: &[(&str, &str)] = &[
    ("rm -rf'ing /", "rm -rf'd /"),
    ("Cooking spaghetti", "Cooked"),
    ("Burning tokens", "Burned tokens"),
    ("Shaving yaks", "Shaved yak"),
    ("Racking up debt", "Racked up debt"),
    ("Mining bitcoins", "Mined ₿"),
    ("Stacking overflow", "Stacked overflow"),
    (FRIDAY_PAIR.0, FRIDAY_PAIR.1),
    ("Jiggling wiggling", "Jiggled wiggled"),
    ("Rewriting in Rust", "Rewrote in Rust"),
    ("Git blaming", "Git blamed"),
    ("Tail-recursing", "Stack overflowed"),
    ("Making no mistakes", "Made no mistakes"),
    ("Making your codebase great again", "Made your codebase great again"),
    ("Dangerously skipping permissions", "Dangerously skipped permissions"),
];

/// The default pair picked only on Fridays.
const FRIDAY_PAIR: (&str, &str) = ("Deploying on Friday", "Deployed on Friday");

/// What a run is called with no pair to pick from.
const FALLBACK: (&str, &str) = ("Working", "Completed");

/// Which days a pair may be picked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Days {
    Any,
    Fridays,
}

/// A run's verbs: `active` while it works, `done` when it finished.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerbPair {
    pub active: String,
    pub done: String,
    pub days: Days,
}

impl VerbPair {
    fn new(active: &str, done: &str, days: Days) -> Self {
        Self {
            active: active.into(),
            done: done.into(),
            days,
        }
    }
}

/// The pairs a run's verbs are picked from: `[verbs]` resolved.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Verbs {
    pairs: Vec<VerbPair>,
}

impl Default for Verbs {
    fn default() -> Self {
        Self::new(true, &[])
    }
}

impl Verbs {
    /// The user's `pairs` (`[active, done]`), added to the defaults when `use_defaults`, else on their own.
    pub fn new(use_defaults: bool, pairs: &[[String; 2]]) -> Self {
        let defaults = DEFAULT_PAIRS.iter().filter(|_| use_defaults).map(|(active, done)| {
            let days = if (*active, *done) == FRIDAY_PAIR {
                Days::Fridays
            } else {
                Days::Any
            };
            VerbPair::new(active, done, days)
        });
        let own = pairs
            .iter()
            .map(|[active, done]| VerbPair::new(active, done, Days::Any));
        Self {
            pairs: defaults.chain(own).collect(),
        }
    }

    /// A pair for a run starting on a Friday (`friday`) or another day, picked uniformly from the eligible ones by
    /// `random` (in `0..len`); the fallback when none is.
    fn pick_with(&self, friday: bool, random: impl FnOnce(usize) -> usize) -> VerbPair {
        let eligible: Vec<&VerbPair> = self
            .pairs
            .iter()
            .filter(|pair| match pair.days {
                Days::Any => true,
                Days::Fridays => friday,
            })
            .collect();
        match eligible.len() {
            0 => VerbPair::new(FALLBACK.0, FALLBACK.1, Days::Any),
            n => eligible[random(n)].clone(),
        }
    }

    /// A pair for a run starting now, on this host's local day.
    pub fn pick(&self) -> VerbPair {
        let friday = jiff::Zoned::now().weekday() == jiff::civil::Weekday::Friday;
        self.pick_with(friday, |n| fastrand::usize(..n))
    }

    /// A pair for a past run rebuilt from history (pi records no runs): any of them, the Friday one too, picked by `seed`
    /// (the turn's start), so a rebuild and every device pick the same.
    pub fn pick_past(&self, seed: i64) -> VerbPair {
        // splitmix64: neighbouring seeds land far apart.
        let mut x = (seed as u64).wrapping_add(0x9E37_79B9_7F4A_7C15);
        x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        x ^= x >> 31;
        self.pick_with(true, |n| (x % n as u64) as usize)
    }
}

/// A turn rebuilt from pi's entries, as far as its run line can say: when its first and last messages started (pi's
/// `timestamp`s), and how its last agent message stopped. pi doesn't persist runs, so this stands in for the one this view
/// didn't see.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PastTurn {
    pub started: i64,
    pub last: i64,
    pub stop: Option<Stop>,
}

impl PastTurn {
    /// Its run's end, as a settled run's would read with `done`: from the user message to the start of the turn's last
    /// message (pi records no end), so it reads a little short of the live line.
    pub fn settled(&self, done: String) -> Settled {
        let outcome = match self.stop {
            Some(Stop::Aborted) => Outcome::Aborted,
            Some(Stop::Error) => Outcome::Failed,
            Some(Stop::Other) | None => Outcome::Done,
        };
        let millis = u64::try_from(self.last.saturating_sub(self.started)).unwrap_or(0);
        Settled {
            outcome,
            done,
            duration: Duration::from_millis(millis),
        }
    }
}

/// A run's lifecycle.
#[derive(Debug, Clone, Default)]
pub enum Run {
    #[default]
    Idle,
    Active {
        verbs: VerbPair,
        started: Instant,
        /// The stop reason of the run's last agent message so far.
        last_stop: Option<Stop>,
    },
}

/// How an agent message stopped, as far as a run's outcome cares.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stop {
    Error,
    Aborted,
    Other,
}

impl Stop {
    /// pi's `stopReason`.
    pub fn of(reason: Option<&str>) -> Self {
        match reason {
            Some("error") => Stop::Error,
            Some("aborted") => Stop::Aborted,
            Some(_) | None => Stop::Other,
        }
    }
}

/// How a run ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Done,
    Aborted,
    Failed,
}

/// A settled run: how it ended, its done verb, and how long it took.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Settled {
    pub outcome: Outcome,
    pub done: String,
    pub duration: Duration,
}

impl Settled {
    /// The history's line for it: every run has one, so every turn has its footer. A run under a second reads in
    /// milliseconds ("Cooked in 450ms"), and one with no time to measure (a rebuilt turn whose messages share a
    /// timestamp) "in no time".
    pub fn line(&self) -> String {
        match self.outcome {
            Outcome::Done => format!("{} in {}", self.done, Self::took(self.duration)),
            Outcome::Aborted => "Aborted".into(),
            Outcome::Failed => "Failed".into(),
        }
    }

    /// How long it took, for its line: milliseconds under a second, else as people say it (`human`).
    fn took(duration: Duration) -> String {
        match duration.as_millis() {
            0 => "no time".into(),
            millis @ 1..1_000 => format!("{millis}ms"),
            _ => human(duration),
        }
    }
}

impl Run {
    /// pi's `agent_start`: a run starts with a new pair, unless one is already active (a retry).
    pub fn start(&mut self, verbs: &Verbs, now: Instant) {
        match self {
            Run::Idle => {
                *self = Run::Active {
                    verbs: verbs.pick(),
                    started: now,
                    last_stop: None,
                };
            }
            Run::Active { .. } => {}
        }
    }

    /// An agent message's `message_end` during the run.
    pub fn message_stopped(&mut self, stop: Stop) {
        match self {
            Run::Active { last_stop, .. } => *last_stop = Some(stop),
            Run::Idle => {}
        }
    }

    /// pi's `agent_settled`: the run ends, with how; none when no run was active.
    pub fn settle(&mut self, aborted: bool, now: Instant) -> Option<Settled> {
        let Run::Active {
            verbs,
            started,
            last_stop,
        } = std::mem::take(self)
        else {
            return None;
        };
        let outcome = match (aborted, last_stop) {
            (true, _) | (false, Some(Stop::Aborted)) => Outcome::Aborted,
            (false, Some(Stop::Error)) => Outcome::Failed,
            (false, Some(Stop::Other) | None) => Outcome::Done,
        };
        Some(Settled {
            outcome,
            done: verbs.done,
            duration: now.saturating_duration_since(started),
        })
    }

    /// The active verb while a run is active.
    pub fn active_verb(&self) -> Option<&str> {
        match self {
            Run::Active { verbs, .. } => Some(&verbs.active),
            Run::Idle => None,
        }
    }
}

/// A duration as people say it: at most two units, the second left out when it's zero ("4s", "1m 3s", "8h 27m",
/// "2d 3h").
pub fn human(duration: Duration) -> String {
    let secs = duration.as_secs();
    let (minutes, hours, days) = (secs / 60, secs / 3600, secs / 86_400);
    let (big, big_unit, small, small_unit) = match (days, hours, minutes) {
        (0, 0, 0) => return format!("{secs}s"),
        (0, 0, _) => (minutes, "m", secs % 60, "s"),
        (0, _, _) => (hours, "h", minutes % 60, "m"),
        (_, _, _) => (days, "d", hours % 24, "h"),
    };
    match small {
        0 => format!("{big}{big_unit}"),
        _ => format!("{big}{big_unit} {small}{small_unit}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair(active: &str, done: &str) -> [String; 2] {
        [active.into(), done.into()]
    }

    #[test]
    fn defaults_are_pi_nvims_without_kournikova_or_agently() {
        let verbs = Verbs::default();
        assert_eq!(verbs.pairs.len(), 15);
        assert!(
            !verbs
                .pairs
                .iter()
                .any(|p| p.active.contains("kournikova") || p.active.contains("Agently"))
        );
        let friday: Vec<_> = verbs.pairs.iter().filter(|p| p.days == Days::Fridays).collect();
        assert_eq!(friday.len(), 1);
        assert_eq!(friday[0].active, "Deploying on Friday");
    }

    #[test]
    fn own_pairs_add_to_or_replace_the_defaults() {
        let added = Verbs::new(true, &[pair("Brewing", "Brewed")]);
        assert_eq!(added.pairs.len(), 16);
        assert_eq!(added.pairs.last().unwrap().active, "Brewing");
        let replaced = Verbs::new(false, &[pair("Brewing", "Brewed")]);
        assert_eq!(replaced.pairs, vec![VerbPair::new("Brewing", "Brewed", Days::Any)]);
        // A user's own "Deploying on Friday" is theirs: any day.
        let own_friday = Verbs::new(false, &[pair("Deploying on Friday", "Deployed on Friday")]);
        assert_eq!(own_friday.pick_with(false, |_| 0).active, "Deploying on Friday");
    }

    #[test]
    fn friday_only_on_fridays_and_a_fallback_without_pairs() {
        let only_friday = Verbs {
            pairs: vec![VerbPair::new(
                "Deploying on Friday",
                "Deployed on Friday",
                Days::Fridays,
            )],
        };
        assert_eq!(only_friday.pick_with(true, |_| 0).active, "Deploying on Friday");
        assert_eq!(only_friday.pick_with(false, |_| 0).active, "Working");
        let none = Verbs::new(false, &[]);
        assert_eq!(
            none.pick_with(true, |_| 0),
            VerbPair::new("Working", "Completed", Days::Any)
        );
        // The Friday pair isn't among the eligible on other days.
        let defaults = Verbs::default();
        let mut seen = 0;
        defaults.pick_with(false, |n| {
            seen = n;
            0
        });
        assert_eq!(seen, 14);
    }

    #[test]
    fn a_run_settles_once_and_a_retry_keeps_it() {
        let verbs = Verbs::new(false, &[pair("Cooking spaghetti", "Cooked")]);
        let t0 = Instant::now();
        let mut run = Run::default();
        assert_eq!(run.settle(false, t0), None);
        run.start(&verbs, t0);
        assert_eq!(run.active_verb(), Some("Cooking spaghetti"));
        // A retry: an error, then pi starts the agent again before settling.
        run.message_stopped(Stop::Error);
        run.start(&verbs, t0 + Duration::from_secs(30));
        run.message_stopped(Stop::Other);
        let settled = run.settle(false, t0 + Duration::from_secs(63)).unwrap();
        assert_eq!(settled.line(), "Cooked in 1m 3s");
        assert_eq!(run.active_verb(), None);
        assert_eq!(run.settle(false, t0), None);
    }

    #[test]
    fn outcomes_and_short_runs() {
        let verbs = Verbs::new(false, &[pair("Cooking", "Cooked")]);
        let t0 = Instant::now();
        let settle = |stop: Option<Stop>, aborted: bool, millis: u64| {
            let mut run = Run::default();
            run.start(&verbs, t0);
            if let Some(stop) = stop {
                run.message_stopped(stop);
            }
            run.settle(aborted, t0 + Duration::from_millis(millis)).unwrap()
        };
        assert_eq!(settle(Some(Stop::Other), false, 500).line(), "Cooked in 500ms");
        assert_eq!(settle(Some(Stop::Other), false, 0).line(), "Cooked in no time");
        assert_eq!(settle(Some(Stop::Other), false, 999).line(), "Cooked in 999ms");
        assert_eq!(settle(Some(Stop::Other), false, 1_000).line(), "Cooked in 1s");
        assert_eq!(settle(Some(Stop::Other), false, 4_000).line(), "Cooked in 4s");
        assert_eq!(settle(None, true, 200).line(), "Aborted");
        assert_eq!(settle(Some(Stop::Aborted), false, 200).outcome, Outcome::Aborted);
        assert_eq!(settle(Some(Stop::Error), false, 200).line(), "Failed");
    }

    #[test]
    fn durations_read_as_people_say_them() {
        let h = |secs| human(Duration::from_secs(secs));
        assert_eq!(h(0), "0s");
        assert_eq!(h(59), "59s");
        assert_eq!(h(60), "1m");
        assert_eq!(h(63), "1m 3s");
        assert_eq!(h(3_599), "59m 59s");
        assert_eq!(h(3_600), "1h");
        assert_eq!(h(507 * 60 + 8), "8h 27m");
        assert_eq!(h(86_399), "23h 59m");
        assert_eq!(h(86_400), "1d");
        assert_eq!(h(2 * 86_400 + 3 * 3600 + 59), "2d 3h");
    }
}
