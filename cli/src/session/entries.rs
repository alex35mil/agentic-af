//! Conversation entries: what the apps draw as one unit, and what the view's windows count. A run of consecutive tool
//! calls, with the silent agent messages among them, is one entry (a collapsed block); every other item is its own.
//!
//! An agent message is silent when it shows nothing of its own: no non-empty text block and no error (one that only
//! calls tools, or hasn't written yet). Silent messages join the run around them; without a call among them, each one
//! stands alone. The apps group the items they get by the same rule (PitonKit's `ConversationEntry.group`), checked
//! against this one through the `entries.json` fixture.

use serde_json::Value;

use super::view::Item;

/// Where a window of `limit` entries that ends before `end` starts, holding at most `max_items` items. A run is never
/// split, unless taking it whole would pass `max_items`: then the window takes the run's newest items up to that and
/// stops (the apps join a run that continues across pages). Items before the returned index are older history.
pub fn window_start(items: &[Item], end: usize, limit: usize, max_items: usize) -> usize {
    let mut start = end;
    let mut entries = 0;
    while start > 0 && entries < limit {
        let room = max_items - (end - start);
        if room == 0 {
            break;
        }
        let last = start - 1;
        if !joins(&items[last]) {
            start = last;
            entries += 1;
            continue;
        }
        // A stretch of joining items: one entry when it holds a call, else each of its items alone.
        let first = items[..start]
            .iter()
            .rposition(|item| !joins(item))
            .map_or(0, |i| i + 1);
        let stretch = &items[first..start];
        if stretch.iter().any(is_call) {
            start -= stretch.len().min(room);
            entries += 1;
        } else {
            let take = stretch.len().min(limit - entries).min(room);
            start -= take;
            entries += take;
        }
    }
    start
}

/// Whether `item` joins a run: a tool call, or a silent agent message.
fn joins(item: &Item) -> bool {
    match item {
        Item::Tool { .. } => true,
        Item::Assistant { content, error, .. } => error.is_none() && !content.iter().any(has_text),
        Item::User { .. } | Item::Summary { .. } | Item::Notice { .. } | Item::Run { .. } | Item::Other { .. } => false,
    }
}

fn is_call(item: &Item) -> bool {
    match item {
        Item::Tool { .. } => true,
        Item::User { .. }
        | Item::Assistant { .. }
        | Item::Summary { .. }
        | Item::Notice { .. }
        | Item::Run { .. }
        | Item::Other { .. } => false,
    }
}

/// A pi content block with text to show: `{"type": "text", "text": <non-empty>}`.
fn has_text(block: &Value) -> bool {
    block.get("type").and_then(Value::as_str) == Some("text")
        && block
            .get("text")
            .and_then(Value::as_str)
            .is_some_and(|text| !text.is_empty())
}

