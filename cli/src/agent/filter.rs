//! The safe filters a granted command may be piped into and keep its grant (`agent/command.rs`): text filters that
//! read only their standard input and write only their standard output and error, recognized by an allowlist of
//! their options, so an option that runs a program (`rg --pre`, `sort --compress-program`) or opens a file
//! (`grep -f`, `sort -o`) is refused without being named.

/// A filter the grant may extend to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Filter {
    Head,
    Tail,
    Wc,
    Sort,
    Uniq,
    Cut,
    Tr,
    Grep,
    Rg,
}

/// What a short option takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Short {
    Flag,
    /// A value, attached (`-n5`) or the next argument (`-n 5`).
    Value,
}

/// What a long option takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Long {
    Flag,
    /// A value, attached (`--max-count=5`) or the next argument (`--max-count 5`).
    Value,
    /// Nothing, or a value attached with `=` (grep's `--color[=when]`).
    OptionalValue,
}

/// The operands a filter takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Operands {
    /// None: a path operand would read that file.
    None,
    /// `tr`'s one or two sets.
    Sets,
    /// One pattern, unless an option gave it; any more are paths.
    Pattern { option: char },
}

struct Spec {
    shorts: &'static [(char, Short)],
    longs: &'static [(&'static str, Long)],
    /// `head -5`: a count as the option.
    count: bool,
    operands: Operands,
}

const GREP_SHORTS: &[(char, Short)] = &[
    ('i', Short::Flag),
    ('v', Short::Flag),
    ('n', Short::Flag),
    ('c', Short::Flag),
    ('o', Short::Flag),
    ('h', Short::Flag),
    ('H', Short::Flag),
    ('w', Short::Flag),
    ('x', Short::Flag),
    ('E', Short::Flag),
    ('F', Short::Flag),
    ('G', Short::Flag),
    ('s', Short::Flag),
    ('q', Short::Flag),
    ('a', Short::Flag),
    ('e', Short::Value),
    ('m', Short::Value),
    ('A', Short::Value),
    ('B', Short::Value),
    ('C', Short::Value),
];

const RG_SHORTS: &[(char, Short)] = &[
    ('i', Short::Flag),
    ('v', Short::Flag),
    ('n', Short::Flag),
    ('N', Short::Flag),
    ('c', Short::Flag),
    ('o', Short::Flag),
    ('w', Short::Flag),
    ('x', Short::Flag),
    ('F', Short::Flag),
    ('s', Short::Flag),
    ('S', Short::Flag),
    ('U', Short::Flag),
    ('P', Short::Flag),
    ('q', Short::Flag),
    ('e', Short::Value),
    ('m', Short::Value),
    ('A', Short::Value),
    ('B', Short::Value),
    ('C', Short::Value),
    ('r', Short::Value),
];

const RG_LONGS: &[(&str, Long)] = &[
    ("no-heading", Long::Flag),
    ("no-filename", Long::Flag),
    ("no-line-number", Long::Flag),
    ("line-buffered", Long::Flag),
    ("trim", Long::Flag),
    ("color", Long::Value),
    ("max-count", Long::Value),
    ("replace", Long::Value),
    ("context", Long::Value),
    ("after-context", Long::Value),
    ("before-context", Long::Value),
];

impl Filter {
    fn named(name: &str) -> Option<Self> {
        match name {
            "head" => Some(Self::Head),
            "tail" => Some(Self::Tail),
            "wc" => Some(Self::Wc),
            "sort" => Some(Self::Sort),
            "uniq" => Some(Self::Uniq),
            "cut" => Some(Self::Cut),
            "tr" => Some(Self::Tr),
            "grep" => Some(Self::Grep),
            "rg" => Some(Self::Rg),
            _ => None,
        }
    }

