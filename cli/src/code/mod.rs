//! Code as the apps show it: highlighted into lines of runs, each tagged with a [`Meaning`] from one fixed set (never a
//! color: themes color meanings), and the line diff of two highlighted versions. The core owns it so every client
//! shows the same thing and the apps carry no grammars. Tree-sitter's grammars do the parsing ([`highlight`]);
//! [`diff`] maps two whole versions' runs onto their changed lines, so a hunk never starts inside a comment or string.

mod diff;
mod highlight;

use std::path::Path;

use serde::Serialize;

pub use self::{
    diff::{CONTEXT_LINES, DiffLine, diff},
    highlight::{MAX_INPUT, highlight},
};

/// What a run of code is. One fixed set across every language: each grammar's captures map onto it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Meaning {
    Keyword,
    Type,
    /// A module or namespace path (`std::fmt`, Go's `fmt.`, `import os`).
    Module,
    Function,
    /// A variable or a parameter.
    Variable,
    Property,
    Constant,
    Number,
    String,
    /// An escape sequence in a string.
    Escape,
    Comment,
    Operator,
    Punctuation,
    /// A markup tag (`<div>`).
    Tag,
    /// An attribute or annotation (`#[derive]`, `@objc`, an HTML attribute).
    Attribute,
    Label,
    /// A Markdown heading.
    Heading,
    /// A Markdown link or URL.
    Link,
}

/// For the theme's test that every meaning has a checked token.
#[cfg(test)]
impl Meaning {
    pub const ALL: [Meaning; 18] = [
        Meaning::Keyword,
        Meaning::Type,
        Meaning::Module,
        Meaning::Function,
        Meaning::Variable,
        Meaning::Property,
        Meaning::Constant,
        Meaning::Number,
        Meaning::String,
        Meaning::Escape,
        Meaning::Comment,
        Meaning::Operator,
        Meaning::Punctuation,
        Meaning::Tag,
        Meaning::Attribute,
        Meaning::Label,
        Meaning::Heading,
        Meaning::Link,
    ];

    /// Its name on the wire (serde's) and in its theme token (`color.syntax.<name>`).
    pub fn name(self) -> &'static str {
        match self {
            Meaning::Keyword => "keyword",
            Meaning::Type => "type",
            Meaning::Module => "module",
            Meaning::Function => "function",
            Meaning::Variable => "variable",
            Meaning::Property => "property",
            Meaning::Constant => "constant",
            Meaning::Number => "number",
            Meaning::String => "string",
            Meaning::Escape => "escape",
            Meaning::Comment => "comment",
            Meaning::Operator => "operator",
            Meaning::Punctuation => "punctuation",
            Meaning::Tag => "tag",
            Meaning::Attribute => "attribute",
            Meaning::Label => "label",
            Meaning::Heading => "heading",
            Meaning::Link => "link",
        }
    }
}

/// A language the core has a grammar for. Adding one: its grammar crate, a variant here with its names, and its
/// queries in `highlight.rs`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Language {
    Rust,
    Swift,
    Typescript,
    Tsx,
    /// JavaScript, with JSX.
    Javascript,
    Lua,
    Python,
    Bash,
    Json,
    Toml,
    Yaml,
    Markdown,
    Html,
    Css,
    Go,
    C,
}

impl Language {
    pub const ALL: [Language; 16] = [
        Language::Rust,
        Language::Swift,
        Language::Typescript,
        Language::Tsx,
        Language::Javascript,
        Language::Lua,
        Language::Python,
        Language::Bash,
        Language::Json,
        Language::Toml,
        Language::Yaml,
        Language::Markdown,
        Language::Html,
        Language::Css,
        Language::Go,
        Language::C,
    ];

    /// The language a name stands for: a Markdown fence's info string (its first word), a grammar's injection name, or
    /// a common alias. Case-insensitive. `None` for anything else: there is no guessing.
    pub fn from_name(name: &str) -> Option<Language> {
        let name = name.split_whitespace().next()?.to_ascii_lowercase();
        let language = match name.as_str() {
            "rust" | "rs" => Language::Rust,
            "swift" => Language::Swift,
            "typescript" | "ts" | "mts" | "cts" => Language::Typescript,
            "tsx" => Language::Tsx,
            "javascript" | "js" | "jsx" | "mjs" | "cjs" | "node" => Language::Javascript,
            "lua" => Language::Lua,
            "python" | "py" | "python3" => Language::Python,
            "bash" | "sh" | "shell" | "zsh" | "console" | "shellsession" => Language::Bash,
            "json" | "jsonc" | "json5" => Language::Json,
            "toml" => Language::Toml,
            "yaml" | "yml" => Language::Yaml,
            "markdown" | "md" => Language::Markdown,
            "html" | "htm" | "xhtml" => Language::Html,
            "css" => Language::Css,
            "go" | "golang" => Language::Go,
            "c" | "h" => Language::C,
            _ => return None,
        };
        Some(language)
    }

