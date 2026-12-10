//! Themes: the apps' whole look as design tokens ([`tokens`]). A theme is a file in the global tier's `themes/`
//! (`<id>.toml`, the id is the file's name) that sets any tokens and holds palettes, its light and dark colors:
//!
//! ```toml
//! name = "Neon"
//! extends = "piton"              # optional: every theme ends at the built-in `piton`
//!
//! [tokens]                       # fonts, sizes, shapes: anything but colors
//! "font.mono.family" = ["Berkeley Mono", "system-mono"]
//! "font.body.size" = { default = 15, iphone = 16 }   # a value per device section
//!
//! [palettes.night]               # colors only
//! name = "Night"
//! appearance = "dark"
//! tokens = { "color.surface.base" = "#05060A", "color.accent.fg" = "#FF2BD6" }
//!
//! [defaults]                     # the palette each appearance uses unless the user picks one
//! dark = "night"
//! ```
//!
//! A token a theme doesn't set comes from the theme it extends, ending at `piton`, whose values are the tokens'
//! defaults. Switching between light and dark changes only the palette. The user's choices and overrides are in
//! `config.client.toml` ([`super::client::AppearanceGroup`]); [`resolve`] combines them into what an app draws with.

pub mod contrast;
mod expression;
mod tokens;

use std::collections::BTreeMap;

use indexmap::IndexMap;
use serde::{Deserialize, Serialize};

pub use self::{
    expression::Value,
    tokens::{CornerStyle, FontWeight, TOKENS, TokenSource, TokenType, token_named},
};
use self::{
    expression::{Expression, evaluate},
    tokens::{CORNER_STYLE, Token, TokenKey},
};
use super::client::{Device, PerDevice};

/// The built-in theme's id.
pub const BUILT_IN: &str = "piton";

/// Light or dark: what a palette is designed for. Decides which palette follows the system, and how the system's own
/// controls draw.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Appearance {
    Light,
    Dark,
}

/// Token values as written: each one value, or one per device section.
pub type TokenValues = IndexMap<String, PerDevice<toml::Value>>;

/// A palette: one look's colors.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Palette {
    pub name: String,
    pub appearance: Appearance,
    #[serde(default)]
    pub tokens: TokenValues,
}

/// The palette each appearance uses unless the user picks one.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PaletteDefaults {
    pub light: Option<String>,
    pub dark: Option<String>,
}

impl PaletteDefaults {
    fn get(&self, appearance: Appearance) -> Option<&str> {
        match appearance {
            Appearance::Light => self.light.as_deref(),
            Appearance::Dark => self.dark.as_deref(),
        }
    }
}

/// A theme file.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ThemeFile {
    pub name: String,
    /// The theme it builds on; absent: `piton`.
    pub extends: Option<String>,
    #[serde(default)]
    pub tokens: TokenValues,
    #[serde(default)]
    pub palettes: IndexMap<String, Palette>,
    #[serde(default)]
    pub defaults: PaletteDefaults,
}

/// The built-in theme: the tokens' defaults, with Piton's palettes.
const BUILT_IN_THEME: &str = r##"
name = "Piton"

# The Mac takes the session list's names and the context panel's boxes a point smaller than the tokens' defaults.
[tokens]
"session-list.card.title.size" = { mac = "{font.body.size} * 0.9375" }
"context-panel.box.text.size" = { mac = "{font.body.size} * 0.875" }

[palettes.graphite]
name = "Graphite"
appearance = "dark"

[palettes.midnight]
name = "Midnight"
appearance = "dark"
tokens = { "color.surface.base" = "#0B0C0E", "color.surface.raised" = "#111316", "color.surface.overlay" = "#171A1D" }

# Near-black ink on a cool light gray; surfaces step lighter, as in the dark palettes. The accent and status colors are
# deepened to read on light (about 5:1 against the base), and text on their fills is white. The warning fill stays a
# bright amber (a filled shape needs no text contrast against the base), with ink on it.
[palettes.light]
name = "Light"
appearance = "light"

[palettes.light.tokens]
"color.ink" = "#14171A"
"color.surface.base" = "#E8EBEE"
"color.text.secondary" = "{color.ink} @ 0.66"
"color.text.tertiary" = "{color.ink} @ 0.61"
"field.border.color" = "{color.ink} @ 0.27"
"field.focused.border.color" = "{color.accent.fg}"
"color.accent.on-fill" = "#FFFFFF"
"color.success.on-fill" = "#FFFFFF"
"color.info.on-fill" = "#FFFFFF"
"color.warning.on-fill" = "{color.ink}"
"color.danger.on-fill" = "#FFFFFF"
"color.grid" = "{color.ink} @ 0.035"
"color.scrim" = "#0000002E"
"color.glow" = "#FFFFFF00"
"color.accent.fg" = "#006E86"
"color.success.fg" = "#0E7543"
"color.danger.fg" = "#C01D3B"
"color.warning.fg" = "#8A5A00"
"color.warning.fill" = "#FAB316"
# Code: Draftist's light code theme, at least 4.5:1 against the base and higher on the lighter surfaces.
"color.syntax.keyword" = "#006A7C"
"color.syntax.type" = "#9C2F6F"
"color.syntax.module" = "#1A7350"
"color.syntax.function" = "#746000"
"color.syntax.variable" = "#7B5330"
"color.syntax.property" = "#1D5F91"
"color.syntax.constant" = "#A23A56"
"color.syntax.string" = "#526B2D"
"color.syntax.escape" = "#984B1E"
"color.syntax.comment" = "#696969"
"color.syntax.operator" = "#65558F"
"color.syntax.punctuation" = "#515B69"
"color.syntax.tag" = "#9D3345"
"color.syntax.attribute" = "#725C16"