    fn spec(self) -> Spec {
        match self {
            Self::Head => Spec {
                shorts: &[('n', Short::Value), ('c', Short::Value)],
                longs: &[],
                count: true,
                operands: Operands::None,
            },
            Self::Tail => Spec {
                shorts: &[
                    ('f', Short::Flag),
                    ('F', Short::Flag),
                    ('r', Short::Flag),
                    ('n', Short::Value),
                    ('c', Short::Value),
                ],
                longs: &[],
                count: true,
                operands: Operands::None,
            },
            Self::Wc => Spec {
                shorts: &[
                    ('l', Short::Flag),
                    ('w', Short::Flag),
                    ('c', Short::Flag),
                    ('m', Short::Flag),
                ],
                longs: &[],
                count: false,
                operands: Operands::None,
            },
            Self::Sort => Spec {
                shorts: &[
                    ('b', Short::Flag),
                    ('d', Short::Flag),
                    ('f', Short::Flag),
                    ('g', Short::Flag),
                    ('h', Short::Flag),
                    ('i', Short::Flag),
                    ('M', Short::Flag),
                    ('n', Short::Flag),
                    ('r', Short::Flag),
                    ('R', Short::Flag),
                    ('s', Short::Flag),
                    ('u', Short::Flag),
                    ('V', Short::Flag),
                    ('k', Short::Value),
                    ('t', Short::Value),
                ],
                longs: &[],
                count: false,
                operands: Operands::None,
            },
            Self::Uniq => Spec {
                shorts: &[
                    ('c', Short::Flag),
                    ('d', Short::Flag),
                    ('u', Short::Flag),
                    ('i', Short::Flag),
                    ('f', Short::Value),
                    ('s', Short::Value),
                ],
                longs: &[],
                count: false,
                operands: Operands::None,
            },
            Self::Cut => Spec {
                shorts: &[
                    ('s', Short::Flag),
                    ('n', Short::Flag),
                    ('b', Short::Value),
                    ('c', Short::Value),
                    ('d', Short::Value),
                    ('f', Short::Value),
                ],
                longs: &[],
                count: false,
                operands: Operands::None,
            },
            Self::Tr => Spec {
                shorts: &[
                    ('c', Short::Flag),
                    ('C', Short::Flag),
                    ('d', Short::Flag),
                    ('s', Short::Flag),
                ],
                longs: &[],
                count: false,
                operands: Operands::Sets,
            },
            Self::Grep => Spec {
                shorts: GREP_SHORTS,
                longs: &[
                    ("line-buffered", Long::Flag),
                    ("color", Long::OptionalValue),
                    ("colour", Long::OptionalValue),
                ],
                count: false,
                operands: Operands::Pattern { option: 'e' },
            },
            Self::Rg => Spec {
                shorts: RG_SHORTS,
                longs: RG_LONGS,
                count: false,
                operands: Operands::Pattern { option: 'e' },
            },
        }
    }
}

/// Whether `name` with `args` (their values, after quoting) is a safe filter: a known filter, only options from its
/// allowlist, and no operand that names a file.
pub fn accepts(name: &str, args: &[String]) -> bool {
    Filter::named(name).is_some_and(|filter| filter.spec().accepts(args))
}