    /// The language of a file, by its extension or, for shell startup files, its name.
    pub fn from_path(path: &Path) -> Option<Language> {
        let name = path.file_name()?.to_str()?;
        match name {
            ".bashrc" | ".bash_profile" | ".zshrc" | ".zprofile" | ".zshenv" | ".profile" => {
                return Some(Language::Bash);
            }
            _ => {}
        }
        let extension = path.extension()?.to_str()?;
        match extension.to_ascii_lowercase().as_str() {
            // `.h` is a name for C too, and `.htm` for HTML; a file's extension and a fence's name share the rest.
            "bash" | "sh" | "zsh" => Some(Language::Bash),
            "markdown" | "md" | "mdx" => Some(Language::Markdown),
            "yaml" | "yml" => Some(Language::Yaml),
            other => Language::from_name(other).filter(|_| other != "console" && other != "node"),
        }
    }

    /// Its name on the wire.
    pub fn name(self) -> &'static str {
        match self {
            Language::Rust => "rust",
            Language::Swift => "swift",
            Language::Typescript => "typescript",
            Language::Tsx => "tsx",
            Language::Javascript => "javascript",
            Language::Lua => "lua",
            Language::Python => "python",
            Language::Bash => "bash",
            Language::Json => "json",
            Language::Toml => "toml",
            Language::Yaml => "yaml",
            Language::Markdown => "markdown",
            Language::Html => "html",
            Language::Css => "css",
            Language::Go => "go",
            Language::C => "c",
        }
    }
}

/// A run of one line's text with one meaning; `None` is plain text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Run {
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meaning: Option<Meaning>,
}

/// Code as lines of runs. Lines split on `\n` (a `\r` before it stays in the line's text); text that ends with `\n` has
/// no empty last line, and empty text has no lines. Every line stands alone: a comment or string spanning lines is a
/// run on each.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
pub struct Highlighted {
    pub lines: Vec<Vec<Run>>,
}

impl Highlighted {
    /// `code` with no meanings.
    pub fn plain(code: &str) -> Highlighted {
        Highlighted {
            lines: lines(code)
                .map(|line| match line.is_empty() {
                    true => Vec::new(),
                    false => vec![Run {
                        text: line.to_string(),
                        meaning: None,
                    }],
                })
                .collect(),
        }
    }

    /// Line `index`'s text, its runs joined.
    pub fn line_text(&self, index: usize) -> String {
        self.lines
            .get(index)
            .map(|runs| runs.iter().map(|r| r.text.as_str()).collect())
            .unwrap_or_default()
    }
}

/// `code`'s lines, as [`Highlighted`] counts them.
fn lines(code: &str) -> impl Iterator<Item = &str> {
    code.strip_suffix('\n')
        .unwrap_or(code)
        .split('\n')
        .take(match code.is_empty() {
            true => 0,
            false => usize::MAX,
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_resolve_case_insensitively_and_nothing_is_guessed() {
        assert_eq!(Language::from_name("Rust"), Some(Language::Rust));
        assert_eq!(Language::from_name("rs"), Some(Language::Rust));
        assert_eq!(Language::from_name("ts"), Some(Language::Typescript));
        assert_eq!(Language::from_name("jsx"), Some(Language::Javascript));
        assert_eq!(Language::from_name("zsh"), Some(Language::Bash));
        assert_eq!(Language::from_name("yml"), Some(Language::Yaml));
        assert_eq!(
            Language::from_name("rust ignore"),
            Some(Language::Rust),
            "a fence's info string: its first word"
        );
        assert_eq!(Language::from_name("haskell"), None);
        assert_eq!(Language::from_name(""), None);
        for language in Language::ALL {
            assert_eq!(Language::from_name(language.name()), Some(language));
        }
    }

    #[test]
    fn paths_resolve_by_extension_and_shell_startup_names() {
        assert_eq!(Language::from_path(Path::new("src/main.rs")), Some(Language::Rust));
        assert_eq!(Language::from_path(Path::new("a/B.SWIFT")), Some(Language::Swift));
        assert_eq!(Language::from_path(Path::new("x.h")), Some(Language::C));
        assert_eq!(Language::from_path(Path::new("~/.zshrc")), Some(Language::Bash));
        assert_eq!(Language::from_path(Path::new("README.mdx")), Some(Language::Markdown));
        assert_eq!(Language::from_path(Path::new("Makefile")), None);
        assert_eq!(Language::from_path(Path::new("notes.console")), None);
    }

    #[test]
    fn lines_drop_only_the_empty_line_after_a_final_newline() {
        assert_eq!(lines("").count(), 0);
        assert_eq!(lines("a").collect::<Vec<_>>(), ["a"]);
        assert_eq!(lines("a\n").collect::<Vec<_>>(), ["a"]);
        assert_eq!(lines("a\n\n").collect::<Vec<_>>(), ["a", ""]);
        assert_eq!(lines("\n").collect::<Vec<_>>(), [""]);
        assert_eq!(lines("a\r\nb").collect::<Vec<_>>(), ["a\r", "b"]);
    }
}
