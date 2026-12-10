//! Highlighting with Tree-sitter: each language's grammar and queries, the table that maps the queries' capture names
//! onto [`Meaning`]s, and a cache of results by content. Configurations are built on first use (Swift's takes about
//! 180 ms); highlighting is synchronous and meant for blocking threads, never a session's task.

use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex, OnceLock},
    time::{Duration, Instant},
};

use tree_sitter_highlight::{HighlightConfiguration, HighlightEvent, Highlighter};

use super::{Highlighted, Language, Meaning, Run};

/// Larger code is returned plain: parsing it would hold a blocking thread too long for a view.
pub const MAX_INPUT: usize = 2 * 1024 * 1024;

/// Highlighting that takes longer is abandoned and the code returned plain.
const DEADLINE: Duration = Duration::from_secs(2);

/// How much code text the cache keeps.
const CACHE_BUDGET: usize = 16 * 1024 * 1024;

/// Every capture name the bundled highlight queries use, and its meaning; `None` is plain. Listing a plain name still
/// matters: it starts a plain run, so a variable inside a string interpolation, or the code in a Markdown fence, isn't
/// colored as what contains it. The capture test fails when a grammar brings a name this table lacks.
const CAPTURES: &[(&str, Option<Meaning>)] = &[
    ("attribute", Some(Meaning::Attribute)),
    ("boolean", Some(Meaning::Constant)),
    ("character.special", Some(Meaning::Escape)),
    ("charset", Some(Meaning::Keyword)),
    ("comment", Some(Meaning::Comment)),
    ("comment.documentation", Some(Meaning::Comment)),
    ("conditional", Some(Meaning::Keyword)),
    ("constant", Some(Meaning::Constant)),
    ("constant.builtin", Some(Meaning::Constant)),
    ("constant.macro", Some(Meaning::Constant)),
    ("constructor", Some(Meaning::Type)),
    ("delimiter", Some(Meaning::Punctuation)),
    ("embedded", None),
    ("escape", Some(Meaning::Escape)),
    ("field", Some(Meaning::Property)),
    ("function", Some(Meaning::Function)),
    ("function.builtin", Some(Meaning::Function)),
    ("function.call", Some(Meaning::Function)),
    ("function.macro", Some(Meaning::Function)),
    ("function.method", Some(Meaning::Function)),
    ("function.special", Some(Meaning::Function)),
    ("import", Some(Meaning::Keyword)),
    ("keyframes", Some(Meaning::Keyword)),
    ("keyword", Some(Meaning::Keyword)),
    ("keyword.conditional", Some(Meaning::Keyword)),
    ("keyword.conditional.ternary", Some(Meaning::Operator)),
    ("keyword.coroutine", Some(Meaning::Keyword)),
    ("keyword.directive", Some(Meaning::Keyword)),
    ("keyword.exception", Some(Meaning::Keyword)),
    ("keyword.function", Some(Meaning::Keyword)),
    ("keyword.import", Some(Meaning::Keyword)),
    ("keyword.modifier", Some(Meaning::Keyword)),
    ("keyword.operator", Some(Meaning::Keyword)),
    ("keyword.repeat", Some(Meaning::Keyword)),
    ("keyword.return", Some(Meaning::Keyword)),
    ("keyword.type", Some(Meaning::Keyword)),
    ("label", Some(Meaning::Label)),
    ("media", Some(Meaning::Keyword)),
    ("method", Some(Meaning::Function)),
    ("method.call", Some(Meaning::Function)),
    ("module", Some(Meaning::Module)),
    ("namespace", Some(Meaning::Module)),
    ("none", None),
    ("number", Some(Meaning::Number)),
    ("number.float", Some(Meaning::Number)),
    ("operator", Some(Meaning::Operator)),
    ("parameter", Some(Meaning::Variable)),
    ("preproc", Some(Meaning::Keyword)),
    ("property", Some(Meaning::Property)),
    ("punctuation.bracket", Some(Meaning::Punctuation)),
    ("punctuation.delimiter", Some(Meaning::Punctuation)),
    ("punctuation.special", Some(Meaning::Punctuation)),
    ("repeat", Some(Meaning::Keyword)),
    ("spell", None),
    ("string", Some(Meaning::String)),
    ("string.escape", Some(Meaning::Escape)),
    ("string.regexp", Some(Meaning::String)),
    ("string.special", Some(Meaning::String)),
    ("string.special.key", Some(Meaning::Property)),
    ("supports", Some(Meaning::Keyword)),
    ("tag", Some(Meaning::Tag)),
    ("tag.error", Some(Meaning::Tag)),
    ("text.emphasis", None),
    ("text.literal", Some(Meaning::String)),
    ("text.reference", Some(Meaning::Link)),
    ("text.strong", None),
    ("text.title", Some(Meaning::Heading)),
    ("text.uri", Some(Meaning::Link)),
    ("type", Some(Meaning::Type)),
    ("type.builtin", Some(Meaning::Type)),
    ("variable", Some(Meaning::Variable)),
    ("variable.builtin", Some(Meaning::Keyword)),
    ("variable.member", Some(Meaning::Property)),
    ("variable.parameter", Some(Meaning::Variable)),
];

/// What a configuration is built from: a [`Language`], or Markdown's inline grammar, which only its block grammar
/// injects.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Grammar {
    Language(Language),
    MarkdownInline,
}

