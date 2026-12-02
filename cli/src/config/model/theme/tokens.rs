//! The design tokens: named, typed values the apps draw with instead of constants. This catalog is the only list of
//! them; each has a type, a default (usually derived from another token, so it follows the theme), and a summary.
//!
//! Sizes chain from `font.body.size`, so bigger text scales the spacing with it, and colors derive from a few base
//! colors (`color.ink`, `color.surface.base`, and each role's `fg`), so a palette can set just those. Setting a literal
//! breaks a link.
//!
//! Names: `color.<group>.<name>` for surfaces and text, `color.<role>.<variant>` for the roles (accent, success, info,
//! warning, danger; `fg`, `fill`, `on-fill`), `font.<voice>.<property>` (`body`, `mono`), `space.*`, `cut.*`,
//! `control.<part or state>.<property>`; components add `<component>.<part>.<state>.<property>`.
//!
//! Color tokens belong to palettes (a theme's light and dark looks); every other token belongs to the theme itself, so
//! switching between light and dark changes only colors.

use std::fmt;

/// A token's key: dot-separated lowercase parts (`color.surface.base`, `font.line-spacing`), at least two.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct TokenKey(String);

impl TokenKey {
    pub fn parse(text: &str) -> Option<Self> {
        let part = |part: &str| {
            part.chars().next().is_some_and(|c| c.is_ascii_lowercase())
                && part
                    .chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
        };
        let parts: Vec<&str> = text.split('.').collect();
        (parts.len() >= 2 && parts.iter().all(|p| part(p))).then(|| Self(text.to_string()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for TokenKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// What kind of value a token holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TokenType {
    /// `"#RRGGBB"` or `"#RRGGBBAA"`. Only palettes set colors.
    Color,
    /// Points.
    Length,
    Number,
    /// Families in order of preference; `system` and `system-mono` are the device's own fonts.
    FontFamily,
    FontWeight,
}

impl TokenType {
    pub fn name(self) -> &'static str {
        match self {
            TokenType::Color => "color",
            TokenType::Length => "length",
            TokenType::Number => "number",
            TokenType::FontFamily => "font family",
            TokenType::FontWeight => "font weight",
        }
    }

    /// Set in a palette (colors), else in the theme.
    pub fn in_palette(self) -> bool {
        match self {
            TokenType::Color => true,
            TokenType::Length | TokenType::Number | TokenType::FontFamily | TokenType::FontWeight => false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FontWeight {
    Regular,
    Medium,
    Semibold,
    Bold,
}

impl FontWeight {
    pub const NAMES: [&'static str; 4] = ["regular", "medium", "semibold", "bold"];

    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "regular" => Some(FontWeight::Regular),
            "medium" => Some(FontWeight::Medium),
            "semibold" => Some(FontWeight::Semibold),
            "bold" => Some(FontWeight::Bold),
            _ => None,
        }
    }
}

/// A token's definition.
#[derive(Debug, Clone, Copy)]
pub struct Token {
    pub key: &'static str,
    pub token_type: TokenType,
    /// As a theme file would write it: TOML.
    pub default: &'static str,
    #[expect(
        dead_code,
        reason = "the token editor in Settings shows it; it comes in a later change"
    )]
    pub summary: &'static str,
}

const fn token(key: &'static str, token_type: TokenType, default: &'static str, summary: &'static str) -> Token {
    Token {
        key,
        token_type,
        default,
        summary,
    }
}

use TokenType::{Color, FontFamily, FontWeight as Weight, Length, Number};

/// Every token. The defaults are Piton's Graphite look; the built-in theme sets nothing else.
pub static TOKENS: &[Token] = &[
    // Colors: palettes set them.
    token(
        "color.ink",
        Color,
        "\"#FFFFFF\"",
        "The foreground base: text, lines, and the grid are it at lower opacity.",
    ),
    token(
        "color.surface.base",
        Color,
        "\"#272B30\"",
        "The background behind every screen.",
    ),
    token(
        "color.surface.raised",
        Color,
        "\"lighten({color.surface.base}, 2.75%)\"",
        "A step up from the base: cards, rows, the composer, buttons.",
    ),
    token(
        "color.surface.overlay",
        Color,
        "\"lighten({color.surface.base}, 5.5%)\"",
        "Another step up: the user's messages, dialogs, the command palette.",
    ),
    token("color.text.primary", Color, "\"{color.ink} @ 0.92\"", "Main text."),
    token(
        "color.text.secondary",
        Color,
        "\"{color.ink} @ 0.58\"",
        "Secondary text: details, output.",
    ),
    token(
        "color.text.tertiary",
        Color,
        "\"{color.ink} @ 0.36\"",
        "Labels, hints, idle and stopped states.",
    ),
    token(
        "color.border",
        Color,
        "\"{color.ink} @ 0.13\"",
        "Hairlines: panel borders, rules, separators.",
    ),
    token(
        "color.grid",
        Color,
        "\"{color.ink} @ 0.018\"",
        "The canvas's grid lines.",
    ),
    // Roles: each has `fg` (text, icons, borders on regular surfaces), `fill` (the background of a filled element: a
    // prominent button, a badge), and `on-fill` (text and icons on that fill). `fill` follows `fg`; `on-fill` is the
    // base surface, which reads on a bright fill in a dark palette.
    token(
        "color.accent.fg",
        Color,
        "\"#00F0FF\"",
        "The accent: selection, focus, primary actions, a working session.",
    ),
    token(
        "color.accent.fill",
        Color,
        "\"{color.accent.fg}\"",
        "A filled accent element.",
    ),
    token(
        "color.accent.on-fill",
        Color,
        "\"{color.surface.base}\"",
        "Text and icons on an accent fill.",
    ),
    token(
        "color.success.fg",
        Color,
        "\"#4DE08F\"",
        "Done: a tool's result, a finished step, added lines.",
    ),
    token(
        "color.success.fill",
        Color,
        "\"{color.success.fg}\"",
        "A filled success element.",
    ),
    token(
        "color.success.on-fill",
        Color,
        "\"{color.surface.base}\"",
        "Text and icons on a success fill.",
    ),
    token(
        "color.info.fg",
        Color,
        "\"{color.text.tertiary}\"",
        "Information: an informational notice.",
    ),
    token(
        "color.info.fill",
        Color,
        "\"{color.info.fg}\"",
        "A filled info element.",
    ),
    token(
        "color.info.on-fill",
        Color,
        "\"{color.surface.base}\"",
        "Text and icons on an info fill.",
    ),
    token(
        "color.warning.fg",
        Color,
        "\"#FFD60A\"",
        "Needs input, host mode, a connection being retried.",
    ),
    token(
        "color.warning.fill",
        Color,
        "\"{color.warning.fg}\"",
        "A filled warning element.",
    ),
    token(
        "color.warning.on-fill",
        Color,
        "\"{color.surface.base}\"",
        "Text and icons on a warning fill.",
    ),
    token(
        "color.danger.fg",
        Color,
        "\"#FF4D6E\"",
        "Errors, destructive actions, stopping, removed lines.",
    ),
    token(
        "color.danger.fill",
        Color,
        "\"{color.danger.fg}\"",
        "A filled danger element.",
    ),
    token(
        "color.danger.on-fill",
        Color,
        "\"{color.surface.base}\"",
        "Text and icons on a danger fill.",
    ),
    token(
        "color.backdrop",
        Color,
        "\"#000000CC\"",
        "Behind the Mac's image viewer, over the whole screen.",
    ),
    token(
        "color.glow",
        Color,
        "\"#FFFFFFCC\"",
        "How much a status dot glows: its alpha is the glow's strength; transparent turns it off.",
    ),
    token(
        "color.scrim",
        Color,
        "\"#00000059\"",
        "Behind an overlay over the window: the command palette.",
    ),
    // Type.
    token(
        "font.body.family",
        FontFamily,
        "[\"system\"]",
        "Content and titles, in order of preference; `system` is the device's font.",
    ),
    token(
        "font.mono.family",
        FontFamily,
        "[\"system-mono\"]",
        "Labels, data, and tool output; `system-mono` is the device's monospaced font.",
    ),
    token(
        "font.body.size",
        Length,
        "16",
        "Body text, scaled with Dynamic Type. Most sizes and spacing follow it.",
    ),
    token(
        "font.headline.size",
        Length,
        "\"{font.body.size} * 1.0625\"",
        "Headlines: a dialog's title.",
    ),
    token(
        "font.callout.size",
        Length,
        "\"{font.body.size} * 0.9375\"",
        "Callouts: a tool's name, a detail.",
    ),
    token(
        "font.footnote.size",
        Length,
        "\"{font.body.size} * 0.8125\"",
        "Footnotes: data, diff lines.",
    ),
    token(
        "font.caption.size",
        Length,
        "\"{font.body.size} * 0.75\"",
        "Captions: metadata, buttons, output.",
    ),
    token(
        "font.label.size",
        Length,
        "\"{font.body.size} * 0.625\"",
        "Small uppercase labels.",
    ),
    token(
        "font.line-spacing",
        Length,
        "\"{font.body.size} * 0.3125\"",
        "Extra space between wrapped lines in the session list and conversations.",
    ),
    token(
        "font.label.tracking",
        Length,
        "1.6",
        "Letter spacing of small uppercase labels.",
    ),
    // Spacing.
    token(
        "space.base",
        Length,
        "\"{font.body.size} * 0.25\"",
        "The spacing unit; the scale below follows it.",
    ),
    token("space.xs", Length, "\"{space.base}\"", "Extra small spacing."),
    token("space.s", Length, "\"{space.base} * 2\"", "Small spacing."),
    token(
        "space.m",
        Length,
        "\"{space.base} * 3\"",
        "Medium spacing: inside a panel.",
    ),
    token(
        "space.l",
        Length,
        "\"{space.base} * 4\"",
        "Large spacing: around a screen's content.",
    ),
    token("space.xl", Length, "\"{space.base} * 6\"", "Extra large spacing."),
    token(
        "space.xxl",
        Length,
        "\"{space.base} * 8\"",
        "The largest spacing: onboarding's margins.",
    ),
    // Shape.
    token("cut.l", Length, "9", "A panel's chamfered corners."),
    token(
        "cut.m",
        Length,
        "8",
        "An overlay's chamfered corners: the command palette.",
    ),
    token(
        "cut.s",
        Length,
        "6",
        "A control's chamfered corners: buttons, the composer.",
    ),
    token("border.width", Length, "1", "Hairline width."),
    token(
        "marker.width",
        Length,
        "2",
        "The colored bar on a panel's leading edge.",
    ),
    token("grid.step", Length, "28", "The canvas grid's cell size."),
    token("grid.line-width", Length, "0.5", "The canvas grid's line width."),
    // Controls.
    token(
        "control.padding.horizontal",
        Length,
        "14",
        "Horizontal padding inside a text button.",
    ),
    token(
        "control.padding.vertical",
        Length,
        "8",
        "Vertical padding inside a text button.",
    ),
    token(
        "control.tracking",
        Length,
        "1.2",
        "Letter spacing of a text button's uppercase title.",
    ),
    token("control.icon.size", Length, "38", "An icon button's side."),
    token("control.icon.glyph", Length, "15", "The symbol inside an icon button."),
    token(
        "control.icon.weight",
        Weight,
        "\"semibold\"",
        "The weight of the symbol inside an icon button.",
    ),
    token(
        "control.pressed.opacity",
        Number,
        "0.6",
        "A control's opacity while pressed.",
    ),
    token(
        "control.disabled.opacity",
        Number,
        "0.35",
        "A disabled control's opacity.",
    ),
];

/// The token named `key`.
pub fn token_named(key: &str) -> Option<&'static Token> {
    TOKENS.iter().find(|token| token.key == key)
}
