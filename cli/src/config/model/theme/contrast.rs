//! Color contrast: WCAG 2's relative luminance and contrast ratio, and the pairs a palette must keep readable. The
//! built-in palettes are tested against them; a user's theme is checked the same way and gets a warning, never a
//! refusal, since the look is theirs to choose.

use std::collections::BTreeMap;

use super::{ResolvedPalette, expression::Rgba};

/// A foreground over a background, the minimum ratio it needs, and why when it's below WCAG's.
#[derive(Debug, Clone, Copy)]
pub struct Pair {
    pub foreground: &'static str,
    pub background: &'static str,
    pub minimum: f64,
    pub label: &'static str,
}

const fn pair(foreground: &'static str, background: &'static str, minimum: f64, label: &'static str) -> Pair {
    Pair {
        foreground,
        background,
        minimum,
        label,
    }
}

/// WCAG's minimum for text.
const TEXT: f64 = 4.5;
/// WCAG's minimum for UI components and graphics that convey meaning.
const NON_TEXT: f64 = 3.0;
/// Accepted below WCAG's 4.5: the role's color is shared by text, icons, and borders, and a status color bright enough
/// for 4.5 on every surface reads as a different color.
const ROLE_TEXT: f64 = 3.0;
/// Accepted below WCAG's 3: a resting field's outline is quiet on purpose; its focus ring meets 3.
const RESTING_BORDER: f64 = 1.75;

/// Every pair the built-in palettes keep. Each surface a role or text color sits on is listed.
pub const PAIRS: &[Pair] = &[
    pair("color.text.primary", "color.surface.base", TEXT, "text"),
    pair("color.text.primary", "color.surface.raised", TEXT, "text on cards"),
    pair("color.text.primary", "color.surface.overlay", TEXT, "text on overlays"),
    pair("color.text.primary", "menu.background", TEXT, "text on menus"),
    pair(
        "color.danger.fg",
        "menu.background",
        ROLE_TEXT,
        "a menu's destructive entry",
    ),
    pair("color.text.secondary", "color.surface.base", TEXT, "secondary text"),
    pair(
        "color.text.secondary",
        "color.surface.raised",
        TEXT,
        "secondary text on cards",
    ),
    pair(
        "color.text.secondary",
        "color.surface.overlay",
        TEXT,
        "secondary text on overlays",
    ),
    pair("color.text.tertiary", "color.surface.base", TEXT, "labels and hints"),
    pair(
        "color.text.tertiary",
        "color.surface.raised",
        TEXT,
        "labels and hints on cards",
    ),
    pair(
        "color.text.tertiary",
        "color.surface.overlay",
        TEXT,
        "labels and hints on overlays",
    ),
    pair("color.accent.fg", "color.surface.base", NON_TEXT, "the accent"),
    pair(
        "color.accent.fg",
        "color.surface.overlay",
        NON_TEXT,
        "the accent on overlays",
    ),
    pair("color.success.fg", "color.surface.base", ROLE_TEXT, "success"),
    pair(
        "color.success.fg",
        "color.surface.overlay",
        ROLE_TEXT,
        "success on overlays",
    ),
    pair("color.warning.fg", "color.surface.base", ROLE_TEXT, "warnings"),
    pair(
        "color.warning.fg",
        "color.surface.overlay",
        ROLE_TEXT,
        "warnings on overlays",
    ),
    pair("color.danger.fg", "color.surface.base", ROLE_TEXT, "errors"),
    pair(
        "color.danger.fg",
        "color.surface.overlay",
        ROLE_TEXT,
        "errors on overlays",
    ),
    pair(
        "color.accent.on-fill",
        "color.accent.fill",
        TEXT,
        "text on an accent fill",
    ),
    pair(
        "color.success.on-fill",
        "color.success.fill",
        TEXT,
        "text on a success fill",
    ),
    pair(
        "color.warning.on-fill",
        "color.warning.fill",
        TEXT,
        "text on a warning fill",
    ),
    pair(
        "color.danger.on-fill",
        "color.danger.fill",
        TEXT,
        "text on a danger fill",
    ),
    pair("color.text.primary", "markdown.code.background", TEXT, "inline code"),
    pair(
        "row.selected.text.color",
        "row.selected.background",
        TEXT,
        "a selected row",
    ),
    pair(
        "field.border.color",
        "color.surface.base",
        RESTING_BORDER,
        "a field's outline",
    ),
    pair(
        "field.focused.border.color",
        "color.surface.base",
        NON_TEXT,
        "a field's focus ring",
    ),
];

/// Code's colors on every surface code is drawn on: text, at text's ratio. One per `color.syntax.*` token (a test checks
/// the list against `code::Meaning`).
pub const SYNTAX_PAIRS: &[Pair] = &syntax_pairs([
    "color.syntax.keyword",
    "color.syntax.type",
    "color.syntax.module",
    "color.syntax.function",
    "color.syntax.variable",
    "color.syntax.property",
    "color.syntax.constant",
    "color.syntax.number",
    "color.syntax.string",
    "color.syntax.escape",
    "color.syntax.comment",
    "color.syntax.operator",
    "color.syntax.punctuation",
    "color.syntax.tag",
    "color.syntax.attribute",
    "color.syntax.label",
    "color.syntax.heading",
    "color.syntax.link",
]);

const SYNTAX_SURFACES: [&str; 3] = ["color.surface.base", "color.surface.raised", "color.surface.overlay"];