impl Grammar {
    const COUNT: usize = Language::ALL.len() + 1;

    fn index(self) -> usize {
        match self {
            Grammar::Language(language) => Language::ALL
                .iter()
                .position(|l| *l == language)
                .expect("every language is in ALL"),
            Grammar::MarkdownInline => Language::ALL.len(),
        }
    }

    /// The grammar an injection query names: a language, Markdown's inline grammar, or none (`regex`, `jsdoc`,
    /// `comment`, `latex`, an unknown fence name).
    fn injected(name: &str) -> Option<Grammar> {
        match name {
            "markdown_inline" => Some(Grammar::MarkdownInline),
            other => Language::from_name(other).map(Grammar::Language),
        }
    }

    /// The grammar, and its highlights, injections, and locals queries. When patterns match the same node, the last
    /// one wins, so a query that refines another follows it: TypeScript's (which holds only what it adds) and JSX's
    /// follow JavaScript's, whose `(identifier) @variable` they refine. Piton's [`Additions`] go around the result.
    fn source(self) -> (tree_sitter::Language, String, String, String) {
        let (language, highlights, injections, locals) = self.bundled();
        let additions = self.additions();
        let highlights = [additions.fallbacks, &highlights, additions.refinements].join("\n");
        (language, highlights, injections, locals)
    }

    /// Piton's additions to the grammar's highlights.
    fn additions(self) -> Additions {
        let none = Additions {
            fallbacks: "",
            refinements: "",
        };
        match self {
            Grammar::Language(Language::Rust) => Additions {
                fallbacks: RUST_FALLBACKS,
                refinements: RUST_REFINEMENTS,
            },
            Grammar::Language(Language::Swift) => Additions {
                fallbacks: "",
                refinements: SWIFT_REFINEMENTS,
            },
            Grammar::Language(Language::Typescript | Language::Tsx) => Additions {
                fallbacks: TYPESCRIPT_FALLBACKS,
                refinements: "",
            },
            Grammar::Language(Language::Javascript) => Additions {
                fallbacks: JAVASCRIPT_FALLBACKS,
                refinements: "",
            },
            Grammar::Language(Language::Python) => Additions {
                fallbacks: BRACKETS_AND_DELIMITERS,
                refinements: PYTHON_REFINEMENTS,
            },
            Grammar::Language(Language::Bash) => Additions {
                fallbacks: BASH_FALLBACKS,
                refinements: "",
            },
            Grammar::Language(Language::Html) => Additions {
                fallbacks: HTML_FALLBACKS,
                refinements: "",
            },
            Grammar::Language(Language::Css) => Additions {
                fallbacks: CSS_FALLBACKS,
                refinements: "",
            },
            Grammar::Language(Language::Go) => Additions {
                fallbacks: GO_FALLBACKS,
                refinements: GO_REFINEMENTS,
            },
            Grammar::Language(Language::C) => Additions {
                fallbacks: C_FALLBACKS,
                refinements: "",
            },
            // JSON's query is Piton's own; the rest capture what they parse.
            Grammar::Language(
                Language::Json | Language::Lua | Language::Toml | Language::Yaml | Language::Markdown,
            )
            | Grammar::MarkdownInline => none,
        }
    }