impl Spec {
    fn accepts(&self, args: &[String]) -> bool {
        let mut operands = 0usize;
        let mut pattern_given = false;
        let mut options_ended = false;
        let mut rest = args.iter();
        while let Some(arg) = rest.next() {
            if options_ended || arg == "-" || !arg.starts_with('-') {
                operands += 1;
                continue;
            }
            if arg == "--" {
                options_ended = true;
                continue;
            }
            if let Some(long) = arg.strip_prefix("--") {
                let (name, value) = match long.split_once('=') {
                    Some((name, value)) => (name, Some(value)),
                    None => (long, None),
                };
                let Some((_, kind)) = self.longs.iter().find(|(known, _)| *known == name) else {
                    return false;
                };
                match (kind, value) {
                    (Long::Flag, Some(_)) => return false,
                    (Long::Value, None) if rest.next().is_none() => return false,
                    (Long::Flag | Long::OptionalValue | Long::Value, _) => {}
                }
                continue;
            }
            let cluster = &arg[1..];
            if self.count && cluster.chars().all(|c| c.is_ascii_digit()) {
                continue;
            }
            for (at, c) in cluster.char_indices() {
                let Some((_, kind)) = self.shorts.iter().find(|(known, _)| *known == c) else {
                    return false;
                };
                match kind {
                    Short::Flag => {}
                    Short::Value => {
                        if matches!(self.operands, Operands::Pattern { option } if option == c) {
                            pattern_given = true;
                        }
                        let attached = at + c.len_utf8() < cluster.len();
                        if !attached && rest.next().is_none() {
                            return false;
                        }
                        break;
                    }
                }
            }
        }
        match self.operands {
            Operands::None => operands == 0,
            Operands::Sets => (1..=2).contains(&operands),
            Operands::Pattern { .. } => operands == usize::from(!pattern_given),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(command: &str) -> bool {
        let mut words = command.split(' ').map(String::from);
        let name = words.next().unwrap();
        accepts(&name, &words.collect::<Vec<_>>())
    }

    #[test]
    fn each_filter_takes_its_own_options() {
        for command in [
            "head",
            "head -5",
            "head -n 5",
            "head -n5",
            "head -c 100",
            "tail -20",
            "tail -n 3",
            "tail -r",
            "wc -l",
            "wc -lw",
            "sort",
            "sort -rn",
            "sort -k2,2 -t ,",
            "sort -t, -k 2",
            "uniq -c",
            "uniq -f 1",
            "cut -d , -f 1",
            "cut -d, -f1,3",
            "tr a-z A-Z",
            "tr -d x",
            "tr -cd [:alnum:]",
            "grep x",
            "grep -in x",
            "grep -A3 x",
            "grep -C 2 x",
            "grep -e x",
            "grep -e x -e y",
            "grep --color x",
            "grep --color=always x",
            "grep x -n",
            "grep -- -x",
            "rg x",
            "rg -n -A 3 x",
            "rg --max-count 5 x",
            "rg --max-count=5 x",
            "rg --color always x",
            "rg --no-heading -N x",
            "rg -r $1 (x)",
            "rg -e x",
        ] {
            assert!(ok(command), "{command:?}");
        }
    }

    #[test]
    fn options_that_run_programs_or_open_files_are_refused() {
        for command in [
            "rg --pre sh x",
            "rg --pre=sh x",
            "rg -z x",
            "rg --search-zip x",
            "rg --hostname-bin sh x",
            "rg --ignore-file f x",
            "rg --files",
            "rg -L x",
            "sort --compress-program=sh",
            "sort -o out",
            "sort -T /tmp",
            "sort --files0-from=f",
            "grep -f patterns",
            "grep -r x",
            "grep -R x",
            "grep --include=* x",
            "tail -f -n",
            "head --lines=5",
            "cut --complement -f 1",
            "uniq -z",
        ] {
            assert!(!ok(command), "{command:?}");
        }
    }

    #[test]
    fn a_file_operand_is_refused() {
        for command in [
            "head ~/.ssh/id_ed25519",
            "head -n 5 secret",
            "tail -",
            "wc -l file",
            "sort file",
            "uniq in out",
            "cut -f1 file",
            "tr a b c",
            "grep x file",
            "grep -e x file",
            "grep -- x file",
            "rg x .",
            "rg -e x src",
        ] {
            assert!(!ok(command), "{command:?}");
        }
    }

    #[test]
    fn a_value_option_needs_its_value() {
        for command in ["head -n", "grep -e", "rg --max-count", "cut -d", "grep -A"] {
            assert!(!ok(command), "{command:?}");
        }
        assert!(!ok("grep"), "grep needs a pattern");
        assert!(!ok("tr"), "tr needs a set");
        assert!(!ok("rg --trim=x x"), "a flag takes no value");
    }

    #[test]
    fn other_programs_are_not_filters() {
        for command in [
            "sh",
            "xargs rm",
            "awk {print}",
            "sed s/a/b/",
            "jq .",
            "find . -exec rm {} ;",
            "tee out",
            "cat",
        ] {
            assert!(!ok(command), "{command:?}");
        }
    }
}