[defaults]
light = "light"
dark = "graphite"
"##;

/// Why a theme can't be used.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ThemeError {
    #[error("themes/{file}.toml: {reason}")]
    Invalid { file: String, reason: String },
    #[error("no theme {id:?} (themes/{id}.toml)")]
    UnknownTheme { id: String },
    #[error("theme {id:?} extends itself through {chain}")]
    ExtendsCycle { id: String, chain: String },
    #[error("theme {theme:?} has no palette {palette:?}")]
    UnknownPalette { theme: String, palette: String },
    #[error("theme {theme:?} has no palette at all")]
    NoPalette { theme: String },
    #[error("palette {palette:?} is {appearance:?}, chosen for {slot:?}")]
    WrongAppearance {
        palette: String,
        slot: Appearance,
        appearance: Appearance,
    },
    #[error("{at}: unknown token {key:?}")]
    UnknownToken { at: String, key: String },
    #[error("{at}: {key} follows shape.corner and can't be set: set {round} or {chamfer}")]
    Derived {
        at: String,
        key: String,
        chamfer: &'static str,
        round: &'static str,
    },
    #[error("{at}: {key} is a {kind} token: {rule}")]
    WrongPlace {
        at: String,
        key: String,
        kind: &'static str,
        rule: &'static str,
    },
    #[error("{at}: {key}: {reason}")]
    InvalidValue { at: String, key: String, reason: String },
    #[error("{key}: {reason}")]
    Resolve { key: String, reason: String },
}

/// Every theme: the built-in one and the files in `themes/`.
#[derive(Debug, Clone, PartialEq)]
pub struct Catalog {
    themes: BTreeMap<String, ThemeFile>,
}

impl Catalog {
    /// The built-in theme alone.
    pub fn built_in() -> Self {
        let theme: ThemeFile = toml::from_str(BUILT_IN_THEME).expect("the built-in theme parses");
        Self {
            themes: BTreeMap::from([(BUILT_IN.to_string(), theme)]),
        }
    }

    /// The built-in theme and `files` (id, text), each checked on its own. A file named like the built-in theme is
    /// refused.
    pub fn new(files: impl IntoIterator<Item = (String, String)>) -> Result<Self, ThemeError> {
        let mut catalog = Self::built_in();
        for (id, text) in files {
            let invalid = |reason: String| ThemeError::Invalid {
                file: id.clone(),
                reason,
            };
            if id == BUILT_IN {
                return Err(invalid(format!("{BUILT_IN:?} is the built-in theme's name")));
            }
            if !valid_id(&id) {
                return Err(invalid(
                    "a theme's file name is lowercase letters, digits, and '-'".to_string(),
                ));
            }
            let theme: ThemeFile = toml::from_str(&text).map_err(|e| invalid(e.to_string()))?;
            check_file(&id, &theme)?;
            catalog.themes.insert(id, theme);
        }
        for id in catalog.themes.keys() {
            catalog.chain(id)?;
        }
        Ok(catalog)
    }

    /// Every theme's id and name, and its palettes', for the apps' pickers.
    pub fn summaries(&self) -> Vec<ThemeSummary> {
        self.themes
            .keys()
            .map(|id| {
                let theme = &self.themes[id];
                let mut palettes: Vec<PaletteSummary> = Vec::new();
                for (_, ancestor) in self.chain(id).unwrap_or_default() {
                    for (palette_id, palette) in &ancestor.palettes {
                        if !palettes.iter().any(|p| &p.id == palette_id) {
                            palettes.push(PaletteSummary {
                                id: palette_id.clone(),
                                name: palette.name.clone(),
                                appearance: palette.appearance,
                            });
                        }
                    }
                }
                ThemeSummary {
                    id: id.clone(),
                    name: theme.name.clone(),
                    palettes,
                }
            })
            .collect()
    }

    /// `id` and the themes it extends, nearest first, ending at the built-in one.
    fn chain(&self, id: &str) -> Result<Vec<(&str, &ThemeFile)>, ThemeError> {
        let mut chain: Vec<(&str, &ThemeFile)> = Vec::new();
        let mut next = Some(id);
        while let Some(current) = next {
            let (key, theme) = self
                .themes
                .get_key_value(current)
                .ok_or_else(|| ThemeError::UnknownTheme {
                    id: current.to_string(),
                })?;
            if chain.iter().any(|(seen, _)| *seen == current) {
                let names: Vec<&str> = chain.iter().map(|(seen, _)| *seen).chain([current]).collect();
                return Err(ThemeError::ExtendsCycle {
                    id: id.to_string(),
                    chain: names.join(" → "),
                });
            }
            chain.push((key.as_str(), theme));
            next = match (current == BUILT_IN, theme.extends.as_deref()) {
                (true, _) => None,
                (false, Some(parent)) => Some(parent),
                (false, None) => Some(BUILT_IN),
            };
        }
        Ok(chain)
    }

    /// The palette `id` of a theme's chain, nearest first.
    fn palette<'a>(chain: &[(&str, &'a ThemeFile)], id: &str) -> Option<&'a Palette> {
        chain.iter().find_map(|(_, theme)| theme.palettes.get(id))
    }
}