    /// The grammar and its queries as bundled, or Piton's own where it keeps one.
    fn bundled(self) -> (tree_sitter::Language, String, String, String) {
        let javascript = || {
            [
                tree_sitter_javascript::HIGHLIGHT_QUERY,
                tree_sitter_javascript::JSX_HIGHLIGHT_QUERY,
            ]
            .join("\n")
        };
        let owned = |highlights: &str, injections: &str, locals: &str| {
            (highlights.to_string(), injections.to_string(), locals.to_string())
        };
        let (language, (highlights, injections, locals)): (tree_sitter::Language, _) = match self {
            Grammar::Language(Language::Rust) => (
                tree_sitter_rust::LANGUAGE.into(),
                owned(
                    tree_sitter_rust::HIGHLIGHTS_QUERY,
                    tree_sitter_rust::INJECTIONS_QUERY,
                    "",
                ),
            ),
            Grammar::Language(Language::Swift) => (
                tree_sitter_swift::LANGUAGE.into(),
                owned(
                    tree_sitter_swift::HIGHLIGHTS_QUERY,
                    tree_sitter_swift::INJECTIONS_QUERY,
                    tree_sitter_swift::LOCALS_QUERY,
                ),
            ),
            Grammar::Language(Language::Typescript) => (
                tree_sitter_typescript::LANGUAGE_TYPESCRIPT.into(),
                (
                    [
                        tree_sitter_javascript::HIGHLIGHT_QUERY,
                        tree_sitter_typescript::HIGHLIGHTS_QUERY,
                    ]
                    .join("\n"),
                    tree_sitter_javascript::INJECTIONS_QUERY.to_string(),
                    [
                        tree_sitter_javascript::LOCALS_QUERY,
                        tree_sitter_typescript::LOCALS_QUERY,
                    ]
                    .join("\n"),
                ),
            ),
            Grammar::Language(Language::Tsx) => (
                tree_sitter_typescript::LANGUAGE_TSX.into(),
                (
                    [&javascript(), tree_sitter_typescript::HIGHLIGHTS_QUERY].join("\n"),
                    tree_sitter_javascript::INJECTIONS_QUERY.to_string(),
                    tree_sitter_javascript::LOCALS_QUERY.to_string(),
                ),
            ),
            Grammar::Language(Language::Javascript) => (
                tree_sitter_javascript::LANGUAGE.into(),
                (
                    javascript(),
                    tree_sitter_javascript::INJECTIONS_QUERY.to_string(),
                    tree_sitter_javascript::LOCALS_QUERY.to_string(),
                ),
            ),
            Grammar::Language(Language::Lua) => (
                tree_sitter_lua::LANGUAGE.into(),
                owned(
                    tree_sitter_lua::HIGHLIGHTS_QUERY,
                    tree_sitter_lua::INJECTIONS_QUERY,
                    tree_sitter_lua::LOCALS_QUERY,
                ),
            ),
            Grammar::Language(Language::Python) => (
                tree_sitter_python::LANGUAGE.into(),
                owned(tree_sitter_python::HIGHLIGHTS_QUERY, "", ""),
            ),
            Grammar::Language(Language::Bash) => (
                tree_sitter_bash::LANGUAGE.into(),
                owned(tree_sitter_bash::HIGHLIGHT_QUERY, "", ""),
            ),
            Grammar::Language(Language::Json) => (tree_sitter_json::LANGUAGE.into(), owned(JSON_HIGHLIGHTS, "", "")),
            Grammar::Language(Language::Toml) => (
                tree_sitter_toml_ng::LANGUAGE.into(),
                owned(tree_sitter_toml_ng::HIGHLIGHTS_QUERY, "", ""),
            ),
            Grammar::Language(Language::Yaml) => (
                tree_sitter_yaml::LANGUAGE.into(),
                owned(tree_sitter_yaml::HIGHLIGHTS_QUERY, "", ""),
            ),
            Grammar::Language(Language::Markdown) => (
                tree_sitter_md::LANGUAGE.into(),
                owned(MARKDOWN_BLOCK_HIGHLIGHTS, MARKDOWN_BLOCK_INJECTIONS, ""),
            ),
            Grammar::MarkdownInline => (
                tree_sitter_md::INLINE_LANGUAGE.into(),
                owned(
                    tree_sitter_md::HIGHLIGHT_QUERY_INLINE,
                    tree_sitter_md::INJECTION_QUERY_INLINE,
                    "",
                ),
            ),
            Grammar::Language(Language::Html) => (
                tree_sitter_html::LANGUAGE.into(),
                owned(
                    tree_sitter_html::HIGHLIGHTS_QUERY,
                    tree_sitter_html::INJECTIONS_QUERY,
                    "",
                ),
            ),
            Grammar::Language(Language::Css) => (
                tree_sitter_css::LANGUAGE.into(),
                owned(tree_sitter_css::HIGHLIGHTS_QUERY, "", ""),
            ),
            Grammar::Language(Language::Go) => (
                tree_sitter_go::LANGUAGE.into(),
                owned(tree_sitter_go::HIGHLIGHTS_QUERY, "", ""),
            ),
            Grammar::Language(Language::C) => (
                tree_sitter_c::LANGUAGE.into(),
                owned(tree_sitter_c::HIGHLIGHT_QUERY, "", ""),
            ),
        };
        (language, highlights, injections, locals)
    }

    fn name(self) -> &'static str {
        match self {
            Grammar::Language(language) => language.name(),
            Grammar::MarkdownInline => "markdown_inline",
        }
    }
}

// Where a bundled query doesn't fit how the highlighter resolves it, Piton keeps its own. When several patterns match
// one node, the highlighter keeps the last; and an injection covers only the node's own text unless it includes its
// children.

/// What Piton adds around a grammar's bundled highlights, where they leave code plain or color it too broadly.
/// `fallbacks` go before the bundled query, so any bundled capture of the same node still wins; `refinements` go after
/// it, so they win. A fallback on a child of a node the bundled query captures whole takes over that child's text (the
/// innermost capture colors it): a refinement restores those children, as Rust's attributes need.
struct Additions {
    fallbacks: &'static str,
    refinements: &'static str,
}

/// Brackets and delimiters, for grammars whose bundled query leaves them out.
const BRACKETS_AND_DELIMITERS: &str = r#"
["(" ")" "[" "]" "{" "}"] @punctuation.bracket
["," "." ":" ";"] @punctuation.delimiter
"#;

/// Rust: identifiers, module paths, labels, and the operators tree-sitter-rust's query leaves out. Its own
/// uppercase-to-type and call patterns still win over these.
const RUST_FALLBACKS: &str = r#"
(identifier) @variable
(mod_item name: (identifier) @module)
(scoped_identifier path: (identifier) @module)
(scoped_identifier path: (scoped_identifier name: (identifier) @module))
(scoped_type_identifier path: (identifier) @module)
(scoped_type_identifier path: (scoped_identifier name: (identifier) @module))
(scoped_use_list path: (identifier) @module)
(scoped_use_list path: (scoped_identifier name: (identifier) @module))
(label (identifier) @label)
[
  "=" "==" "!=" "<" "<=" ">" ">=" "+" "-" "/" "%" "+=" "-=" "*=" "/=" "%=" "&=" "|=" "^=" "<<=" ">>="
  "&&" "||" "!" "|" "^" "<<" ">>" ".." "..=" "..." "=>" "->" "?"
] @operator
"#;