const fn syntax_pairs(tokens: [&'static str; 18]) -> [Pair; 54] {
    let mut pairs = [pair("", "", TEXT, "code"); 54];
    let mut i = 0;
    while i < 54 {
        pairs[i] = pair(tokens[i / 3], SYNTAX_SURFACES[i % 3], TEXT, "code");
        i += 1;
    }
    pairs
}

/// A pair a palette doesn't keep, with its actual ratio.
#[derive(Debug, Clone, PartialEq)]
pub struct Shortfall {
    pub label: &'static str,
    pub foreground: &'static str,
    pub background: &'static str,
    pub ratio: f64,
    pub minimum: f64,
}

/// The pairs `palette` falls short on. A color drawn translucent is composited over what it sits on first: over the
/// background, which is itself composited over the base when it's translucent (a selected row's wash).
pub fn check(palette: &ResolvedPalette) -> Vec<Shortfall> {
    let colors: BTreeMap<&str, Rgba> = palette
        .colors
        .iter()
        .filter_map(|(key, hex)| Rgba::parse(hex).map(|rgba| (key.as_str(), rgba)))
        .collect();
    let Some(base) = colors.get("color.surface.base").copied() else {
        return Vec::new();
    };
    PAIRS
        .iter()
        .chain(SYNTAX_PAIRS)
        .filter_map(|pair| {
            let background = over(*colors.get(pair.background)?, over_base(base));
            let foreground = over(*colors.get(pair.foreground)?, background);
            let ratio = ratio(foreground, background);
            (ratio < pair.minimum).then_some(Shortfall {
                label: pair.label,
                foreground: pair.foreground,
                background: pair.background,
                ratio,
                minimum: pair.minimum,
            })
        })
        .collect()
}

fn over_base(base: Rgba) -> Rgba {
    Rgba { alpha: 1.0, ..base }
}

/// `top` composited over an opaque `bottom`.
fn over(top: Rgba, bottom: Rgba) -> Rgba {
    let a = top.alpha;
    Rgba {
        red: top.red * a + bottom.red * (1.0 - a),
        green: top.green * a + bottom.green * (1.0 - a),
        blue: top.blue * a + bottom.blue * (1.0 - a),
        alpha: 1.0,
    }
}

/// WCAG's relative luminance.
fn luminance(color: Rgba) -> f64 {
    let channel = |c: f64| {
        if c <= 0.04045 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * channel(color.red) + 0.7152 * channel(color.green) + 0.0722 * channel(color.blue)
}

/// WCAG's contrast ratio, 1...21.
fn ratio(a: Rgba, b: Rgba) -> f64 {
    let (x, y) = (luminance(a), luminance(b));
    (x.max(y) + 0.05) / (x.min(y) + 0.05)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::model::{
        client::Device,
        theme::{Catalog, Mode, Selection, resolve},
    };

    #[test]
    fn known_ratios() {
        let black = Rgba::parse("#000000").unwrap();
        let white = Rgba::parse("#FFFFFF").unwrap();
        assert!((ratio(black, white) - 21.0).abs() < 0.01);
        assert!((ratio(white, white) - 1.0).abs() < 0.001);
    }

    /// Every built-in palette keeps every pair: text readable on every surface, status colors visible, fills legible.
    #[test]
    fn built_in_palettes_keep_their_contrast() {
        let catalog = Catalog::built_in();
        for palette in ["graphite", "midnight", "light"] {
            let mode = match palette {
                "light" => Mode::Light,
                _ => Mode::Dark,
            };
            let mut palettes = std::collections::BTreeMap::new();
            let appearance = match mode {
                Mode::Light => super::super::Appearance::Light,
                Mode::Dark | Mode::System => super::super::Appearance::Dark,
            };
            palettes.insert(appearance, palette);
            let theme = resolve(
                &catalog,
                &Selection {
                    mode,
                    palettes,
                    ..Selection::default()
                },
                Device::Mac,
            )
            .unwrap();
            let shortfalls = check(&theme.dark);
            assert!(
                shortfalls.is_empty(),
                "{palette}: {}",
                shortfalls
                    .iter()
                    .map(|s| format!(
                        "{} ({} on {}) {:.2}:1, needs {}:1",
                        s.label, s.foreground, s.background, s.ratio, s.minimum
                    ))
                    .collect::<Vec<_>>()
                    .join("; ")
            );
        }
    }

    /// Every meaning code is tagged with has a token, and its contrast is checked.
    #[test]
    fn every_meaning_has_a_checked_syntax_token() {
        let checked: std::collections::BTreeSet<&str> = SYNTAX_PAIRS.iter().map(|p| p.foreground).collect();
        let meanings: std::collections::BTreeSet<String> = crate::code::Meaning::ALL
            .iter()
            .map(|m| format!("color.syntax.{}", m.name()))
            .collect();
        assert_eq!(checked, meanings.iter().map(String::as_str).collect());
        for key in &meanings {
            assert!(super::super::tokens::token_named(key).is_some(), "{key} has no token");
        }
    }

    /// A palette that falls short is reported pair by pair.
    #[test]
    fn a_weak_palette_is_reported() {
        let theme = Catalog::new([(
            "dim".to_string(),
            "name = \"Dim\"\n[palettes.dim]\nname = \"Dim\"\nappearance = \"dark\"\ntokens = { \"color.text.secondary\" = \"{color.ink} @ 0.2\" }\n"
                .to_string(),
        )])
        .unwrap();
        let resolved = resolve(
            &theme,
            &Selection {
                theme: Some("dim"),
                ..Selection::default()
            },
            Device::Mac,
        )
        .unwrap();
        let shortfalls = check(&resolved.dark);
        assert!(
            shortfalls.iter().any(|s| s.foreground == "color.text.secondary"),
            "{shortfalls:?}"
        );
    }
}