/// The entries of `items`, oldest first, each as its items' ids: what the `entries.json` fixture pins the apps to.
#[cfg(test)]
pub fn spans(items: &[Item]) -> Vec<Vec<super::view::ItemId>> {
    let mut spans = Vec::new();
    let mut end = items.len();
    while end > 0 {
        let start = window_start(items, end, 1, usize::MAX);
        spans.push(items[start..end].iter().map(Item::id).collect());
        end = start;
    }
    spans.reverse();
    spans
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::session::view::{NoticeLevel, ToolStatus};

    fn user(id: u64) -> Item {
        Item::User {
            id,
            timestamp: None,
            content: json!("hi"),
            delivery: None,
        }
    }

    fn agent(id: u64, text: &str) -> Item {
        Item::Assistant {
            id,
            timestamp: None,
            content: vec![json!({"type": "text", "text": text})],
            streaming: false,
            stop_reason: None,
            error: None,
            model: None,
        }
    }

    fn silent(id: u64) -> Item {
        Item::Assistant {
            id,
            timestamp: None,
            content: vec![json!({"type": "toolCall", "id": "c", "name": "bash", "arguments": {}})],
            streaming: false,
            stop_reason: None,
            error: None,
            model: None,
        }
    }

    fn failed(id: u64) -> Item {
        Item::Assistant {
            id,
            timestamp: None,
            content: vec![],
            streaming: false,
            stop_reason: Some("error".into()),
            error: Some("overloaded".into()),
            model: None,
        }
    }

    fn call(id: u64) -> Item {
        Item::Tool {
            id,
            call_id: format!("c{id}"),
            message: None,
            name: "bash".into(),
            args: json!({"command": "ls"}),
            kind: Box::new(crate::session::tool_call::ToolKind::Bash { command: "ls".into() }),
            view: None,
            status: ToolStatus::Done,
            preview: None,
            truncated: false,
            timing: crate::session::view::ToolTiming::default(),
            summary: None,
            actions: vec![crate::session::tool_call::ToolAction::Ran],
        }
    }

    fn notice(id: u64) -> Item {
        Item::Notice {
            id,
            level: NoticeLevel::Info,
            text: "Aborted".into(),
        }
    }

    fn run(id: u64) -> Item {
        Item::Run {
            id,
            outcome: crate::session::runs::Outcome::Done,
            text: "Cooked in 4s".into(),
        }
    }

    #[test]
    fn runs_take_their_silent_messages_and_break_on_anything_shown() {
        let items = [
            user(1),
            silent(2),
            call(3),
            call(4),
            silent(5),
            call(6),
            agent(7, "done"),
            call(8),
            failed(9),
            call(10),
            notice(11),
            silent(12),
            run(13),
            call(14),
            run(15),
        ];
        assert_eq!(
            spans(&items),
            vec![
                vec![1],
                vec![2, 3, 4, 5, 6],
                vec![7],
                vec![8],
                vec![9],
                vec![10],
                vec![11],
                // A silent message with no call after it stands alone.
                vec![12],
                vec![13],
                // A run's line ends a run of calls.
                vec![14],
                vec![15],
            ]
        );
    }

    #[test]
    fn silent_messages_without_a_call_each_stand_alone() {
        let items = [user(1), silent(2), silent(3), user(4)];
        assert_eq!(spans(&items), vec![vec![1], vec![2], vec![3], vec![4]]);
        // Empty text is no text; whitespace is.
        let empty = Item::Assistant {
            id: 5,
            timestamp: None,
            content: vec![
                json!({"type": "text", "text": ""}),
                json!({"type": "thinking", "thinking": "hm"}),
            ],
            streaming: true,
            stop_reason: None,
            error: None,
            model: None,
        };
        assert!(joins(&empty));
        assert!(!joins(&agent(6, " ")));
    }

    #[test]
    fn a_window_counts_entries_and_keeps_a_run_whole() {
        // 3 turns of a prompt, a run of 100 calls, and an answer: 9 entries, 306 items.
        let mut items = Vec::new();
        let mut id = 0;
        let mut next = || {
            id += 1;
            id
        };
        for _ in 0..3 {
            items.push(user(next()));
            for _ in 0..100 {
                items.push(call(next()));
            }
            items.push(agent(next(), "answer"));
        }
        // The newest 4 entries: answer, run, prompt, then the previous answer.
        assert_eq!(window_start(&items, items.len(), 4, 400), items.len() - 103);
        assert_eq!(window_start(&items, items.len(), 50, 400), 0);
        // At the item cap the run in the way is cut to the room left, and the window stops.
        assert_eq!(window_start(&items, items.len(), 50, 150), items.len() - 150);
        // A cut inside a run: the rest of it counts as one entry.
        let inside = items.len() - 51;
        assert_eq!(window_start(&items, inside, 1, 400), inside - 50);
        assert_eq!(window_start(&items, inside, 2, 400), inside - 51, "then its prompt");
    }

    #[test]
    fn silent_messages_count_one_entry_each_within_the_limit() {
        let items = [user(1), silent(2), silent(3), silent(4)];
        assert_eq!(window_start(&items, 4, 2, 400), 2);
        assert_eq!(window_start(&items, 4, 9, 400), 0);
    }
}
