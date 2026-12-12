//! The design tokens: named, typed values the apps draw with instead of constants. This catalog is the only list of
//! them; each has a type, a default (usually derived from another token, so it follows the theme), and a summary.
//!
//! Sizes chain from `font.body.size`, so bigger text scales the spacing with it, and colors derive from a few base
//! colors (`color.ink`, `color.surface.base`, and each role's `fg`), so a palette can set just those. Setting a literal
//! breaks a link.
//!
//! Names: `color.<group>.<name>` for surfaces and text, `color.<role>.<variant>` for the roles (accent, success, info,
//! warning, danger; `fg`, `fill`, `on-fill`), `font.<voice>.<property>` (`body`, `mono`), `space.*`, `shape.corner` with
//! each style's sizes `corner.<style>.<size>` (`corner.round.m`) and the sizes in effect `corner.<size>`, which follow
//! the style and are never set, `control.<part or state>.<property>`; components add
//! `<component>.<part>.<state>.<property>`.
//!
//! Text sizes: `font.body.size` is the base; the text styles (`font.headline.size` and the rest) and small uppercase
//! labels (`font.label.size`) derive from it everywhere. A kind of text on one screen gets its own size token, named
//! for where it is (`session-list.card.title.size`, `conversation.message.text.size`), derived from the base, so it can
//! change alone. The built-in theme sets the Mac's a point smaller (`BUILT_IN_THEME`).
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
    /// One of the listed names: a style choice, such as `shape.corner`'s `chamfer` or `round`.
    Keyword(&'static [&'static str]),
}

impl TokenType {
    pub fn name(self) -> &'static str {
        match self {
            TokenType::Color => "color",
            TokenType::Length => "length",
            TokenType::Number => "number",
            TokenType::FontFamily => "font family",
            TokenType::FontWeight => "font weight",
            TokenType::Keyword(_) => "keyword",
        }
    }

    /// Set in a palette (colors), else in the theme.
    pub fn in_palette(self) -> bool {
        match self {
            TokenType::Color => true,
            TokenType::Length
            | TokenType::Number
            | TokenType::FontFamily
            | TokenType::FontWeight
            | TokenType::Keyword(_) => false,
        }
    }
}

/// How surfaces' corners are drawn (`shape.corner`). Each style has its own sizes (`corner.<style>.*`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CornerStyle {
    /// Two corners cut at 45°.
    Chamfer,
    /// All four rounded.
    Round,
}

/// The corner style's token.
pub const CORNER_STYLE: &str = "shape.corner";

