//! Last-known state: an item's Status and Phase and a pull request's state and checks, each kept with where it came
//! from ([`Source`]: a workflow tool's intent, or a live read) and when ([`Kept`]). [`keep`] decides whether a new value
//! replaces what's kept and whether that's a change for the log. The tracker and forge stay the truth, and an intent is
//! only what a tool just set. A tool reports its intent as it prepares the write, so a read soon after may not see the
//! write yet: a read that differs from an intent younger than [`INTENT_HOLDS_MS`] leaves it; past that, a read wins.

use serde::{Deserialize, Serialize};

use crate::session::{
    SessionKey,
    context::{Checks, PullState},
};

/// A workflow lifecycle, provider-neutral: what a Status means.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Lifecycle {
    Backlog,
    Todo,
    InProgress,
    InReview,
    Done,
    Canceled,
}

/// An item's Status: a lifecycle, or a Status name a live read found that the configuration doesn't map.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum TrackerItemStatus {
    Lifecycle { lifecycle: Lifecycle },
    Unmapped { name: String },
}

/// The workflow Phase an In Progress item shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Planning,
    Execution,
    SelfReview,
}

/// What a live read found about an item's Phase: the tracker shows one (or none), or the read doesn't cover Phase (a
/// tracker or board without it), so what's kept stays.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhaseRead {
    Read(Option<Phase>),
    Unread,
}

/// Where a kept value came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Source {
    /// A workflow tool in this session set it (or is setting it).
    Intent { session: SessionKey },
    /// A live read of the tracker or forge.
    Read,
}

/// A value as last known, with its source and time (Unix milliseconds).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Kept<T> {
    pub value: T,
    pub source: Source,
    pub at: u64,
}

/// How long an intent holds against a read that differs (ms): a tool's write lands within it, so a read that still
/// differs past it means the write didn't land or the tracker changed it since. The daemon only learns that some write
/// went through the tracker or forge, not which one, so the wait is by time.
pub const INTENT_HOLDS_MS: u64 = 60_000;

/// What [`keep`] decided.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Keeping<T> {
    /// The new value differs (or nothing was kept): keep it, and log the change.
    Changed(Kept<T>),
    /// A read confirmed the kept value: keep it with the read's source and time; nothing to log.
    Confirmed(Kept<T>),
    /// The same value from an intent: nothing changes.
    Unchanged,
    /// A read that differs from an intent younger than [`INTENT_HOLDS_MS`]: the intent stays, nothing to log, and a read
    /// at `until` (Unix ms), when the hold ends, decides.
    Held { until: u64 },
}

/// Whether `new` replaces what's kept. A value that differs replaces it and is a change, unless it's a read and what's
/// kept is an intent younger than [`INTENT_HOLDS_MS`] (its write may not have landed yet); the same value from a read
/// confirms it; the same value from an intent changes nothing (the time stays the first report's).
pub fn keep<T: PartialEq>(kept: Option<&Kept<T>>, new: Kept<T>) -> Keeping<T> {
    match kept {
        Some(kept) if kept.value == new.value => match new.source {
            Source::Read => Keeping::Confirmed(new),
            Source::Intent { .. } => Keeping::Unchanged,
        },
        Some(kept) => match (kept.source, new.source) {
            (Source::Intent { .. }, Source::Read) if new.at < kept.at.saturating_add(INTENT_HOLDS_MS) => {
                Keeping::Held {
                    until: kept.at.saturating_add(INTENT_HOLDS_MS),
                }
            }
            (Source::Intent { .. } | Source::Read, Source::Read | Source::Intent { .. }) => Keeping::Changed(new),
        },
        None => Keeping::Changed(new),
    }
}

/// One kept change, as the log records it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
    Status { status: TrackerItemStatus },
    Phase { phase: Option<Phase> },
    PullState { state: PullState },
    Checks { checks: Option<Checks> },
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kept(value: u8, source: Source, at: u64) -> Kept<u8> {
        Kept { value, source, at }
    }

    #[test]
    fn a_read_wins_and_an_intent_repeated_changes_nothing() {
        let intent = Source::Intent { session: 3 };
        // Nothing kept: the first value is a change.
        assert_eq!(keep(None, kept(1, intent, 10)), Keeping::Changed(kept(1, intent, 10)));
        let first = kept(1, intent, 10);
        // The tool reports the same again: nothing moves.
        assert_eq!(keep(Some(&first), kept(1, intent, 20)), Keeping::Unchanged);
        // The live read confirms it: kept with the read's source and time, not logged.
        assert_eq!(
            keep(Some(&first), kept(1, Source::Read, 30)),
            Keeping::Confirmed(kept(1, Source::Read, 30))
        );
        // The live read differs (the tracker's automation, the user) once the intent's write had time to land: it
        // replaces and is logged.
        let late = 10 + INTENT_HOLDS_MS;
        assert_eq!(
            keep(Some(&first), kept(2, Source::Read, late)),
            Keeping::Changed(kept(2, Source::Read, late))
        );
        // A tool's new intent after a read replaces it at once.
        let read = kept(2, Source::Read, 40);
        assert_eq!(
            keep(Some(&read), kept(3, intent, 50)),
            Keeping::Changed(kept(3, intent, 50))
        );
        // A read replaces an older read at once.
        assert_eq!(
            keep(Some(&read), kept(4, Source::Read, 60)),
            Keeping::Changed(kept(4, Source::Read, 60))
        );
    }

    /// #679: `start_task` reported Planning (43.8 s) as it prepared the board write; a read at 45 s, before the write
    /// landed, found none and the Work widget dropped Planning until the next read. The intent now holds against it; a read
    /// that finds the same confirms it; a minute on, a read that still differs wins.
    #[test]
    fn an_intent_holds_against_a_read_before_its_write_lands() {
        let intent = kept(1, Source::Intent { session: 3 }, 43_847);
        assert_eq!(
            keep(Some(&intent), kept(0, Source::Read, 45_000)),
            Keeping::Held {
                until: 43_847 + INTENT_HOLDS_MS
            }
        );
        assert_eq!(
            keep(Some(&intent), kept(1, Source::Read, 58_000)),
            Keeping::Confirmed(kept(1, Source::Read, 58_000))
        );
        assert!(matches!(
            keep(Some(&intent), kept(0, Source::Read, 43_847 + INTENT_HOLDS_MS)),
            Keeping::Changed(_)
        ));
    }
}