fn valid_id(id: &str) -> bool {
    id.chars().next().is_some_and(|c| c.is_ascii_lowercase())
        && id
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// A theme's own checks: known tokens, colors only in palettes, values of their token's type, defaults that name a
/// palette of that appearance.
fn check_file(id: &str, theme: &ThemeFile) -> Result<(), ThemeError> {
    check_values(&format!("themes/{id}.toml tokens"), &theme.tokens, Place::Theme)?;
    for (palette_id, palette) in &theme.palettes {
        if !valid_id(palette_id) {
            return Err(ThemeError::Invalid {
                file: id.to_string(),
                reason: format!("palette {palette_id:?}: a palette's id is lowercase letters, digits, and '-'"),
            });
        }
        check_values(
            &format!("themes/{id}.toml palettes.{palette_id}"),
            &palette.tokens,
            Place::Palette,
        )?;
    }
    Ok(())
}

/// Where values are set: a palette takes colors, a theme everything else.
#[derive(Debug, Clone, Copy)]
pub enum Place {
    Theme,
    Palette,
}

/// Checks values set at `at`: each names a token that belongs there, with a value of its type.
pub fn check_values(at: &str, values: &TokenValues, place: Place) -> Result<(), ThemeError> {
    for (key, value) in values {
        let token = token_named(key).ok_or_else(|| ThemeError::UnknownToken {
            at: at.to_string(),
            key: key.clone(),
        })?;
        match token.source {
            TokenSource::Set { .. } => {}
            TokenSource::ByCornerStyle(per_style) => {
                return Err(ThemeError::Derived {
                    at: at.to_string(),
                    key: key.clone(),
                    chamfer: per_style.chamfer,
                    round: per_style.round,
                });
            }
        }
        let fits = match place {
            Place::Theme => !token.token_type.in_palette(),
            Place::Palette => token.token_type.in_palette(),
        };
        if !fits {
            return Err(ThemeError::WrongPlace {
                at: at.to_string(),
                key: key.clone(),
                kind: token.token_type.name(),
                rule: match place {
                    Place::Theme => "colors are set in a palette",
                    Place::Palette => "a palette sets colors only",
                },
            });
        }
        for section in crate::config::DeviceSection::ALL {
            if let Some(raw) = value.get(section) {
                Expression::parse(raw, token.token_type).map_err(|e| ThemeError::InvalidValue {
                    at: at.to_string(),
                    key: key.clone(),
                    reason: e.to_string(),
                })?;
            }
        }
    }
    Ok(())
}

/// A theme as the pickers list it.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ThemeSummary {
    pub id: String,
    pub name: String,
    /// Its palettes and the ones it inherits.
    pub palettes: Vec<PaletteSummary>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct PaletteSummary {
    pub id: String,
    pub name: String,
    pub appearance: Appearance,
}

/// Light, dark, or the system's.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    #[default]
    System,
    Light,
    Dark,
}

/// The user's choices and overrides, for one device.
#[derive(Debug, Clone, Default)]
pub struct Selection<'a> {
    pub theme: Option<&'a str>,
    pub mode: Mode,
    pub palettes: BTreeMap<Appearance, &'a str>,
    /// Every theme's overrides (no colors).
    pub tokens: Option<&'a TokenValues>,
    /// The chosen theme's overrides.
    pub theme_tokens: Option<&'a TokenValues>,
    /// The chosen theme's color overrides, by palette.
    pub palette_tokens: Option<&'a IndexMap<String, TokenValues>>,
}

/// What an app draws with on one device: the theme's tokens, and the palette for each system appearance.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ResolvedTheme {
    pub theme: String,
    pub name: String,
    pub mode: Mode,
    /// Every token but the colors, by key.
    pub tokens: BTreeMap<String, ValueWire>,
    /// The palette to draw with while the system is light, and while it's dark. With a fixed mode both are that
    /// mode's; a theme with palettes of one appearance only uses them for both.
    pub light: ResolvedPalette,
    pub dark: ResolvedPalette,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ResolvedPalette {
    pub id: String,
    pub name: String,
    /// The appearance it was designed for: how the system's own controls draw over it.
    pub appearance: Appearance,
    pub colors: BTreeMap<String, String>,
}