impl CornerStyle {
    pub const NAMES: [&'static str; 2] = ["chamfer", "round"];

    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "chamfer" => Some(CornerStyle::Chamfer),
            "round" => Some(CornerStyle::Round),
            _ => None,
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

/// Where a token's value comes from.
#[derive(Debug, Clone, Copy)]
pub enum TokenSource {
    /// Set by a palette, a theme, or the user; else `default`, as a theme file would write it: TOML.
    Set { default: &'static str },
    /// Never set: the token named for the resolved corner style (`corner.m` is `corner.round.m` while corners are
    /// round), so references to it follow the style.
    ByCornerStyle(PerCornerStyle),
}

/// A token key for each corner style.
#[derive(Debug, Clone, Copy)]
pub struct PerCornerStyle {
    pub chamfer: &'static str,
    pub round: &'static str,
}

impl PerCornerStyle {
    pub fn get(self, style: CornerStyle) -> &'static str {
        match style {
            CornerStyle::Chamfer => self.chamfer,
            CornerStyle::Round => self.round,
        }
    }
}

/// A token's definition.
#[derive(Debug, Clone, Copy)]
pub struct Token {
    pub key: &'static str,
    pub token_type: TokenType,
    pub source: TokenSource,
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
        source: TokenSource::Set { default },
        summary,
    }
}

/// A corner size that follows the style: `corner.<size>` is `corner.chamfer.<size>` or `corner.round.<size>`.
const fn corner(key: &'static str, chamfer: &'static str, round: &'static str, summary: &'static str) -> Token {
    Token {
        key,
        token_type: Length,
        source: TokenSource::ByCornerStyle(PerCornerStyle { chamfer, round }),
        summary,
    }
}

use TokenType::{Color, FontFamily, FontWeight as Weight, Keyword, Length, Number};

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
        "\"{color.ink} @ 0.53\"",
        "Labels, hints, idle and stopped states: still 4.5:1 on every surface.",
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
        "\"#D93556\"",
        "A filled danger element: deeper than the text red, so white on it reads at 4.5:1.",
    ),
    token(
        "color.danger.on-fill",
        Color,
        "\"#FFFFFF\"",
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
    // Code: one color per meaning the core tags code with (`code::Meaning`). Plain code is `color.text.primary`. The
    // colors are Draftist's code theme (keywords cyan, functions soft yellow, strings olive, near-text punctuation),
    // with warm beige variables and teal modules.
    token("color.syntax.keyword", Color, "\"#66D9EF\"", "Code: keywords."),
    token(
        "color.syntax.type",
        Color,
        "\"#FF79C6\"",
        "Code: types and constructors.",
    ),
    token(
        "color.syntax.module",
        Color,
        "\"#4EC9B0\"",
        "Code: module and namespace paths.",
    ),
    token(
        "color.syntax.function",
        Color,
        "\"#DCDCAA\"",
        "Code: functions and methods.",
    ),
    token(
        "color.syntax.variable",
        Color,
        "\"#E6D2B5\"",
        "Code: variables and parameters.",
    ),
    token(
        "color.syntax.property",
        Color,
        "\"#8EC5FF\"",
        "Code: properties, fields, and keys.",
    ),
    token(
        "color.syntax.constant",
        Color,
        "\"#E9889B\"",
        "Code: constants and booleans.",
    ),
    token(
        "color.syntax.number",
        Color,
        "\"{color.syntax.constant}\"",
        "Code: numbers.",
    ),
    token("color.syntax.string", Color, "\"#BDB968\"", "Code: strings."),
    token(
        "color.syntax.escape",
        Color,
        "\"#FFB37A\"",
        "Code: escape sequences in strings.",
    ),
    token("color.syntax.comment", Color, "\"#A4A4A4\"", "Code: comments."),
    token("color.syntax.operator", Color, "\"#C8A7FF\"", "Code: operators."),
    token(
        "color.syntax.punctuation",
        Color,
        "\"#C5CED8\"",
        "Code: brackets and delimiters.",
    ),
    token("color.syntax.tag", Color, "\"#FF9DAF\"", "Code: markup tags."),
    token(
        "color.syntax.attribute",
        Color,
        "\"#E5CC7A\"",
        "Code: attributes and annotations.",
    ),
    token(
        "color.syntax.label",
        Color,
        "\"{color.syntax.attribute}\"",
        "Code: labels.",
    ),
    token(
        "color.syntax.heading",
        Color,
        "\"{color.syntax.type}\"",
        "Code: Markdown headings.",
    ),
    token(
        "color.syntax.link",
        Color,
        "\"{color.syntax.function}\"",
        "Code: Markdown links.",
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
        "Small uppercase labels, everywhere: the session list's project headers, a card's place and state, the \
         session's widget titles, a message's sender and time, `TOOL CALLS`, menu sections; and the badges, \
         chips, and small buttons beside them.",
    ),
    token(
        "session-list.card.title.size",
        Length,
        "\"{font.body.size}\"",
        "A session's name on its card in the session list, and a draft card's first line.",
    ),
    token(
        "session.widget.text.size",
        Length,
        "\"{font.body.size} * 0.9375\"",
        "The session's widgets: their rows' and meters' labels (Window, 5-hour, Weekly). Their values, \
         figures, and notes keep their proportion to it.",
    ),
    token(
        "conversation.message.text.size",
        Length,
        "\"{font.body.size}\"",
        "A message's text in the conversation, its inline code included; its headings and tables keep their \
         proportion to it.",
    ),
    token(
        "conversation.code.text.size",
        Length,
        "\"{font.body.size} * 0.8125\"",
        "Code in the conversation: a message's code blocks and a tool call's diff. A tool's input and output keep \
         their proportion to it.",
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
    token(
        CORNER_STYLE,
        Keyword(&CornerStyle::NAMES),
        "\"round\"",
        "How surfaces' corners are drawn: `chamfer` cuts two corners at 45°, `round` rounds all four.",
    ),
    token(
        "corner.round.l",
        Length,
        "4",
        "A panel's corner radius, when corners are round.",
    ),
    token(
        "corner.round.m",
        Length,
        "4",
        "An overlay's corner radius (the command palette, a picker), when corners are round.",
    ),
    token(
        "corner.round.s",
        Length,
        "4",
        "A control's corner radius (buttons, fields, the composer), when corners are round.",
    ),
    token(
        "corner.chamfer.l",
        Length,
        "9",
        "A panel's corner cut, when corners are chamfered.",
    ),
    token(
        "corner.chamfer.m",
        Length,
        "8",
        "An overlay's corner cut (the command palette, a picker), when corners are chamfered.",
    ),
    token(
        "corner.chamfer.s",
        Length,
        "6",
        "A control's corner cut (buttons, fields, the composer), when corners are chamfered.",
    ),
    corner(
        "corner.l",
        "corner.chamfer.l",
        "corner.round.l",
        "A panel's corners in the style in effect: the cut of a chamfer, or the radius.",
    ),
    corner(
        "corner.m",
        "corner.chamfer.m",
        "corner.round.m",
        "An overlay's corners in the style in effect.",
    ),
    corner(
        "corner.s",
        "corner.chamfer.s",
        "corner.round.s",
        "A control's corners in the style in effect.",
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
    token(
        "control.small.padding.horizontal",
        Length,
        "\"{space.s}\"",
        "Horizontal padding inside a small button.",
    ),
    token(
        "control.small.padding.vertical",
        Length,
        "\"{space.xs}\"",
        "Vertical padding inside a small button.",
    ),
    token(
        "tint.opacity",
        Number,
        "0.14",
        "How strongly a role tints a badge's or a banner's background, 0...1.",
    ),
    // Rows: lists, menus, pickers. Each state is layers: a zero width or a transparent color is off.
    token(
        "row.padding.horizontal",
        Length,
        "\"{space.m}\"",
        "Horizontal padding inside a row.",
    ),
    token(
        "row.padding.vertical",
        Length,
        "\"{space.s}\"",
        "Vertical padding inside a row.",
    ),
    token(
        "row.radius",
        Length,
        "\"max({corner.m} - {row.inset}, {corner.m} * 0.5)\"",
        "A row highlight's corners: concentric with its overlay when the gap allows, else half the overlay's.",
    ),
    token(
        "row.inset",
        Length,
        "\"{space.s}\"",
        "Space between a row's highlight and the edges of its list.",
    ),
    token(
        "row.selected.background",
        Color,
        "\"{color.ink} @ 0.08\"",
        "The selected row's background: a neutral wash of the ink.",
    ),
    token(
        "row.selected.border.color",
        Color,
        "\"{color.accent.fg} @ 0\"",
        "The selected row's outline.",
    ),
    token(
        "row.selected.border.width",
        Length,
        "0",
        "The selected row's outline width. 0: none.",
    ),
    token(
        "row.selected.indicator.color",
        Color,
        "\"{color.accent.fg}\"",
        "The bar at the selected row's leading edge.",
    ),
    token(
        "row.selected.indicator.width",
        Length,
        "0",
        "That bar's width. 0: none.",
    ),
    token(
        "row.selected.text.color",
        Color,
        "\"{color.text.primary}\"",
        "The selected row's primary line.",
    ),
    token(
        "row.hover.background",
        Color,
        "\"{color.ink} @ 0.04\"",
        "The background of the row under the pointer.",
    ),
    token(
        "row.hover.border.color",
        Color,
        "\"{color.accent.fg} @ 0\"",
        "The outline of the row under the pointer.",
    ),
    token("row.hover.border.width", Length, "0", "That outline's width. 0: none."),
    // Tiles: the session list's cards and the session's widgets, solid surfaces without an outline.
    token(
        "tile.background",
        Color,
        "\"lighten({color.surface.base}, 4%)\"",
        "A tile's fill: a session card, a session widget.",
    ),
    token(
        "tile.selected.background",
        Color,
        "\"lighten({color.surface.base}, 8%)\"",
        "The selected tile's fill.",
    ),
    token(
        "tile.selected.indicator.color",
        Color,
        "\"{color.accent.fg}\"",
        "The bar at the selected tile's leading edge: its only accent.",
    ),
    token(
        "tile.selected.indicator.width",
        Length,
        "\"{marker.width}\"",
        "That bar's width: the session list's project marker's, so the selected card's bar lines up with it.",
    ),
    token(
        "meter.normal.color",
        Color,
        "\"{color.ink} @ 0.3\"",
        "A widget meter's bar while its value is in no warning or danger zone: neutral and quieter than its \
         label, so a colored bar means look here.",
    ),
    token(
        "tile.nested.background",
        Color,
        "\"lighten({color.surface.base}, 1.5%)\"",
        "A parent's tile in the session list, holding its children's cards: a step deeper than a card.",
    ),
    // Text fields.
    token(
        "field.background",
        Color,
        "\"{color.surface.base}\"",
        "A text field's background.",
    ),
    token(
        "field.border.color",
        Color,
        "\"{color.ink} @ 0.22\"",
        "A text field's outline at rest: 1.75:1 against the base, stronger than a decorative hairline.",
    ),
    token(
        "field.focused.border.color",
        Color,
        "\"{color.accent.fg} @ 0.7\"",
        "A focused text field's outline: its focus ring.",
    ),
    token(
        "field.focused.border.width",
        Length,
        "\"{border.width}\"",
        "The focus ring's width.",
    ),
    token(
        "field.placeholder.color",
        Color,
        "\"{color.text.tertiary}\"",
        "A text field's placeholder.",
    ),
    token(
        "field.padding.horizontal",
        Length,
        "\"{space.s} * 1.25\"",
        "Horizontal padding inside a text field.",
    ),
    token(
        "field.padding.vertical",
        Length,
        "\"{space.s}\"",
        "Vertical padding inside a text field.",
    ),
    // Keycaps: a shortcut's keys.
    token(
        "keycap.background",
        Color,
        "\"{color.surface.raised}\"",
        "A keycap's background.",
    ),
    token(
        "keycap.border.color",
        Color,
        "\"{color.border}\"",
        "A keycap's outline.",
    ),
    token(
        "keycap.text.color",
        Color,
        "\"{color.text.secondary}\"",
        "A keycap's symbol.",
    ),
    token(
        "keycap.padding.horizontal",
        Length,
        "\"{space.xs}\"",
        "Horizontal padding inside a keycap.",
    ),
    // Toggles and segmented controls.
    token(
        "toggle.off.background",
        Color,
        "\"{color.ink} @ 0.18\"",
        "A toggle's track while off.",
    ),
    token(
        "toggle.on.background",
        Color,
        "\"{color.accent.fill}\"",
        "A toggle's track while on.",
    ),
    token("toggle.knob.color", Color, "\"#FFFFFF\"", "A toggle's knob."),
    token("toggle.width", Length, "34", "A toggle's width."),
    token("toggle.height", Length, "20", "A toggle's height."),
    token(
        "segmented.background",
        Color,
        "\"{color.surface.base}\"",
        "A segmented control's track.",
    ),
    token(
        "segmented.selected.background",
        Color,
        "\"{color.surface.overlay}\"",
        "The chosen segment.",
    ),
    token(
        "segmented.selected.text.color",
        Color,
        "\"{color.text.primary}\"",
        "The chosen segment's title.",
    ),
    // Overlays and toasts.
    token(
        "overlay.width",
        Length,
        "\"{font.body.size} * 36\"",
        "An overlay's width: the command palette, a picker.",
    ),
    token(
        "overlay.background",
        Color,
        "\"{color.surface.overlay}\"",
        "The command palette's and a picker's background.",
    ),
    token(
        "menu.background",
        Color,
        "\"lighten({color.surface.overlay}, 4%)\"",
        "A menu's background: a step above the picker it opens over, so its edges show.",
    ),
    token(
        "picker.rows.min",
        Number,
        "3",
        "A picker's list is at least this many rows tall, so a short list doesn't jump as it narrows.",
    ),
    token(
        "picker.height",
        Number,
        "0.9",
        "A picker grows with its rows up to this share of the window's height, its offset from the top included; past it, its list scrolls.",
    ),
    token(
        "menu.rows.max",
        Number,
        "8",
        "A menu grows with its entries up to this many; past it, it scrolls.",
    ),
    token(
        "menu.width.min",
        Length,
        "\"{font.body.size} * 20\"",
        "A picker's menu (⌘K, ⇧⌘K) is at least this wide.",
    ),
    token(
        "menu.width.max",
        Length,
        "\"{font.body.size} * 30\"",
        "A picker's menu grows with its widest entry up to this width; past it, entries are cut short.",
    ),
    token(
        "prompt.lines.max",
        Number,
        "10",
        "A prompt box's text grows with its lines up to this many; past it, it scrolls.",
    ),
    token(
        "prompt.border.color",
        Color,
        "\"{color.ink} @ 0.18\"",
        "A prompt box's outline, focused or not: neutral, so the box doesn't compete with what's selected.",
    ),
    token(
        "prompt.padding",
        Length,
        "\"{space.s}\"",
        "Inside a prompt box: around its images, text, and controls.",
    ),
    token(
        "prompt.gap",
        Length,
        "\"{space.m}\"",
        "Between a prompt box's images, its text, and its controls.",
    ),
    token(
        "prompt.image.size",
        Length,
        "\"{font.body.size} * 5\"",
        "A prompt box's image thumbnails' side.",
    ),
    token(
        "prompt.control.height",
        Length,
        "28",
        "The height of every control in a prompt box's buttons row: its selects and its buttons alike.",
    ),
    token(
        "prompt.control.background",
        Color,
        "\"{color.ink} @ 0.06\"",
        "A prompt box's controls' background: neutral and muted.",
    ),
    token(
        "prompt.control.text",
        Color,
        "\"{color.text.secondary}\"",
        "A prompt box's controls' text and symbols.",
    ),
    // Queued messages: the user's messages waiting for the agent, drawn as pending, not as sent.
    token(
        "queued.border.color",
        Color,
        "\"{color.ink} @ 0.24\"",
        "A queued message's dashed outline.",
    ),
    token(
        "queued.border.dash",
        Length,
        "4",
        "The length of a queued message's outline's dashes, and of the gaps between them.",
    ),
    token(
        "queued.text.color",
        Color,
        "\"{color.text.secondary}\"",
        "A queued message's text: dimmer than a sent one's.",
    ),
    token(
        "queued.paused.color",
        Color,
        "\"{color.warning.fg}\"",
        "The queue's divider after an abort, while what waits is kept.",
    ),
    // Markdown in messages.
    token(
        "markdown.code.background",
        Color,
        "\"{color.ink} @ 0.12\"",
        "Inline code's fill: a wash of the ink, so it stands out on every surface and a selection shows through it.",
    ),
    token(
        "layout.panel.width",
        Length,
        "\"{font.body.size} * 20\"",
        "The side panel beside a session's conversation column, which holds the session's widgets.",
    ),
    token(
        "layout.column.min.width",
        Length,
        "\"{font.body.size} * 25\"",
        "The narrowest the conversation column gets beside the side panel; narrower, the panel isn't shown.",
    ),
    token(
        "overlay.offset",
        Length,
        "\"{space.xxl} * 2.5\"",
        "How far below the window's top an overlay sits.",
    ),
    token(
        "toast.duration",
        Number,
        "2.4",
        "Seconds a toast stays before it fades.",
    ),
];

/// The token named `key`.
pub fn token_named(key: &str) -> Option<&'static Token> {
    TOKENS.iter().find(|token| token.key == key)
}
