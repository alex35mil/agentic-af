//! A compaction as the session view shows it: running, from pi's `compaction_start` until its `compaction_end`, with
//! why it started; and once done, the tokens before and after it.
//!
//! pi persists a compaction's `tokensBefore` in its entry, but reports `estimatedTokensAfter` only on `compaction_end`
//! (`docs/pi-findings.md`, "Compaction"). The after counts this view saw are kept, as run lines are, so the summary that
//! a rebuild of the same conversation makes from the entry still shows them; they're forgotten when the conversation
//! changes.

use serde::Serialize;
use serde_json::{Map, Value};

/// Why pi compacts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CompactionReason {
    /// A `compact` command: the user asked.
    Manual,
    /// The context passed pi's threshold after a response.
    Threshold,
    /// The model refused the context as too long; pi compacts and may retry.
    Overflow,
}

impl CompactionReason {
    /// pi's `reason`.
    fn parse(reason: Option<&str>) -> Option<Self> {
        match reason {
            Some("manual") => Some(Self::Manual),
            Some("threshold") => Some(Self::Threshold),
            Some("overflow") => Some(Self::Overflow),
            Some(_) | None => None,
        }
    }
}

/// A running compaction, in the view's state.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ActiveCompaction {
    pub reason: CompactionReason,
}

/// A compaction's tokens: the context's before it, and pi's estimate after it, when this view saw it end.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct CompactionTokens {
    pub before: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub after: Option<u64>,
}

/// The estimate pi gave when a compaction this view saw succeeded, matched to its entry by what both carry.
struct Seen {
    first_kept: String,
    summary: String,
    after: u64,
}

/// The view's compactions: the one running, and the after counts of those it saw end.
#[derive(Default)]
pub struct Compactions {
    running: Option<ActiveCompaction>,
    seen: Vec<Seen>,
}

impl Compactions {
    /// Follows one pi record: `compaction_start` starts one, `compaction_end` ends it (succeeded, failed, or aborted),
    /// keeping a success's estimate.
    pub fn follow(&mut self, kind: &str, record: &Map<String, Value>) {
        match kind {
            "compaction_start" => {
                // A reason pi adds later still shows that pi compacts, as the closest one: it's automatic.
                let reason = CompactionReason::parse(record.get("reason").and_then(Value::as_str))
                    .unwrap_or(CompactionReason::Threshold);
                self.running = Some(ActiveCompaction { reason });
            }
            "compaction_end" => {
                self.running = None;
                let Some(Value::Object(result)) = record.get("result") else {
                    return;
                };
                let field = |key| result.get(key).and_then(Value::as_str).map(str::to_string);
                if let (Some(first_kept), Some(summary), Some(after)) = (
                    field("firstKeptEntryId"),
                    field("summary"),
                    result.get("estimatedTokensAfter").and_then(Value::as_u64),
                ) {
                    self.seen.push(Seen {
                        first_kept,
                        summary,
                        after,
                    });
                }
            }
            _ => {}
        }
    }

    /// The compaction running now.
    pub fn running(&self) -> Option<&ActiveCompaction> {
        self.running.as_ref()
    }

    /// A `compaction` entry's tokens, or a `compactionSummary` message's (which has no `firstKeptEntryId`, so its
    /// summary alone matches it): none when it has no `tokensBefore` (an extension's boundary draft).
    pub fn tokens(&self, entry: &Map<String, Value>) -> Option<CompactionTokens> {
        let before = entry.get("tokensBefore").and_then(Value::as_u64)?;
        let first_kept = entry.get("firstKeptEntryId").and_then(Value::as_str);
        let summary = entry.get("summary").and_then(Value::as_str);
        let after = self
            .seen
            .iter()
            .rev()
            .find(|s| Some(s.summary.as_str()) == summary && first_kept.is_none_or(|first| first == s.first_kept))
            .map(|s| s.after);
        Some(CompactionTokens { before, after })
    }

    /// The conversation was replaced: the after counts belong to the old one.
    pub fn forget_conversation(&mut self) {
        self.seen.clear();
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn record(value: Value) -> Map<String, Value> {
        match value {
            Value::Object(map) => map,
            Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_) => unreachable!(),
        }
    }

    fn follow(c: &mut Compactions, value: Value) {
        let record = record(value);
        let kind = record["type"].as_str().unwrap().to_string();
        c.follow(&kind, &record);
    }

    #[test]
    fn runs_from_start_to_end_with_its_reason() {
        let mut c = Compactions::default();
        assert_eq!(c.running(), None);
        for (reason, expected) in [
            ("manual", CompactionReason::Manual),
            ("threshold", CompactionReason::Threshold),
            ("overflow", CompactionReason::Overflow),
        ] {
            follow(&mut c, json!({"type": "compaction_start", "reason": reason}));
            assert_eq!(c.running().map(|a| a.reason), Some(expected));
            follow(
                &mut c,
                json!({"type": "compaction_end", "reason": reason, "aborted": true, "willRetry": false}),
            );
            assert_eq!(c.running(), None);
        }
        follow(&mut c, json!({"type": "compaction_start"}));
        assert_eq!(c.running().map(|a| a.reason), Some(CompactionReason::Threshold));
        follow(
            &mut c,
            json!({"type": "compaction_end", "aborted": false, "errorMessage": "Compaction failed: x"}),
        );
        assert_eq!(c.running(), None);
    }

    #[test]
    fn tokens_after_only_for_a_compaction_it_saw_end() {
        let mut c = Compactions::default();
        let entry =
            record(json!({"type": "compaction", "summary": "s", "firstKeptEntryId": "e1", "tokensBefore": 150000}));
        assert_eq!(
            c.tokens(&entry),
            Some(CompactionTokens {
                before: 150_000,
                after: None
            })
        );
        follow(&mut c, json!({"type": "compaction_start", "reason": "manual"}));
        follow(
            &mut c,
            json!({"type": "compaction_end", "reason": "manual", "aborted": false, "willRetry": false, "result":
                {"summary": "s", "firstKeptEntryId": "e1", "tokensBefore": 150000, "estimatedTokensAfter": 32000}}),
        );
        assert_eq!(
            c.tokens(&entry),
            Some(CompactionTokens {
                before: 150_000,
                after: Some(32_000)
            })
        );
        // Another compaction's entry doesn't take it.
        let other = record(json!({"type": "compaction", "summary": "t", "firstKeptEntryId": "e1", "tokensBefore": 9}));
        assert_eq!(c.tokens(&other).and_then(|t| t.after), None);
        // A boundary draft has no count before.
        let draft = record(json!({"type": "compaction", "summary": "s", "firstKeptEntryId": "e1"}));
        assert_eq!(c.tokens(&draft), None);
        c.forget_conversation();
        assert_eq!(c.tokens(&entry).and_then(|t| t.after), None);
    }
}