/// A resolved value as the apps get it: a color as `#RRGGBB(AA)`, a length or number, families, or a weight.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(untagged)]
pub enum ValueWire {
    Number(f64),
    Families(Vec<String>),
    Weight(FontWeight),
    /// A keyword token's name: a string on the wire, as a weight is; the token's key says which.
    Keyword(&'static str),
}

/// Resolves the selected theme for `device`. Per token, the first value set: the user's override for the theme (for
/// a color, for the palette), the user's override for every theme (not colors), the theme and the themes it extends
/// (for a color, the palette in that chain), the token's default.
pub fn resolve(catalog: &Catalog, selection: &Selection<'_>, device: Device) -> Result<ResolvedTheme, ThemeError> {
    let theme_id = selection.theme.unwrap_or(BUILT_IN);
    let chain = catalog.chain(theme_id)?;
    let theme = chain[0].1;
    // Where a palette comes from when the user picks none: a theme with palettes of its own (or of the themes it
    // extends, short of `piton`) uses only those, so a dark-only theme stays dark instead of borrowing Piton's light.
    let own: Vec<(&str, &ThemeFile)> = chain.iter().copied().filter(|(id, _)| *id != BUILT_IN).collect();
    let defaults_from = match own.iter().any(|(_, t)| !t.palettes.is_empty()) {
        true => own,
        false => chain.clone(),
    };

    let pick = |appearance: Appearance| -> Result<Option<(String, &Palette)>, ThemeError> {
        let chosen = selection.palettes.get(&appearance).copied();
        let id = chosen.or_else(|| defaults_from.iter().find_map(|(_, t)| t.defaults.get(appearance)));
        match id {
            Some(id) => {
                let palette = Catalog::palette(&chain, id).ok_or_else(|| ThemeError::UnknownPalette {
                    theme: theme_id.to_string(),
                    palette: id.to_string(),
                })?;
                match palette.appearance == appearance {
                    true => Ok(Some((id.to_string(), palette))),
                    false => Err(ThemeError::WrongAppearance {
                        palette: id.to_string(),
                        slot: appearance,
                        appearance: palette.appearance,
                    }),
                }
            }
            // The first palette of that appearance.
            None => Ok(defaults_from.iter().find_map(|(_, t)| {
                t.palettes
                    .iter()
                    .find(|(_, palette)| palette.appearance == appearance)
                    .map(|(id, palette)| (id.clone(), palette))
            })),
        }
    };
    let light = pick(Appearance::Light)?;
    let dark = pick(Appearance::Dark)?;
    let (light, dark) = match (light, dark) {
        (Some(light), Some(dark)) => (light, dark),
        (Some(only), None) | (None, Some(only)) => (only.clone(), only),
        (None, None) => {
            return Err(ThemeError::NoPalette {
                theme: theme_id.to_string(),
            });
        }
    };
    let (light, dark) = match selection.mode {
        Mode::System => (light, dark),
        Mode::Light => (light.clone(), light),
        Mode::Dark => (dark.clone(), dark),
    };

    let value_for = |values: Option<&TokenValues>, key: &str| -> Option<toml::Value> {
        values
            .and_then(|values| values.get(key))
            .and_then(|value| value.resolve(device))
            .map(|(value, _)| value.clone())
    };

    // The theme's tokens: user overrides, then the chain. A token that follows the corner style is never set.
    let mut layers: BTreeMap<&'static str, toml::Value> = BTreeMap::new();
    for token in TOKENS.iter().filter(|t| !t.token_type.in_palette() && settable(t)) {
        let found = value_for(selection.theme_tokens, token.key)
            .or_else(|| value_for(selection.tokens, token.key))
            .or_else(|| chain.iter().find_map(|(_, t)| value_for(Some(&t.tokens), token.key)));
        if let Some(value) = found {
            layers.insert(token.key, value);
        }
    }
    let shared = evaluate_all(&layers, |t| !t.in_palette())?;
    let tokens = shared
        .iter()
        .filter_map(|(key, value)| wire(value).map(|value| (key.clone(), value)))
        .collect();

    let palette = |(id, palette): (String, &Palette)| -> Result<ResolvedPalette, ThemeError> {
        let overrides = selection.palette_tokens.and_then(|palettes| palettes.get(&id));
        let mut layers: BTreeMap<&'static str, toml::Value> = BTreeMap::new();
        for token in TOKENS.iter().filter(|t| t.token_type.in_palette() && settable(t)) {
            let found = value_for(overrides, token.key).or_else(|| {
                chain
                    .iter()
                    .filter_map(|(_, t)| t.palettes.get(&id))
                    .find_map(|p| value_for(Some(&p.tokens), token.key))
            });
            if let Some(value) = found {
                layers.insert(token.key, value);
            }
        }
        let colors = evaluate_all(&layers, TokenType::in_palette)?
            .into_iter()
            .filter_map(|(key, value)| match value {
                Value::Color(rgba) => Some((key, rgba.hex())),
                Value::Length(_)
                | Value::Number(_)
                | Value::FontFamily(_)
                | Value::FontWeight(_)
                | Value::Keyword(_) => None,
            })
            .collect();
        Ok(ResolvedPalette {
            id,
            name: palette.name.clone(),
            appearance: palette.appearance,
            colors,
        })
    };

    Ok(ResolvedTheme {
        theme: theme_id.to_string(),
        name: theme.name.clone(),
        mode: selection.mode,
        tokens,
        light: palette(light)?,
        dark: palette(dark)?,
    })
}

fn wire(value: &Value) -> Option<ValueWire> {
    match value {
        Value::Length(n) | Value::Number(n) => Some(ValueWire::Number(*n)),
        Value::FontFamily(families) => Some(ValueWire::Families(families.clone())),
        Value::FontWeight(weight) => Some(ValueWire::Weight(*weight)),
        Value::Keyword(name) => Some(ValueWire::Keyword(name)),
        Value::Color(_) => None,
    }
}

/// Whether a palette, a theme, or the user can set `token`.
fn settable(token: &Token) -> bool {
    match token.source {
        TokenSource::Set { .. } => true,
        TokenSource::ByCornerStyle(_) => false,
    }
}

/// Evaluates every token whose type `include` takes, from `set` (a token's value as written) or its default,
/// following references and checking types and cycles. A token that follows the corner style is a reference to the
/// resolved style's token, so whatever references it follows the style too.
fn evaluate_all(
    set: &BTreeMap<&'static str, toml::Value>,
    include: impl Fn(TokenType) -> bool,
) -> Result<BTreeMap<String, Value>, ThemeError> {
    let mut expressions: BTreeMap<&'static str, (Expression, TokenType)> = BTreeMap::new();
    let mut by_style = Vec::new();
    for token in TOKENS.iter().filter(|t| include(t.token_type)) {
        let default = match token.source {
            TokenSource::Set { default } => default,
            TokenSource::ByCornerStyle(per_style) => {
                by_style.push((token, per_style));
                continue;
            }
        };
        let raw = match set.get(token.key) {
            Some(value) => value.clone(),
            None => toml::from_str::<toml::Table>(&format!("v = {default}"))
                .expect("a token's default parses")
                .remove("v")
                .expect("the default is there"),
        };
        let expression = Expression::parse(&raw, token.token_type).map_err(|e| ThemeError::Resolve {
            key: token.key.to_string(),
            reason: e.to_string(),
        })?;
        expressions.insert(token.key, (expression, token.token_type));
    }
    let mut values: BTreeMap<String, Value> = BTreeMap::new();
    if !by_style.is_empty() {
        let style = corner_style(&expressions, &mut values)?;
        for (token, per_style) in by_style {
            let target = TokenKey::parse(per_style.get(style)).expect("a corner style's token key parses");
            expressions.insert(token.key, (Expression::Reference(target), token.token_type));
        }
    }
    for key in expressions.keys().copied().collect::<Vec<_>>() {
        let mut visiting = Vec::new();
        value_of(key, &expressions, &mut values, &mut visiting)?;
    }
    Ok(values)
}

/// The resolved corner style: `shape.corner`'s value.
fn corner_style(
    expressions: &BTreeMap<&'static str, (Expression, TokenType)>,
    values: &mut BTreeMap<String, Value>,
) -> Result<CornerStyle, ThemeError> {
    let unexpected = |found: &str| ThemeError::Resolve {
        key: CORNER_STYLE.to_string(),
        reason: format!("expected one of {}, got {found}", CornerStyle::NAMES.join(", ")),
    };
    match value_of(CORNER_STYLE, expressions, values, &mut Vec::new())? {
        Value::Keyword(name) => CornerStyle::parse(name).ok_or_else(|| unexpected(name)),
        Value::Color(_) => Err(unexpected("a color")),
        Value::Length(_) | Value::Number(_) => Err(unexpected("a number")),
        Value::FontFamily(_) => Err(unexpected("a font family")),
        Value::FontWeight(_) => Err(unexpected("a font weight")),
    }
}

fn value_of(
    key: &str,
    expressions: &BTreeMap<&'static str, (Expression, TokenType)>,
    values: &mut BTreeMap<String, Value>,
    visiting: &mut Vec<String>,
) -> Result<Value, ThemeError> {
    if let Some(value) = values.get(key) {
        return Ok(value.clone());
    }
    if let Some(start) = visiting.iter().position(|k| k == key) {
        let cycle: Vec<&str> = visiting[start..].iter().map(String::as_str).chain([key]).collect();
        return Err(ThemeError::Resolve {
            key: key.to_string(),
            reason: format!("references itself through {}", cycle.join(" → ")),
        });
    }
    let (expression, token_type) = expressions.get(key).ok_or_else(|| ThemeError::Resolve {
        key: key.to_string(),
        reason: "unknown token".to_string(),
    })?;
    visiting.push(key.to_string());
    let mut failure: Option<ThemeError> = None;
    let result = evaluate(expression, *token_type, &mut |reference, expected| {
        let target = token_named(reference.as_str()).ok_or_else(|| format!("unknown token {reference}"))?;
        if target.token_type != expected {
            return Err(format!(
                "{reference} is a {} token, not a {}",
                target.token_type.name(),
                expected.name()
            ));
        }
        if !expressions.contains_key(target.key) {
            return Err(format!(
                "{reference} can't be referenced here: palettes and the theme don't reference each other"
            ));
        }
        value_of(target.key, expressions, values, visiting).map_err(|e| {
            let message = e.to_string();
            failure = Some(e);
            message
        })
    });
    visiting.pop();
    let value = match (result, failure) {
        (Ok(value), _) => value,
        (Err(_), Some(inner)) => return Err(inner),
        (Err(reason), None) => {
            return Err(ThemeError::Resolve {
                key: key.to_string(),
                reason,
            });
        }
    };
    values.insert(key.to_string(), value.clone());
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn resolved(catalog: &Catalog, selection: &Selection<'_>) -> ResolvedTheme {
        resolve(catalog, selection, Device::Mac).unwrap()
    }

    fn number(theme: &ResolvedTheme, key: &str) -> f64 {
        match &theme.tokens[key] {
            ValueWire::Number(n) => *n,
            ValueWire::Families(_) | ValueWire::Weight(_) | ValueWire::Keyword(_) => panic!("{key} isn't a number"),
        }
    }

    /// The corner style is a keyword: a theme or the user picks one of its names; anything else is refused, naming them.
    #[test]
    fn the_corner_style_is_a_keyword() {
        let theme = resolved(&Catalog::built_in(), &Selection::default());
        assert_eq!(theme.tokens["shape.corner"], ValueWire::Keyword("round"));
        assert_eq!(number(&theme, "corner.s"), 4.0);
        assert_eq!(number(&theme, "corner.m"), 4.0);
        assert_eq!(number(&theme, "corner.l"), 4.0);
        let tech = catalog(&[(
            "tech",
            "name = \"Tech\"\n[tokens]\n\"shape.corner\" = \"chamfer\"\n\"corner.chamfer.l\" = 10\n",
        )])
        .unwrap();
        let theme = resolved(
            &tech,
            &Selection {
                theme: Some("tech"),
                ..Selection::default()
            },
        );
        assert_eq!(theme.tokens["shape.corner"], ValueWire::Keyword("chamfer"));
        assert_eq!(number(&theme, "corner.l"), 10.0);
        let err = catalog(&[("bad", "name = \"Bad\"\n[tokens]\n\"shape.corner\" = \"rund\"\n")])
            .unwrap_err()
            .to_string();
        assert!(err.contains("chamfer, round"), "{err}");
        // A user override, and a reference to a token of another type.
        let every: TokenValues = toml::from_str("\"shape.corner\" = \"chamfer\"\n").unwrap();
        let theme = resolved(
            &Catalog::built_in(),
            &Selection {
                tokens: Some(&every),
                ..Selection::default()
            },
        );
        assert_eq!(theme.tokens["shape.corner"], ValueWire::Keyword("chamfer"));
        assert_eq!(number(&theme, "corner.m"), 8.0);
        let wrong: TokenValues = toml::from_str("\"shape.corner\" = \"{corner.l}\"\n").unwrap();
        assert!(
            resolve(
                &Catalog::built_in(),
                &Selection {
                    tokens: Some(&wrong),
                    ..Selection::default()
                },
                Device::Mac
            )
            .is_err()
        );
    }

    /// Each style has its own sizes; `corner.*` is the style in effect's, and so is whatever references it.
    #[test]
    fn corner_sizes_follow_the_style() {
        let builtin = resolved(&Catalog::built_in(), &Selection::default());
        for (key, value) in [
            ("corner.round.s", 4.0),
            ("corner.round.m", 4.0),
            ("corner.round.l", 4.0),
            ("corner.chamfer.s", 6.0),
            ("corner.chamfer.m", 8.0),
            ("corner.chamfer.l", 9.0),
        ] {
            assert_eq!(number(&builtin, key), value, "{key}");
        }
        let sizes = "\"corner.round.m\" = 20\n\"corner.chamfer.m\" = 12\n";
        let with = |style: &str| {
            let every: TokenValues = toml::from_str(&format!("\"shape.corner\" = \"{style}\"\n{sizes}")).unwrap();
            resolved(
                &Catalog::built_in(),
                &Selection {
                    tokens: Some(&every),
                    ..Selection::default()
                },
            )
        };
        let round = with("round");
        assert_eq!(number(&round, "corner.m"), 20.0);
        // Concentric: 20 - row.inset (8).
        assert_eq!(number(&round, "row.radius"), 12.0);
        let chamfer = with("chamfer");
        assert_eq!(number(&chamfer, "corner.m"), 12.0);
        assert_eq!(number(&chamfer, "row.radius"), 6.0);
        assert_eq!(number(&chamfer, "corner.round.m"), 20.0);
    }

    /// `corner.*` can't be set anywhere: the error names the tokens to set instead.
    #[test]
    fn corner_sizes_in_effect_are_not_set() {
        let err = catalog(&[("x", "name = \"X\"\n[tokens]\n\"corner.m\" = 6\n")])
            .unwrap_err()
            .to_string();
        assert!(err.contains("themes/x.toml"), "{err}");
        assert!(
            err.contains("corner.round.m") && err.contains("corner.chamfer.m"),
            "{err}"
        );
        let every: TokenValues = toml::from_str("\"corner.l\" = 6\n").unwrap();
        assert!(matches!(
            check_values("appearance.tokens", &every, Place::Theme),
            Err(ThemeError::Derived { .. })
        ));
        assert!(matches!(
            check_values("appearance.overrides.x.palettes.p", &every, Place::Palette),
            Err(ThemeError::Derived { .. })
        ));
    }

    /// The built-in theme is today's look: Graphite's surfaces derive to the colors the apps had.
    #[test]
    fn the_built_in_theme_is_graphite() {
        let theme = resolved(&Catalog::built_in(), &Selection::default());
        assert_eq!(theme.dark.id, "graphite");
        assert_eq!(theme.light.id, "light");
        let colors = &theme.dark.colors;
        assert_eq!(colors["color.surface.base"], "#272B30");
        assert_eq!(colors["color.surface.raised"], "#2D3238");
        assert_eq!(colors["color.surface.overlay"], "#34393F");
        assert_eq!(colors["color.text.primary"], "#FFFFFFEB");
        assert_eq!(colors["color.border"], "#FFFFFF21");
        assert_eq!(number(&theme, "font.headline.size"), 17.0);
        assert_eq!(number(&theme, "font.label.size"), 10.0);
        assert_eq!(number(&theme, "space.l"), 16.0);
        assert_eq!(number(&theme, "font.line-spacing"), 5.0);
    }

    /// Each kind of text with its own size has its built-in size (a point smaller on the Mac for two), follows the
    /// base, and changes alone: nothing else moves when one is set.
    #[test]
    fn text_role_sizes() {
        const ROLES: [(&str, f64); 5] = [
            ("font.label.size", 10.0),
            ("session-list.card.title.size", 15.0),
            ("context-panel.box.text.size", 14.0),
            ("conversation.message.text.size", 16.0),
            ("conversation.code.text.size", 13.0),
        ];
        let theme = resolved(&Catalog::built_in(), &Selection::default());
        for (key, size) in ROLES {
            assert_eq!(number(&theme, key), size, "{key}");
        }
        let mobile = [10.0, 16.0, 15.0, 16.0, 13.0];
        for device in [Device::Iphone, Device::Ipad] {
            let theme = resolve(&Catalog::built_in(), &Selection::default(), device).unwrap();
            for ((key, _), size) in ROLES.iter().zip(mobile) {
                assert_eq!(number(&theme, key), size, "{key} on {device:?}");
            }
        }
        let base: TokenValues = toml::from_str("\"font.body.size\" = 20\n").unwrap();
        let theme = resolved(
            &Catalog::built_in(),
            &Selection {
                tokens: Some(&base),
                ..Selection::default()
            },
        );
        for (key, size) in ROLES {
            assert_eq!(number(&theme, key), size * 1.25, "{key}");
        }
        let before = resolved(&Catalog::built_in(), &Selection::default());
        let one: TokenValues =
            toml::from_str("\"conversation.message.text.size\" = \"{font.body.size} * 1.25\"\n").unwrap();
        let theme = resolved(
            &Catalog::built_in(),
            &Selection {
                tokens: Some(&one),
                ..Selection::default()
            },
        );
        assert_eq!(number(&theme, "conversation.message.text.size"), 20.0);
        for (key, value) in &before.tokens {
            if key != "conversation.message.text.size" {
                assert_eq!(&theme.tokens[key], value, "{key}");
            }
        }
        let both: TokenValues = toml::from_str(
            "\"font.body.size\" = 12\n\"conversation.message.text.size\" = \"{font.body.size} * 1.25\"\n",
        )
        .unwrap();
        let theme = resolved(
            &Catalog::built_in(),
            &Selection {
                tokens: Some(&both),
                ..Selection::default()
            },
        );
        assert_eq!(number(&theme, "conversation.message.text.size"), 15.0);
    }

    /// The light palette derives its surfaces, borders, and text from ink and canvas, like the dark ones.
    #[test]
    fn the_built_in_light_palette() {
        let theme = resolved(
            &Catalog::built_in(),
            &Selection {
                mode: Mode::Light,
                ..Selection::default()
            },
        );
        assert_eq!((theme.light.id.as_str(), theme.dark.id.as_str()), ("light", "light"));
        let colors = &theme.light.colors;
        assert_eq!(theme.light.appearance, Appearance::Light);
        assert_eq!(colors["color.surface.base"], "#E8EBEE");
        assert_eq!(colors["color.text.primary"], "#14171AEB");
        assert_eq!(colors["color.border"], "#14171A21");
        assert_eq!(colors["color.accent.on-fill"], "#FFFFFF");
        // Panels step lighter than the canvas.
        assert!(colors["color.surface.raised"] > colors["color.surface.base"]);
    }

    #[test]
    fn midnight_changes_only_the_surfaces() {
        let selection = Selection {
            palettes: BTreeMap::from([(Appearance::Dark, "midnight")]),
            ..Selection::default()
        };
        let theme = resolved(&Catalog::built_in(), &selection);
        assert_eq!(theme.dark.colors["color.surface.base"], "#0B0C0E");
        assert_eq!(theme.dark.colors["color.surface.overlay"], "#171A1D");
        assert_eq!(theme.dark.colors["color.accent.fg"], "#00F0FF");
        // Text on an accent fill follows the canvas.
        assert_eq!(theme.dark.colors["color.accent.on-fill"], "#0B0C0E");
    }

    fn catalog(files: &[(&str, &str)]) -> Result<Catalog, ThemeError> {
        Catalog::new(files.iter().map(|(id, text)| (id.to_string(), text.to_string())))
    }

    const NEON: &str = r##"
name = "Neon"

[tokens]
"font.mono.family" = ["Berkeley Mono", "system-mono"]
"font.body.size" = { default = 15, iphone = 17 }

[palettes.night]
name = "Night"
appearance = "dark"
tokens = { "color.surface.base" = "#05060A", "color.accent.fg" = "#FF2BD6" }

[palettes.day]
name = "Day"
appearance = "light"
tokens = { "color.ink" = "#000000", "color.surface.base" = "#F4F4F6" }

[defaults]
dark = "night"
light = "day"
"##;

    /// A theme sets what it changes; everything else comes from `piton`. Sizes follow the body size, per device.
    #[test]
    fn a_theme_inherits_what_it_skips() {
        let catalog = catalog(&[("neon", NEON)]).unwrap();
        let selection = Selection {
            theme: Some("neon"),
            ..Selection::default()
        };
        let mac = resolve(&catalog, &selection, Device::Mac).unwrap();
        assert_eq!(mac.dark.id, "night");
        assert_eq!(mac.light.id, "day");
        assert_eq!(mac.dark.colors["color.accent.fg"], "#FF2BD6");
        assert_eq!(mac.dark.colors["color.success.fg"], "#4DE08F");
        assert_eq!(mac.light.colors["color.text.primary"], "#000000EB");
        assert_eq!(number(&mac, "font.body.size"), 15.0);
        assert_eq!(number(&mac, "space.l"), 15.0);
        let phone = resolve(&catalog, &selection, Device::Iphone).unwrap();
        assert_eq!(number(&phone, "font.body.size"), 17.0);
        assert_eq!(
            mac.tokens["font.mono.family"],
            ValueWire::Families(vec!["Berkeley Mono".into(), "system-mono".into()])
        );
        // A fixed mode uses that palette for both.
        let dark = resolve(
            &catalog,
            &Selection {
                mode: Mode::Dark,
                ..selection.clone()
            },
            Device::Mac,
        )
        .unwrap();
        assert_eq!(dark.light.id, "night");
    }

    /// The user's overrides win: a theme's over every theme's, a palette's over the palette.
    #[test]
    fn overrides_win() {
        let catalog = catalog(&[("neon", NEON)]).unwrap();
        let every: TokenValues = toml::from_str("\"font.body.size\" = 18\n\"font.body.family\" = \"Inter\"\n").unwrap();
        let this: TokenValues = toml::from_str("\"font.body.size\" = 20\n").unwrap();
        let colors: IndexMap<String, TokenValues> =
            toml::from_str("night = { \"color.accent.fg\" = \"#123456\" }\n").unwrap();
        let theme = resolved(
            &catalog,
            &Selection {
                theme: Some("neon"),
                tokens: Some(&every),
                theme_tokens: Some(&this),
                palette_tokens: Some(&colors),
                ..Selection::default()
            },
        );
        assert_eq!(number(&theme, "font.body.size"), 20.0);
        assert_eq!(
            theme.tokens["font.body.family"],
            ValueWire::Families(vec!["Inter".into()])
        );
        assert_eq!(theme.dark.colors["color.accent.fg"], "#123456");
        assert_eq!(theme.light.colors["color.accent.fg"], "#00F0FF");
    }

    #[test]
    fn extends_and_its_errors() {
        let child = "name = \"Child\"\nextends = \"neon\"\n[tokens]\n\"space.base\" = 3\n";
        let catalog = catalog(&[("neon", NEON), ("child", child)]).unwrap();
        let theme = resolved(
            &catalog,
            &Selection {
                theme: Some("child"),
                ..Selection::default()
            },
        );
        // Neon's palettes and body size, the child's spacing.
        assert_eq!(theme.dark.id, "night");
        assert_eq!(number(&theme, "space.l"), 12.0);
        assert_eq!(number(&theme, "font.body.size"), 15.0);
        // Refused: a cycle, an unknown parent, the built-in name, an unknown theme or palette.
        let a = "name = \"A\"\nextends = \"b\"\n";
        let b = "name = \"B\"\nextends = \"a\"\n";
        assert!(matches!(
            super::tests::catalog(&[("a", a), ("b", b)]),
            Err(ThemeError::ExtendsCycle { .. })
        ));
        assert!(matches!(
            super::tests::catalog(&[("a", a)]),
            Err(ThemeError::UnknownTheme { .. })
        ));
        assert!(super::tests::catalog(&[("piton", "name = \"X\"\n")]).is_err());
        assert!(matches!(
            resolve(
                &catalog,
                &Selection {
                    theme: Some("nope"),
                    ..Selection::default()
                },
                Device::Mac
            ),
            Err(ThemeError::UnknownTheme { .. })
        ));
        assert!(matches!(
            resolve(
                &catalog,
                &Selection {
                    palettes: BTreeMap::from([(Appearance::Dark, "nope")]),
                    ..Selection::default()
                },
                Device::Mac
            ),
            Err(ThemeError::UnknownPalette { .. })
        ));
        // A light palette picked for dark.
        assert!(matches!(
            resolve(
                &catalog,
                &Selection {
                    theme: Some("neon"),
                    palettes: BTreeMap::from([(Appearance::Dark, "day")]),
                    ..Selection::default()
                },
                Device::Mac
            ),
            Err(ThemeError::WrongAppearance { .. })
        ));
    }

    /// Each rule names the file, the place, and the token.
    #[test]
    fn invalid_values_are_refused() {
        for (text, expected) in [
            (
                "name = \"X\"\n[tokens]\n\"color.accent.fg\" = \"#000000\"\n",
                "colors are set in a palette",
            ),
            (
                "name = \"X\"\n[palettes.p]\nname = \"P\"\nappearance = \"dark\"\ntokens = { \"space.base\" = 3 }\n",
                "a palette sets colors only",
            ),
            ("name = \"X\"\n[tokens]\n\"space.bse\" = 3\n", "unknown token"),
            ("name = \"X\"\n[tokens]\n\"space.base\" = \"wide\"\n", "space.base"),
            ("name = \"X\"\ncolour = 1\n", "colour"),
        ] {
            let err = catalog(&[("x", text)]).unwrap_err().to_string();
            assert!(err.contains(expected), "{err}");
            assert!(err.contains("themes/x.toml"), "{err}");
        }
    }

    #[test]
    fn references_are_checked_when_resolving() {
        for (text, expected) in [
            ("\"space.base\" = \"{space.s}\"\n", "references itself"),
            ("\"space.base\" = \"{font.body.family}\"\n", "font family"),
            ("\"space.base\" = \"{space.nope}\"\n", "unknown token"),
        ] {
            let every: TokenValues = toml::from_str(text).unwrap();
            let err = resolve(
                &Catalog::built_in(),
                &Selection {
                    tokens: Some(&every),
                    ..Selection::default()
                },
                Device::Mac,
            )
            .unwrap_err()
            .to_string();
            assert!(err.contains(expected), "{err}");
        }
    }

    /// A theme with only a dark palette uses it in light mode too, instead of Piton's palettes; the user can still
    /// pick an inherited one.
    #[test]
    fn a_dark_only_theme_stays_dark() {
        let dark = "name = \"Dark\"\n[palettes.ink]\nname = \"Ink\"\nappearance = \"dark\"\n";
        let catalog = catalog(&[("dark", dark)]).unwrap();
        let selection = Selection {
            theme: Some("dark"),
            ..Selection::default()
        };
        let theme = resolved(&catalog, &selection);
        assert_eq!((theme.light.id.as_str(), theme.dark.id.as_str()), ("ink", "ink"));
        let picked = resolved(
            &catalog,
            &Selection {
                palettes: BTreeMap::from([(Appearance::Dark, "midnight")]),
                ..selection
            },
        );
        assert_eq!(picked.dark.id, "midnight");
        // A theme with no palette of its own uses Piton's.
        let bare = super::tests::catalog(&[("bare", "name = \"Bare\"\n")]).unwrap();
        let theme = resolved(
            &bare,
            &Selection {
                theme: Some("bare"),
                ..Selection::default()
            },
        );
        assert_eq!(theme.dark.id, "graphite");
    }

    #[test]
    fn summaries_list_inherited_palettes() {
        let child = "name = \"Child\"\nextends = \"neon\"\n";
        let catalog = catalog(&[("neon", NEON), ("child", child)]).unwrap();
        let summaries = catalog.summaries();
        let child = summaries.iter().find(|s| s.id == "child").unwrap();
        let ids: Vec<&str> = child.palettes.iter().map(|p| p.id.as_str()).collect();
        assert_eq!(ids, ["night", "day", "graphite", "midnight", "light"]);
    }
}
