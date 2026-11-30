//! Worker names: the one rule that turns text into a worker's folder name in `<repo>.workers`. Every name the daemon
//! receives (a client's or an agent's) and every name it derives (from a session's title, or a tracker item's
//! reference and title) goes through [`slug`]. See "Workers" in docs/design.md.

use std::path::Path;

/// The longest slug, in bytes (ASCII): longer text is cut at the last `-` that keeps it within this.
pub const MAX: usize = 48;

/// A worker's folder name: lowercase ASCII letters and digits in words joined by single `-`, at most [`MAX`] long,
/// never empty.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct Slug(String);

impl Slug {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Display for Slug {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

/// `text` as a slug: non-ASCII characters transliterated (`Ü` → `u`, `Привет` → `privet`, `北京` → `bei-jing`), ASCII
/// letters lowercased, digits kept, every other run of characters one `-`, cut to [`MAX`] at a word boundary. `None`
/// when nothing is left (only punctuation, or characters with no transliteration).
pub fn slug(text: &str) -> Option<Slug> {
    let mut out = String::with_capacity(text.len());
    // Starts as a separator, so a leading run adds no `-`.
    let mut separated = true;
    let mut push = |c: char, out: &mut String| match c {
        'a'..='z' | '0'..='9' => {
            out.push(c);
            separated = false;
        }
        'A'..='Z' => {
            out.push(c.to_ascii_lowercase());
            separated = false;
        }
        _ => {
            if !separated {
                out.push('-');
                separated = true;
            }
        }
    };
    for c in text.chars() {
        match c.is_ascii() {
            true => push(c, &mut out),
            // A transliteration may be several words (`北京` → `Bei Jing `): its own spaces separate them. A character
            // with none (most emoji) separates like punctuation.
            false => match deunicode::deunicode_char(c) {
                Some(ascii) => ascii.chars().for_each(|a| push(a, &mut out)),
                None => push(' ', &mut out),
            },
        }
    }
    let mut slug = out.trim_end_matches('-').to_string();
    if slug.len() > MAX {
        let cut = &slug[..=MAX];
        slug = match cut.rfind('-') {
            Some(at) if at > 0 => cut[..at].to_string(),
            // One word longer than the limit: cut inside it.
            Some(_) | None => slug[..MAX].to_string(),
        };
    }
    (!slug.is_empty()).then_some(Slug(slug))
}

/// What a derived worker name comes from.
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(
    not(test),
    expect(dead_code, reason = "the creation route (#471) is its first caller")
)]
pub enum Naming<'a> {
    /// A session's title.
    Title(&'a str),
    /// A tracker item: its reference (`#208`, `ENG-12`) and its title. The reference leads, so items stay apart even
    /// with the same title: `208-sessions-one-creation-route`.
    Item { reference: &'a str, title: &'a str },
}

/// Why no name could be derived.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum NameError {
    /// The text has nothing to name a folder with: no letters or digits, even transliterated.
    #[error("{text:?} has no letters or digits to name a worker with")]
    Empty { text: String },
}

impl Naming<'_> {
    /// The slug of this name, before it's made unique.
    pub fn slug(&self) -> Result<Slug, NameError> {
        let text = match self {
            Naming::Title(title) => title.to_string(),
            Naming::Item { reference, title } => format!("{reference} {title}"),
        };
        slug(&text).ok_or(NameError::Empty { text })
    }
}

/// A derived name that no folder in `workers_dir` has yet: the slug itself, else the first of `<slug>-2`, `<slug>-3`, …
/// that's free, each kept within [`MAX`] by shortening the slug. A missing `workers_dir` has every name free.
pub fn unique_in(workers_dir: &Path, slug: &Slug) -> Slug {
    let taken = |name: &str| workers_dir.join(name).symlink_metadata().is_ok();
    if !taken(slug.as_str()) {
        return slug.clone();
    }
    (2u32..)
        .map(|n| {
            let suffix = format!("-{n}");
            let room = MAX - suffix.len();
            let base = match slug.as_str().len() > room {
                true => slug.as_str()[..room].trim_end_matches('-'),
                false => slug.as_str(),
            };
            Slug(format!("{base}{suffix}"))
        })
        .find(|candidate| !taken(candidate.as_str()))
        .expect("an unbounded range has a free name")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(text: &str) -> Option<String> {
        slug(text).map(|slug| slug.0)
    }

    #[test]
    fn ascii() {
        assert_eq!(s("Fix the Login bug").as_deref(), Some("fix-the-login-bug"));
        assert_eq!(
            s("  KID-5: settings_window!  ").as_deref(),
            Some("kid-5-settings-window")
        );
        assert_eq!(s("a -- b __ c").as_deref(), Some("a-b-c"));
        assert_eq!(s("---"), None);
        assert_eq!(s(""), None);
    }

    #[test]
    fn non_ascii_is_transliterated() {
        assert_eq!(s("Ünïcödé support").as_deref(), Some("unicode-support"));
        assert_eq!(s("Привет мир").as_deref(), Some("privet-mir"));
        assert_eq!(s("北京").as_deref(), Some("bei-jing"));
        assert_eq!(s("Straße — café").as_deref(), Some("strasse-cafe"));
        // Emoji with no transliteration separate like punctuation.
        assert_eq!(s("ship 🚢 it").as_deref().map(|v| v.starts_with("ship")), Some(true));
    }

    #[test]
    fn cut_at_a_word_boundary() {
        let long = "sessions one creation route draft sessions clones and attach";
        let cut = s(long).unwrap();
        assert!(cut.len() <= MAX, "{cut}");
        assert_eq!(cut, "sessions-one-creation-route-draft-sessions");
        // A word that fills the limit exactly is kept whole.
        let exact = "a".repeat(MAX);
        assert_eq!(s(&format!("{exact} more")).unwrap(), exact);
        // One word longer than the limit is cut inside it.
        assert_eq!(s(&"b".repeat(MAX + 10)).unwrap(), "b".repeat(MAX));
    }

    #[test]
    fn tracker_items() {
        let item = |reference, title| Naming::Item { reference, title }.slug().unwrap().0;
        assert_eq!(
            item("#208", "Sessions: one creation route"),
            "208-sessions-one-creation-route"
        );
        assert_eq!(item("ENG-12", "Fix login"), "eng-12-fix-login");
        assert_eq!(Naming::Title("Add dark mode").slug().unwrap().as_str(), "add-dark-mode");
        assert_eq!(
            Naming::Title("!!!").slug(),
            Err(NameError::Empty { text: "!!!".into() })
        );
    }

    #[test]
    fn unique_names() {
        let dir = tempfile::tempdir().unwrap();
        let workers = dir.path().join("repo.workers");
        let name = slug("Fix login").unwrap();
        // No workers folder yet: every name is free.
        assert_eq!(unique_in(&workers, &name).as_str(), "fix-login");
        std::fs::create_dir_all(workers.join("fix-login")).unwrap();
        assert_eq!(unique_in(&workers, &name).as_str(), "fix-login-2");
        std::fs::write(workers.join("fix-login-2"), "").unwrap();
        assert_eq!(unique_in(&workers, &name).as_str(), "fix-login-3");
        // A full-length slug is shortened to fit the suffix.
        let full = slug(&"c".repeat(MAX)).unwrap();
        std::fs::create_dir_all(workers.join(full.as_str())).unwrap();
        let next = unique_in(&workers, &full);
        assert_eq!(next.as_str().len(), MAX);
        assert!(next.as_str().ends_with("-2"));
    }
}