/// Rust: constants, which tree-sitter-rust's pattern misses (its regex ends in a stray `'`); and an attribute's names
/// and the lowercase names and `=` in its arguments keep the attribute color, which the fallbacks would otherwise take
/// over (tree-sitter-rust's query captures only the whole attribute).
const RUST_REFINEMENTS: &str = r#"
((identifier) @constant (#match? @constant "^[A-Z][A-Z0-9_]+$"))
(attribute_item (attribute (identifier) @attribute))
(inner_attribute_item (attribute (identifier) @attribute))
(attribute_item (attribute (scoped_identifier (identifier) @attribute)))
(inner_attribute_item (attribute (scoped_identifier (identifier) @attribute)))
(attribute_item (attribute "=" @attribute))
(inner_attribute_item (attribute "=" @attribute))
(inner_attribute_item "!" @attribute)
((attribute_item (attribute arguments: (token_tree (identifier) @attribute))) (#match? @attribute "^[a-z_]"))
((inner_attribute_item (attribute arguments: (token_tree (identifier) @attribute))) (#match? @attribute "^[a-z_]"))
((attribute_item (attribute arguments: (token_tree (token_tree (identifier) @attribute)))) (#match? @attribute "^[a-z_]"))
((inner_attribute_item (attribute arguments: (token_tree (token_tree (identifier) @attribute)))) (#match? @attribute "^[a-z_]"))
(attribute_item (attribute arguments: (token_tree "=" @attribute)))
(inner_attribute_item (attribute arguments: (token_tree "=" @attribute)))
(attribute_item (attribute arguments: (token_tree (token_tree "=" @attribute))))
(inner_attribute_item (attribute arguments: (token_tree (token_tree "=" @attribute))))
"#;

/// Swift: an import's path is a module, not the variable tree-sitter-swift's query makes every identifier.
const SWIFT_REFINEMENTS: &str = r#"
(import_declaration (identifier (simple_identifier) @module))
"#;

/// JavaScript: shorthand properties (`{ a, b }`), and the `:` and `?` tree-sitter-javascript's query leaves out.
const JAVASCRIPT_FALLBACKS: &str = r#"
[(shorthand_property_identifier) (shorthand_property_identifier_pattern)] @variable
":" @punctuation.delimiter
"?" @operator
"#;

/// TypeScript and TSX: JavaScript's, and a mapped type's `?:` (`[K in T]?: V`).
const TYPESCRIPT_FALLBACKS: &str = r#"
[(shorthand_property_identifier) (shorthand_property_identifier_pattern)] @variable
[":" "?:"] @punctuation.delimiter
"?" @operator
"#;

/// Python: an import's module path.
const PYTHON_REFINEMENTS: &str = r#"
(import_statement name: (dotted_name (identifier) @module))
(import_statement name: (aliased_import name: (dotted_name (identifier) @module) alias: (identifier) @module))
(import_from_statement module_name: (dotted_name (identifier) @module))
"#;

/// Bash: the punctuation, operators, declaration keywords, and test operators tree-sitter-bash's query leaves out.
/// Command arguments stay plain: they're literal words.
const BASH_FALLBACKS: &str = r#"
["(" ")" "{" "}" "[" "]" "[[" "]]" "((" "))"] @punctuation.bracket
[";" ";;" ";&" ";;&"] @punctuation.delimiter
["$(" "${" "$((" "`"] @punctuation.special
["=" "+=" "==" "!=" "=~" "!" "||" "&" "&>" "&>>" ">&" "<&" ">|" "<<" "<<-" "<<<" "<&-" ">&-" "|&"] @operator
(test_operator) @operator
["local" "declare" "readonly" "typeset" "unsetenv"] @keyword
(special_variable_name) @property
(number) @number
"#;

/// HTML: a doctype's `<!`, an attribute's `=`, its value's quotes, and character references.
const HTML_FALLBACKS: &str = r#"
"<!" @punctuation.bracket
"=" @operator
(quoted_attribute_value) @string
(entity) @escape
"#;

/// CSS: keyword values (`red`, `auto`) and attribute selectors' brackets.
const CSS_FALLBACKS: &str = r#"
(plain_value) @constant
["[" "]"] @punctuation.bracket
"#;

/// Go: package names, brackets, and delimiters.
const GO_FALLBACKS: &str = r#"
(package_identifier) @module
["(" ")" "[" "]" "{" "}"] @punctuation.bracket
["," "." ":" ";"] @punctuation.delimiter
"#;

/// Go: functions and methods, which tree-sitter-go's query captures before its generic identifier patterns, so those
/// would win.
const GO_REFINEMENTS: &str = r#"
(call_expression function: (identifier) @function)
(call_expression function: (selector_expression field: (field_identifier) @function.method))
(function_declaration name: (identifier) @function)
(method_declaration name: (field_identifier) @function.method)
(qualified_type package: (package_identifier) @module)
"#;

/// C: brackets, delimiters, and the operators tree-sitter-c's query leaves out.
const C_FALLBACKS: &str = r#"
["(" ")" "[" "]" "{" "}"] @punctuation.bracket
["," ":"] @punctuation.delimiter
[
  "/" "%" "<=" ">=" "!" "~" "^" "|" "<<" ">>" "?" "*=" "/=" "%=" "&=" "|=" "^=" "<<=" ">>="
] @operator
"#;

/// JSON's highlights: tree-sitter-json's, with the key pattern after `(string) @string`, so keys are keys, and its
/// brackets and delimiters.
const JSON_HIGHLIGHTS: &str = r#"
["{" "}" "[" "]"] @punctuation.bracket
["," ":"] @punctuation.delimiter
(string) @string
(pair key: (_) @string.special.key)
(number) @number
[(null) (true) (false)] @constant.builtin
(escape_sequence) @escape
(comment) @comment
"#;

/// Markdown's block injections: tree-sitter-md's, with the inline grammar's injection including its children, without
/// which a paragraph's inline markup comes out plain.
const MARKDOWN_BLOCK_INJECTIONS: &str = r#"
(fenced_code_block
  (info_string (language) @injection.language)
  (code_fence_content) @injection.content)
((html_block) @injection.content (#set! injection.language "html"))
(document . (section . (thematic_break) (_) @injection.content (thematic_break)) (#set! injection.language "yaml"))
((minus_metadata) @injection.content (#set! injection.language "yaml"))
((plus_metadata) @injection.content (#set! injection.language "toml"))
((inline) @injection.content (#set! injection.language "markdown_inline") (#set! injection.include-children))
"#;

/// Markdown's block highlights: tree-sitter-md's, except that a fenced block and its content get no capture of their
/// own (the bundled query marks them `@text.literal` and `@none`), so the code injected into them keeps its meanings,
/// and the fence's language is a label.
const MARKDOWN_BLOCK_HIGHLIGHTS: &str = r#"
(atx_heading (inline) @text.title)
(setext_heading (paragraph) @text.title)
[
  (atx_h1_marker) (atx_h2_marker) (atx_h3_marker) (atx_h4_marker) (atx_h5_marker) (atx_h6_marker)
  (setext_h1_underline) (setext_h2_underline)
] @punctuation.special
[(link_title) (indented_code_block)] @text.literal
(fenced_code_block_delimiter) @punctuation.delimiter
(info_string (language) @label)
(link_destination) @text.uri
(link_label) @text.reference
[
  (list_marker_plus) (list_marker_minus) (list_marker_star) (list_marker_dot) (list_marker_parenthesis)
  (thematic_break)
] @punctuation.special
[(block_continuation) (block_quote_marker)] @punctuation.special
(backslash_escape) @string.escape
"#;

/// Each grammar's configuration, built on first use. The bundled queries are compiled in, so one that doesn't build
/// is a defect the capture test catches; in a release it leaves that language plain.
static CONFIGS: [OnceLock<Option<HighlightConfiguration>>; Grammar::COUNT] =
    [const { OnceLock::new() }; Grammar::COUNT];

fn config(grammar: Grammar) -> Option<&'static HighlightConfiguration> {
    CONFIGS[grammar.index()]
        .get_or_init(|| {
            let (language, highlights, injections, locals) = grammar.source();
            let mut config =
                HighlightConfiguration::new(language, grammar.name(), &highlights, &injections, &locals).ok()?;
            config.configure(&CAPTURES.iter().map(|(name, _)| *name).collect::<Vec<_>>());
            Some(config)
        })
        .as_ref()
}

/// `code` in `language`, as lines of runs: plain when there is no language, the code is larger than [`MAX_INPUT`],
/// or highlighting fails or takes longer than its deadline. Results are cached by content.
pub fn highlight(language: Option<Language>, code: &str) -> Arc<Highlighted> {
    let Some(language) = language else {
        return Arc::new(Highlighted::plain(code));
    };
    if code.len() > MAX_INPUT {
        return Arc::new(Highlighted::plain(code));
    }
    if let Some(hit) = CACHE.lock().unwrap_or_else(|e| e.into_inner()).get(language, code) {
        return hit;
    }
    let highlighted = Arc::new(run(language, code).unwrap_or_else(|| Highlighted::plain(code)));
    CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(language, code, highlighted.clone());
    highlighted
}

/// Highlights `code`, or `None` when it fails or passes the deadline.
fn run(language: Language, code: &str) -> Option<Highlighted> {
    let configuration = config(Grammar::Language(language))?;
    let deadline = Instant::now() + DEADLINE;
    let mut highlighter = Highlighter::new();
    let events = highlighter
        .highlight(configuration, code.as_bytes(), None, None, |name| {
            Grammar::injected(name).and_then(config)
        })
        .ok()?;
    let mut lines = Lines::default();
    // The meaning of each open capture, innermost last: text takes the innermost one's.
    let mut open: Vec<Option<Meaning>> = Vec::new();
    for (count, event) in events.enumerate() {
        if count % 1024 == 0 && Instant::now() > deadline {
            return None;
        }
        match event.ok()? {
            HighlightEvent::HighlightStart(highlight) => {
                open.push(CAPTURES.get(highlight.0).and_then(|(_, meaning)| *meaning));
            }
            HighlightEvent::HighlightEnd => {
                open.pop();
            }
            HighlightEvent::Source { start, end } => {
                lines.push(code.get(start..end)?, open.last().copied().flatten());
            }
        }
    }
    Some(lines.finish(code))
}

/// Text split into lines of runs as it streams in, adjacent runs of one meaning joined.
#[derive(Default)]
struct Lines {
    done: Vec<Vec<Run>>,
    current: Vec<Run>,
}

impl Lines {
    fn push(&mut self, text: &str, meaning: Option<Meaning>) {
        let mut parts = text.split('\n');
        if let Some(first) = parts.next() {
            self.append(first, meaning);
        }
        for part in parts {
            self.done.push(std::mem::take(&mut self.current));
            self.append(part, meaning);
        }
    }

    fn append(&mut self, text: &str, meaning: Option<Meaning>) {
        if text.is_empty() {
            return;
        }
        match self.current.last_mut() {
            Some(last) if last.meaning == meaning => last.text.push_str(text),
            Some(_) | None => self.current.push(Run {
                text: text.to_string(),
                meaning,
            }),
        }
    }

    /// The lines, counted as [`Highlighted`] counts them for `code`.
    fn finish(mut self, code: &str) -> Highlighted {
        if !code.is_empty() && !code.ends_with('\n') {
            self.done.push(self.current);
        }
        Highlighted { lines: self.done }
    }
}

/// Results by language and code, least recently used dropped first once the code they hold passes [`CACHE_BUDGET`].
static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(|| Mutex::new(Cache::new(CACHE_BUDGET)));

struct Cache {
    budget: usize,
    held: usize,
    tick: u64,
    /// By the hash of the language and code; the entry keeps its code, so a hash collision is a miss.
    entries: HashMap<u64, Entry>,
}

struct Entry {
    language: Language,
    code: String,
    highlighted: Arc<Highlighted>,
    used: u64,
}

fn key(language: Language, code: &str) -> u64 {
    use std::hash::{BuildHasher, BuildHasherDefault, DefaultHasher};
    BuildHasherDefault::<DefaultHasher>::default().hash_one((language, code))
}

impl Cache {
    fn new(budget: usize) -> Self {
        Cache {
            budget,
            held: 0,
            tick: 0,
            entries: HashMap::new(),
        }
    }

    fn get(&mut self, language: Language, code: &str) -> Option<Arc<Highlighted>> {
        self.tick += 1;
        let entry = self.entries.get_mut(&key(language, code))?;
        if entry.language != language || entry.code != code {
            return None;
        }
        entry.used = self.tick;
        Some(entry.highlighted.clone())
    }

    fn insert(&mut self, language: Language, code: &str, highlighted: Arc<Highlighted>) {
        if code.len() > self.budget {
            return;
        }
        self.tick += 1;
        let entry = Entry {
            language,
            code: code.to_string(),
            highlighted,
            used: self.tick,
        };
        if let Some(replaced) = self.entries.insert(key(language, code), entry) {
            self.held -= replaced.code.len();
        }
        self.held += code.len();
        while self.held > self.budget {
            let Some(oldest) = self.entries.iter().min_by_key(|(_, e)| e.used).map(|(k, _)| *k) else {
                break;
            };
            if let Some(removed) = self.entries.remove(&oldest) {
                self.held -= removed.code.len();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The runs of `code` with a meaning, as `(text, meaning)`, line by line.
    fn meanings(language: Language, code: &str) -> Vec<Vec<(String, Option<Meaning>)>> {
        run(language, code)
            .expect("highlights")
            .lines
            .into_iter()
            .map(|line| line.into_iter().map(|r| (r.text, r.meaning)).collect())
            .collect()
    }

    fn has(language: Language, code: &str, text: &str, meaning: Meaning) -> bool {
        meanings(language, code)
            .iter()
            .flatten()
            .any(|(t, m)| t == text && *m == Some(meaning))
    }

    /// Every grammar's configuration builds, and every capture name its highlight query defines is in the table, so a
    /// grammar update can't leave one unmapped.
    #[test]
    fn every_query_builds_and_every_capture_is_mapped() {
        let grammars = Language::ALL
            .iter()
            .map(|l| Grammar::Language(*l))
            .chain([Grammar::MarkdownInline]);
        for grammar in grammars {
            assert!(config(grammar).is_some(), "{} doesn't build", grammar.name());
            let (language, highlights, _, _) = grammar.source();
            let query = tree_sitter::Query::new(&language, &highlights).unwrap();
            let unmapped: Vec<&str> = query
                .capture_names()
                .iter()
                .copied()
                .filter(|name| !name.starts_with('_') && !name.starts_with("injection.") && !name.starts_with("local."))
                .filter(|name| !CAPTURES.iter().any(|(known, _)| known == name))
                .collect();
            assert!(
                unmapped.is_empty(),
                "{}: unmapped captures {unmapped:?}",
                grammar.name()
            );
        }
    }

    #[test]
    fn the_table_is_sorted_and_unique() {
        assert!(CAPTURES.windows(2).all(|w| w[0].0 < w[1].0));
    }

    #[test]
    fn each_language_highlights_its_basics() {
        let cases: &[(Language, &str, &str, Meaning)] = &[
            (Language::Rust, "fn main() { let s = \"hi\"; }", "fn", Meaning::Keyword),
            (
                Language::Rust,
                "fn main() { let s = \"hi\"; }",
                "\"hi\"",
                Meaning::String,
            ),
            (
                Language::Swift,
                "func f() -> Int { return 1 }",
                "func",
                Meaning::Keyword,
            ),
            (Language::Swift, "let x = \"a\"", "\"a\"", Meaning::String),
            (Language::Typescript, "const x: number = 1", "number", Meaning::Type),
            (Language::Typescript, "const x = 1", "const", Meaning::Keyword),
            (Language::Tsx, "const a = <div className=\"x\" />", "div", Meaning::Tag),
            (
                Language::Javascript,
                "function f() { return 'a' }",
                "function",
                Meaning::Keyword,
            ),
            (Language::Javascript, "const a = <b>x</b>", "b", Meaning::Tag),
            (Language::Lua, "local x = 1 -- note", "local", Meaning::Keyword),
            (Language::Lua, "local x = 1 -- note", "-- note", Meaning::Comment),
            (Language::Python, "def f():\n    return 1", "def", Meaning::Keyword),
            (Language::Bash, "echo \"hi\" # c", "# c", Meaning::Comment),
            (Language::Json, "{\"a\": 1}", "\"a\"", Meaning::Property),
            (Language::Json, "{\"a\": 1}", "1", Meaning::Number),
            (Language::Toml, "[a]\nb = \"c\"", "\"c\"", Meaning::String),
            (Language::Yaml, "a: true", "true", Meaning::Constant),
            (Language::Markdown, "# Title\n", "Title", Meaning::Heading),
            (Language::Html, "<p class=\"x\">t</p>", "p", Meaning::Tag),
            (Language::Html, "<p class=\"x\">t</p>", "class", Meaning::Attribute),
            (Language::Css, "a { color: red; }", "color", Meaning::Property),
            (Language::Go, "package main\nfunc f() {}", "func", Meaning::Keyword),
            (Language::C, "int main(void) { return 0; }", "return", Meaning::Keyword),
        ];
        for (language, code, text, meaning) in cases {
            assert!(
                has(*language, code, text, *meaning),
                "{language:?}: {text:?} as {meaning:?} in {:?}",
                meanings(*language, code)
            );
        }
    }

    /// What the bundled queries leave plain, Piton's additions color: identifiers, module paths, operators, and
    /// punctuation; and what they capture whole keeps its meaning inside.
    #[test]
    fn additions_color_what_the_bundled_queries_leave_plain() {
        let rust = "use std::fmt;\nmod util;\nconst MAX_SIZE: u8 = 1;\nfn f(a: u8) -> u8 { let b = a + 1; match b { _ => b } }\n";
        let attributes = "#[derive(Debug)]\n#[cfg(feature = \"x\")]\n#![allow(dead_code)]\nstruct S;\n";
        let cases: &[(Language, &str, &str, Meaning)] = &[
            (Language::Rust, rust, "std", Meaning::Module),
            (Language::Rust, rust, "util", Meaning::Module),
            (Language::Rust, rust, "MAX_SIZE", Meaning::Constant),
            (Language::Rust, rust, "a", Meaning::Variable),
            (Language::Rust, rust, "b", Meaning::Variable),
            (Language::Rust, rust, "=", Meaning::Operator),
            (Language::Rust, rust, "+", Meaning::Operator),
            (Language::Rust, rust, "->", Meaning::Operator),
            (Language::Rust, rust, "=>", Meaning::Operator),
            (Language::Rust, attributes, "derive", Meaning::Attribute),
            (Language::Rust, attributes, "Debug", Meaning::Type),
            (Language::Rust, attributes, "cfg", Meaning::Attribute),
            (Language::Rust, attributes, "feature = ", Meaning::Attribute),
            (Language::Rust, attributes, "\"x\"", Meaning::String),
            (Language::Rust, attributes, "dead_code", Meaning::Attribute),
            (
                Language::Swift,
                "import Foundation\nlet x = y",
                "Foundation",
                Meaning::Module,
            ),
            (Language::Swift, "import Foundation\nlet x = y", "y", Meaning::Variable),
            (
                Language::Typescript,
                "const { a } = b; let c?: number",
                "a",
                Meaning::Variable,
            ),
            (
                Language::Typescript,
                "const { a } = b; let c?: number",
                "b",
                Meaning::Variable,
            ),
            (Language::Typescript, "function f(p: string) {}", "p", Meaning::Variable),
            (
                Language::Typescript,
                "function f(p: string) {}",
                ":",
                Meaning::Punctuation,
            ),
            (Language::Javascript, "x ? y : z", "?", Meaning::Operator),
            (
                Language::Python,
                "import os.path\nfrom a import b\nf(x)",
                "os",
                Meaning::Module,
            ),
            (
                Language::Python,
                "import os.path\nfrom a import b\nf(x)",
                "a",
                Meaning::Module,
            ),
            (
                Language::Python,
                "import os.path\nfrom a import b\nf(x)",
                "(",
                Meaning::Punctuation,
            ),
            (
                Language::Python,
                "import os.path\nfrom a import b\nf(x)",
                "x",
                Meaning::Variable,
            ),
            (
                Language::Go,
                "package main\nfunc f() { fmt.Println(x) }",
                "main",
                Meaning::Module,
            ),
            (
                Language::Go,
                "package main\nfunc f() { fmt.Println(x) }",
                "Println",
                Meaning::Function,
            ),
            (
                Language::Go,
                "package main\nfunc f() { fmt.Println(x) }",
                "{",
                Meaning::Punctuation,
            ),
            (Language::C, "int f(int a) { return a / 2; }", "a", Meaning::Variable),
            (Language::C, "int f(int a) { return a / 2; }", "/", Meaning::Operator),
            (Language::C, "int f(int a) { return a / 2; }", "(", Meaning::Punctuation),
            (
                Language::Bash,
                "f() { local x=1; [ \"$x\" ]; }",
                "local",
                Meaning::Keyword,
            ),
            (Language::Bash, "f() { local x=1; [ \"$x\" ]; }", "=", Meaning::Operator),
            (
                Language::Bash,
                "f() { local x=1; [ \"$x\" ]; }",
                "[",
                Meaning::Punctuation,
            ),
            (Language::Json, "{\"a\": [1]}", "{", Meaning::Punctuation),
            (Language::Json, "{\"a\": [1]}", ":", Meaning::Punctuation),
            (Language::Html, "<p id=\"x\">a &amp; b</p>", "=", Meaning::Operator),
            (Language::Html, "<p id=\"x\">a &amp; b</p>", "&amp;", Meaning::Escape),
            (Language::Html, "<!DOCTYPE html>", "<!", Meaning::Punctuation),
            (Language::Bash, "cat <<EOF\nhi\nEOF\n", "<<", Meaning::Operator),
            (Language::Bash, "cat <<-EOF\n\thi\nEOF\n", "<<-", Meaning::Operator),
            (
                Language::Typescript,
                "type P = { [K in T]?: V }",
                "]?:",
                Meaning::Punctuation,
            ),
            (Language::Css, "a { margin: 0 auto; }", "auto", Meaning::Constant),
            (
                Language::Lua,
                "local function f(a) return a end",
                "a",
                Meaning::Variable,
            ),
        ];
        for (language, code, text, meaning) in cases {
            assert!(
                has(*language, code, text, *meaning),
                "{language:?}: {text:?} as {meaning:?} in {:?}",
                meanings(*language, code)
            );
        }
        // Prose stays plain.
        let html = meanings(Language::Html, "<p>Hello world</p>");
        assert!(
            html.iter().flatten().any(|(t, m)| t == "Hello world" && m.is_none()),
            "{html:?}"
        );
    }

    /// A comment spanning lines is a comment run on each of its lines.
    #[test]
    fn a_multiline_comment_is_split_per_line() {
        let lines = meanings(Language::Rust, "/* one\ntwo */\nfn x() {}\n");
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0], [("/* one".to_string(), Some(Meaning::Comment))]);
        assert_eq!(lines[1], [("two */".to_string(), Some(Meaning::Comment))]);
        assert_eq!(lines[2][0], ("fn".to_string(), Some(Meaning::Keyword)));
    }

    /// The runs of every line join back into the code's lines.
    #[test]
    fn runs_keep_the_text() {
        let code = "fn a() {\n    // b\r\n    \"c\\n\"\n}\n\nlet x = 1;";
        let highlighted = run(Language::Rust, code).unwrap();
        let joined: Vec<String> = (0..highlighted.lines.len()).map(|i| highlighted.line_text(i)).collect();
        assert_eq!(joined, code.split('\n').collect::<Vec<_>>());
        assert_eq!(highlighted, *highlight(Some(Language::Rust), code));
    }

    #[test]
    fn no_language_is_plain() {
        assert_eq!(*highlight(None, "fn x() {}\n"), Highlighted::plain("fn x() {}\n"));
        assert_eq!(highlight(None, "").lines.len(), 0);
    }

    /// Markdown's fenced code is highlighted as its fence's language, and its inline Markdown through the inline grammar.
    #[test]
    fn markdown_injects_fenced_code_and_inline_markup() {
        let code = "Some `code` here\n\n```rust\nfn x() {}\n```\n";
        assert!(
            has(Language::Markdown, code, "fn", Meaning::Keyword),
            "{:?}",
            meanings(Language::Markdown, code)
        );
        assert!(
            has(Language::Markdown, code, "`code`", Meaning::String)
                || has(Language::Markdown, code, "code", Meaning::String)
        );
        // A fence with an unknown language stays plain inside.
        let unknown = meanings(Language::Markdown, "```haskell\nmain = 1\n```\n");
        assert!(unknown[1].iter().all(|(_, m)| m.is_none()), "{unknown:?}");
    }

    #[test]
    fn the_cache_drops_the_least_recently_used_past_its_budget() {
        let mut cache = Cache::new(10);
        let value = || Arc::new(Highlighted::default());
        cache.insert(Language::Rust, "aaaa", value());
        cache.insert(Language::Rust, "bbbb", value());
        assert!(cache.get(Language::Rust, "aaaa").is_some());
        cache.insert(Language::Rust, "cccc", value());
        assert!(
            cache.get(Language::Rust, "bbbb").is_none(),
            "the least recently used goes"
        );
        assert!(cache.get(Language::Rust, "aaaa").is_some());
        assert!(cache.get(Language::Rust, "cccc").is_some());
        assert_eq!(cache.held, 8);
        cache.insert(Language::Rust, "far too long", value());
        assert!(
            cache.get(Language::Rust, "far too long").is_none(),
            "larger than the budget: never kept"
        );
    }

    /// Times a large input; `cargo test --release large_input -- --nocapture` prints release timings.
    #[test]
    fn large_input() {
        let unit = include_str!("../session/view.rs");
        let code: String = unit.lines().cycle().take(5000).collect::<Vec<_>>().join("\n");
        let started = Instant::now();
        let highlighted = run(Language::Rust, &code).expect("within the deadline");
        println!(
            "highlighted {} lines ({} bytes) of Rust in {:?}",
            highlighted.lines.len(),
            code.len(),
            started.elapsed()
        );
        assert_eq!(highlighted.lines.len(), code.lines().count());
    }
}
