//! The line diff of two highlighted versions of a file: each line keeps the runs it has in its own whole version, so a
//! hunk that starts inside a comment or string is drawn as one. Unchanged lines far from a change fold into gaps.

use std::time::{Duration, Instant};

use serde::Serialize;
use similar::{Algorithm, DiffOp, capture_diff_slices_deadline};

use super::{Highlighted, Run};

/// Unchanged lines kept on each side of a change.
pub const CONTEXT_LINES: usize = 3;

/// A diff past this gives up refining and returns a coarser diff, still correct: lines it couldn't match show as
/// removed and added.
const DEADLINE: Duration = Duration::from_secs(2);

/// One line of a diff; line numbers count from 1.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum DiffLine {
    Same {
        old: usize,
        new: usize,
        runs: Vec<Run>,
    },
    Removed {
        old: usize,
        runs: Vec<Run>,
    },
    Added {
        new: usize,
        runs: Vec<Run>,
    },
    /// Unchanged lines left out, more than `context` lines from any change.
    Gap {
        lines: usize,
    },
}

/// `old` against `new`, keeping `context` unchanged lines around each change.
pub fn diff(old: &Highlighted, new: &Highlighted, context: usize) -> Vec<DiffLine> {
    let old_text: Vec<String> = (0..old.lines.len()).map(|i| old.line_text(i)).collect();
    let new_text: Vec<String> = (0..new.lines.len()).map(|i| new.line_text(i)).collect();
    let ops = capture_diff_slices_deadline(Algorithm::Myers, &old_text, &new_text, Some(Instant::now() + DEADLINE));
    let mut lines = Vec::new();
    for op in ops {
        match op {
            DiffOp::Equal {
                old_index,
                new_index,
                len,
            } => lines.extend((0..len).map(|i| DiffLine::Same {
                old: old_index + i + 1,
                new: new_index + i + 1,
                runs: old.lines[old_index + i].clone(),
            })),
            DiffOp::Delete { old_index, old_len, .. } => lines.extend(removed(old, old_index, old_len)),
            DiffOp::Insert { new_index, new_len, .. } => lines.extend(added(new, new_index, new_len)),
            DiffOp::Replace {
                old_index,
                old_len,
                new_index,
                new_len,
            } => {
                lines.extend(removed(old, old_index, old_len));
                lines.extend(added(new, new_index, new_len));
            }
        }
    }
    fold(lines, context)
}

fn removed(old: &Highlighted, start: usize, len: usize) -> impl Iterator<Item = DiffLine> + '_ {
    (start..start + len).map(|i| DiffLine::Removed {
        old: i + 1,
        runs: old.lines[i].clone(),
    })
}

fn added(new: &Highlighted, start: usize, len: usize) -> impl Iterator<Item = DiffLine> + '_ {
    (start..start + len).map(|i| DiffLine::Added {
        new: i + 1,
        runs: new.lines[i].clone(),
    })
}

/// Unchanged lines more than `context` lines from every change become one gap per stretch.
fn fold(lines: Vec<DiffLine>, context: usize) -> Vec<DiffLine> {
    let changed = |line: &DiffLine| match line {
        DiffLine::Removed { .. } | DiffLine::Added { .. } => true,
        DiffLine::Same { .. } | DiffLine::Gap { .. } => false,
    };
    // Each line's distance to the nearest change, before and after.
    let n = lines.len();
    let mut near = vec![false; n];
    let mut last: Option<usize> = None;
    for (i, line) in lines.iter().enumerate() {
        if changed(line) {
            last = Some(i);
        }
        near[i] = last.is_some_and(|c| i - c <= context);
    }
    let mut next: Option<usize> = None;
    for i in (0..n).rev() {
        if changed(&lines[i]) {
            next = Some(i);
        }
        near[i] |= next.is_some_and(|c| c - i <= context);
    }
    let mut out = Vec::new();
    for (line, keep) in lines.into_iter().zip(near) {
        match (keep, out.last_mut()) {
            (true, _) => out.push(line),
            (false, Some(DiffLine::Gap { lines })) => *lines += 1,
            (false, Some(_) | None) => out.push(DiffLine::Gap { lines: 1 }),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::{
        super::{Language, Meaning, highlight},
        *,
    };

    fn texts(lines: &[DiffLine]) -> Vec<String> {
        lines
            .iter()
            .map(|line| match line {
                DiffLine::Same { runs, .. } => format!(" {}", join(runs)),
                DiffLine::Removed { runs, .. } => format!("-{}", join(runs)),
                DiffLine::Added { runs, .. } => format!("+{}", join(runs)),
                DiffLine::Gap { lines } => format!("~{lines}"),
            })
            .collect()
    }

    fn join(runs: &[Run]) -> String {
        runs.iter().map(|r| r.text.as_str()).collect()
    }

    #[test]
    fn changes_keep_context_and_fold_the_rest() {
        let old: String = (1..=20).map(|i| format!("line {i}\n")).collect();
        let new = old.replace("line 10\n", "line ten\n");
        let lines = diff(&Highlighted::plain(&old), &Highlighted::plain(&new), 3);
        assert_eq!(
            texts(&lines),
            [
                "~6",
                " line 7",
                " line 8",
                " line 9",
                "-line 10",
                "+line ten",
                " line 11",
                " line 12",
                " line 13",
                "~7"
            ]
        );
        assert_eq!(
            lines[1],
            DiffLine::Same {
                old: 7,
                new: 7,
                runs: vec![Run {
                    text: "line 7".into(),
                    meaning: None
                }]
            }
        );
        assert!(matches!(lines[4], DiffLine::Removed { old: 10, .. }));
        assert!(matches!(lines[5], DiffLine::Added { new: 10, .. }));
    }

    #[test]
    fn a_new_file_is_all_added() {
        let lines = diff(&Highlighted::plain(""), &Highlighted::plain("a\nb\n"), 3);
        assert_eq!(texts(&lines), ["+a", "+b"]);
    }

    /// A hunk that starts inside a block comment is still a comment: the runs come from the whole file. Highlighting
    /// only the hunk's lines would read `*/` and what precedes it as code.
    #[test]
    fn a_hunk_inside_a_comment_keeps_its_meaning() {
        let mut old = String::from("/*\n");
        old.extend((1..=10).map(|i| format!(" * note {i}\n")));
        old.push_str(" */\nfn x() {}\n");
        let new = old.replace(" * note 9\n", " * note nine\n");
        let lines = diff(
            &highlight(Some(Language::Rust), &old),
            &highlight(Some(Language::Rust), &new),
            1,
        );
        let added = lines
            .iter()
            .find_map(|l| match l {
                DiffLine::Added { runs, .. } => Some(runs.clone()),
                DiffLine::Same { .. } | DiffLine::Removed { .. } | DiffLine::Gap { .. } => None,
            })
            .unwrap();
        assert_eq!(
            added,
            [Run {
                text: " * note nine".into(),
                meaning: Some(Meaning::Comment)
            }]
        );
        // The same lines highlighted alone aren't a comment.
        let alone = highlight(Some(Language::Rust), " * note nine\n");
        assert_ne!(alone.lines[0], added);
    }

    /// Two 5,000-line versions, one edited in places and one rewritten almost entirely, finish within the deadline.
    #[test]
    fn large_input() {
        let old: String = (0..5000).map(|i| format!("let v{i} = {i};\n")).collect();
        let edited = old
            .replace("let v100 = 100;", "let v100 = 0;")
            .replace("v4000 =", "w4000 =");
        let rewritten: String = (0..5000).map(|i| format!("let w{i} = {};\n", i * 7)).collect();
        let old = highlight(Some(Language::Rust), &old);
        for (name, new) in [("edited", edited), ("rewritten", rewritten)] {
            let new = highlight(Some(Language::Rust), &new);
            let started = Instant::now();
            let lines = diff(&old, &new, CONTEXT_LINES);
            let took = started.elapsed();
            println!(
                "diffed two 5000-line versions ({name}) in {took:?}: {} lines",
                lines.len()
            );
            assert!(took < DEADLINE + Duration::from_secs(1), "{name}: {took:?}");
        }
    }
}
