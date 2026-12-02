//! A token's value as written: a literal, a reference to another token, or a function of them. Colors and the color
//! math the functions need live here too.
//!
//! Text forms (a TOML string):
//! - `"{font.body.size}"`: a reference.
//! - `"{font.body.size} * 0.6"`: multiply (lengths, numbers).
//! - `"{color.text.primary} @ 0.58"`: replace a color's alpha.
//! - `"lighten({color.surface.base}, 6%)"`, `"darken(..., 6%)"`: shift HSL lightness by percentage points.
//! - `"mix({color.accent.fg}, {color.surface.base}, 25%)"`: 25% of the first color, the rest of the second.
//! - Color arguments are references, `#RRGGBB(AA)` literals, or other functions; `* n` and `@ a` apply to one term.

use std::fmt;

use super::tokens::{FontWeight, TokenKey, TokenType};

/// A color with components in 0...1 (sRGB).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rgba {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
    pub alpha: f64,
}

impl Rgba {
    /// `#RRGGBB` or `#RRGGBBAA`.
    pub fn parse(hex: &str) -> Option<Self> {
        let digits = hex.strip_prefix('#')?;
        let has_alpha = match digits.len() {
            6 => false,
            8 => true,
            _ => return None,
        };
        if !digits.chars().all(|c| c.is_ascii_hexdigit()) {
            return None;
        }
        let value = u64::from_str_radix(digits, 16).ok()?;
        let rgb = if has_alpha { value >> 8 } else { value };
        let channel = |shift: u32| ((rgb >> shift) & 0xFF) as f64 / 255.0;
        Some(Self {
            red: channel(16),
            green: channel(8),
            blue: channel(0),
            alpha: if has_alpha { (value & 0xFF) as f64 / 255.0 } else { 1.0 },
        })
    }

    /// `#RRGGBB`, or `#RRGGBBAA` when not opaque.
    pub fn hex(&self) -> String {
        let byte = |component: f64| (component.clamp(0.0, 1.0) * 255.0).round() as u8;
        let base = format!("#{:02X}{:02X}{:02X}", byte(self.red), byte(self.green), byte(self.blue));
        match byte(self.alpha) {
            255 => base,
            alpha => format!("{base}{alpha:02X}"),
        }
    }

    /// Shifts HSL lightness by `points` (-100...100 percentage points), keeping hue, saturation, and alpha.
    fn lightened(self, points: f64) -> Self {
        let (hue, saturation, lightness) = self.hsl();
        Self::from_hsl(
            hue,
            saturation,
            (lightness + points / 100.0).clamp(0.0, 1.0),
            self.alpha,
        )
    }

    /// `percent` of `self` and the rest of `other`, per component, alpha included.
    fn mixed(self, other: Self, percent: f64) -> Self {
        let weight = percent / 100.0;
        let blend = |a: f64, b: f64| a * weight + b * (1.0 - weight);
        Self {
            red: blend(self.red, other.red),
            green: blend(self.green, other.green),
            blue: blend(self.blue, other.blue),
            alpha: blend(self.alpha, other.alpha),
        }
    }

    fn hsl(self) -> (f64, f64, f64) {
        let high = self.red.max(self.green).max(self.blue);
        let low = self.red.min(self.green).min(self.blue);
        let lightness = (high + low) / 2.0;
        if high == low {
            return (0.0, 0.0, lightness);
        }
        let delta = high - low;
        let saturation = if lightness > 0.5 {
            delta / (2.0 - high - low)
        } else {
            delta / (high + low)
        };
        let hue = if high == self.red {
            (self.green - self.blue) / delta + if self.green < self.blue { 6.0 } else { 0.0 }
        } else if high == self.green {
            (self.blue - self.red) / delta + 2.0
        } else {
            (self.red - self.green) / delta + 4.0
        };
        (hue / 6.0, saturation, lightness)
    }

    fn from_hsl(hue: f64, saturation: f64, lightness: f64, alpha: f64) -> Self {
        if saturation == 0.0 {
            return Self {
                red: lightness,
                green: lightness,
                blue: lightness,
                alpha,
            };
        }
        let q = if lightness < 0.5 {
            lightness * (1.0 + saturation)
        } else {
            lightness + saturation - lightness * saturation
        };
        let p = 2.0 * lightness - q;
        let channel = |offset: f64| {
            let mut t = hue + offset;
            if t < 0.0 {
                t += 1.0;
            }
            if t > 1.0 {
                t -= 1.0;
            }
            if t < 1.0 / 6.0 {
                p + (q - p) * 6.0 * t
            } else if t < 0.5 {
                q
            } else if t < 2.0 / 3.0 {
                p + (q - p) * (2.0 / 3.0 - t) * 6.0
            } else {
                p
            }
        };
        Self {
            red: channel(1.0 / 3.0),
            green: channel(0.0),
            blue: channel(-1.0 / 3.0),
            alpha,
        }
    }
}

/// A resolved token value.
#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Color(Rgba),
    Length(f64),
    Number(f64),
    /// Families in order of preference; `system` and `system-mono` are the device's fonts.
    FontFamily(Vec<String>),
    FontWeight(FontWeight),
    /// One of a keyword token's names.
    Keyword(&'static str),
}

/// What a value says a token is.
#[derive(Debug, Clone, PartialEq)]
pub enum Expression {
    Literal(Value),
    Reference(TokenKey),
    Multiply(Box<Expression>, f64),
    Alpha(Box<Expression>, f64),
    /// Percentage points, 0...100.
    Lighten(Box<Expression>, f64),
    /// Percentage points, 0...100.
    Darken(Box<Expression>, f64),
    /// Percent of the first color, 0...100.
    Mix(Box<Expression>, Box<Expression>, f64),
    /// Lengths and numbers: `a + b`, `a - b`.
    Add(Box<Expression>, Box<Expression>),
    Subtract(Box<Expression>, Box<Expression>),
    /// Lengths and numbers: the larger or smaller of two.
    Max(Box<Expression>, Box<Expression>),
    Min(Box<Expression>, Box<Expression>),
}

/// Why a value can't be a token's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvalidValue(pub String);

impl fmt::Display for InvalidValue {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

fn invalid(reason: impl Into<String>) -> InvalidValue {
    InvalidValue(reason.into())
}

impl Expression {
    /// A token's value as written, for a token of `token_type`. Literals and functions are checked against the type
    /// here; references are checked at resolution, where the referenced token's type is known.
    ///
    /// Color: `"#RRGGBB"`, `"#RRGGBBAA"`, or an expression. Length, number: a number, or an expression starting with a
    /// reference. Font family: `["Inter", "system"]`, or one name. Font weight: `"semibold"`, or a reference.
    pub fn parse(value: &toml::Value, token_type: TokenType) -> Result<Self, InvalidValue> {
        if let toml::Value::String(text) = value
            && (matches!(token_type, TokenType::Color)
                || text.starts_with('{')
                || (matches!(token_type, TokenType::Length | TokenType::Number)
                    && (text.starts_with("max(") || text.starts_with("min("))))
        {
            return Parser::new(text, token_type).parse();
        }
        match token_type {
            TokenType::Color => Err(invalid("expected \"#RRGGBB\", \"#RRGGBBAA\", or an expression")),
            TokenType::Length | TokenType::Number => {
                let number = match value {
                    toml::Value::Integer(n) => *n as f64,
                    toml::Value::Float(n) if n.is_finite() => *n,
                    toml::Value::Float(_)
                    | toml::Value::String(_)
                    | toml::Value::Boolean(_)
                    | toml::Value::Datetime(_)
                    | toml::Value::Array(_)
                    | toml::Value::Table(_) => return Err(invalid("expected a number or an expression")),
                };
                match token_type {
                    TokenType::Length if number < 0.0 => Err(invalid("a length can't be negative")),
                    TokenType::Length => Ok(Self::Literal(Value::Length(number))),
                    TokenType::Number
                    | TokenType::Color
                    | TokenType::FontFamily
                    | TokenType::FontWeight
                    | TokenType::Keyword(_) => Ok(Self::Literal(Value::Number(number))),
                }
            }
            TokenType::FontFamily => {
                let families = match value {
                    toml::Value::String(name) => vec![name.clone()],
                    toml::Value::Array(items) => items
                        .iter()
                        .map(|item| item.as_str().map(str::to_string))
                        .collect::<Option<Vec<_>>>()
                        .ok_or_else(|| invalid("family names must be strings"))?,
                    toml::Value::Integer(_)
                    | toml::Value::Float(_)
                    | toml::Value::Boolean(_)
                    | toml::Value::Datetime(_)
                    | toml::Value::Table(_) => return Err(invalid("expected a family name or a list of them")),
                };
                match families.is_empty() || families.iter().any(String::is_empty) {
                    true => Err(invalid("expected non-empty family names")),
                    false => Ok(Self::Literal(Value::FontFamily(families))),
                }
            }
            TokenType::FontWeight => value
                .as_str()
                .and_then(FontWeight::parse)
                .map(|weight| Self::Literal(Value::FontWeight(weight)))
                .ok_or_else(|| invalid(format!("expected one of {}", FontWeight::NAMES.join(", ")))),
            TokenType::Keyword(names) => value
                .as_str()
                .and_then(|text| names.iter().find(|name| **name == text))
                .map(|name| Self::Literal(Value::Keyword(name)))
                .ok_or_else(|| invalid(format!("expected one of {}", names.join(", ")))),
        }
    }
}

/// Recursive-descent parser for expression text.
struct Parser<'a> {
    text: &'a str,
    index: usize,
    token_type: TokenType,
}

impl<'a> Parser<'a> {
    fn new(text: &'a str, token_type: TokenType) -> Self {
        Self {
            text,
            index: 0,
            token_type,
        }
    }

    fn parse(mut self) -> Result<Expression, InvalidValue> {
        let expression = self.sum(self.token_type)?;
        self.skip_spaces();
        match self.rest() {
            "" => Ok(expression),
            rest => Err(invalid(format!("unexpected {rest:?}"))),
        }
    }

    /// Terms joined by `+` and `-`, left to right: lengths and numbers only.
    fn sum(&mut self, token_type: TokenType) -> Result<Expression, InvalidValue> {
        let mut expression = self.term(token_type)?;
        loop {
            self.skip_spaces();
            let operator = match self.peek() {
                Some(operator @ ('+' | '-')) => operator,
                _ => return Ok(expression),
            };
            match token_type {
                TokenType::Length | TokenType::Number => {}
                TokenType::Color | TokenType::FontFamily | TokenType::FontWeight | TokenType::Keyword(_) => {
                    return Err(invalid(format!(
                        "'{operator}' doesn't apply to {} tokens",
                        token_type.name()
                    )));
                }
            }
            self.index += 1;
            let right = self.term(token_type)?;
            expression = match operator {
                '+' => Expression::Add(Box::new(expression), Box::new(right)),
                _ => Expression::Subtract(Box::new(expression), Box::new(right)),
            };
        }
    }

    /// A primary, optionally followed by `* n` or `@ a`.
    fn term(&mut self, token_type: TokenType) -> Result<Expression, InvalidValue> {
        let primary = self.primary(token_type)?;
        self.skip_spaces();
        match (self.peek(), token_type) {
            (Some('*'), TokenType::Length | TokenType::Number) => {
                self.index += 1;
                Ok(Expression::Multiply(Box::new(primary), self.number()?))
            }
            (Some('@'), TokenType::Color) => {
                self.index += 1;
                let alpha = self.number()?;
                match (0.0..=1.0).contains(&alpha) {
                    true => Ok(Expression::Alpha(Box::new(primary), alpha)),
                    false => Err(invalid("alpha must be between 0 and 1")),
                }
            }
            (Some(operator @ ('*' | '@')), _) => Err(invalid(format!(
                "'{operator}' doesn't apply to {} tokens",
                token_type.name()
            ))),
            _ => Ok(primary),
        }
    }

    fn primary(&mut self, token_type: TokenType) -> Result<Expression, InvalidValue> {
        self.skip_spaces();
        match self.peek() {
            Some('{') => {
                self.index += 1;
                let name = self.read(|c| c != '}');
                if self.peek() != Some('}') {
                    return Err(invalid("missing '}'"));
                }
                self.index += 1;
                TokenKey::parse(name)
                    .map(Expression::Reference)
                    .ok_or_else(|| invalid(format!("invalid reference {name:?}")))
            }
            Some('#') => {
                let start = self.index;
                self.index += 1;
                self.read(|c| c.is_ascii_hexdigit());
                let hex = &self.text[start..self.index];
                match token_type {
                    TokenType::Color => Rgba::parse(hex)
                        .map(|rgba| Expression::Literal(Value::Color(rgba)))
                        .ok_or_else(|| invalid("expected \"#RRGGBB\" or \"#RRGGBBAA\"")),
                    TokenType::Length
                    | TokenType::Number
                    | TokenType::FontFamily
                    | TokenType::FontWeight
                    | TokenType::Keyword(_) => Err(invalid("a color literal only applies to color tokens")),
                }
            }
            Some(c) if c.is_ascii_alphabetic() => {
                let name = self.read(|c| c.is_ascii_alphabetic()).to_string();
                self.function(&name, token_type)
            }
            // A number on its own, inside a sum or a function (`{a} - 8`, `max(..., 2)`).
            Some(c) if c.is_ascii_digit() => match token_type {
                TokenType::Length => Ok(Expression::Literal(Value::Length(self.number()?))),
                TokenType::Number => Ok(Expression::Literal(Value::Number(self.number()?))),
                TokenType::Color | TokenType::FontFamily | TokenType::FontWeight | TokenType::Keyword(_) => Err(
                    invalid(format!("a bare number doesn't apply to {} tokens", token_type.name())),
                ),
            },
            _ => Err(invalid(
                "expected a reference like \"{color.accent.fg}\", a color like \"#RRGGBB\", or a function",
            )),
        }
    }

    fn function(&mut self, name: &str, token_type: TokenType) -> Result<Expression, InvalidValue> {
        match (name, token_type) {
            ("max" | "min", TokenType::Length | TokenType::Number) => {
                self.expect('(')?;
                let first = self.sum(token_type)?;
                self.expect(',')?;
                let second = self.sum(token_type)?;
                self.expect(')')?;
                return Ok(match name {
                    "max" => Expression::Max(Box::new(first), Box::new(second)),
                    _ => Expression::Min(Box::new(first), Box::new(second)),
                });
            }
            ("max" | "min", _) => {
                return Err(invalid(format!(
                    "{name}() applies to lengths and numbers, not {} tokens",
                    token_type.name()
                )));
            }
            (_, TokenType::Color) => {}
            (
                _,
                TokenType::Length
                | TokenType::Number
                | TokenType::FontFamily
                | TokenType::FontWeight
                | TokenType::Keyword(_),
            ) => {
                return Err(invalid(format!(
                    "{name}() only applies to color tokens (lengths and numbers have max, min)"
                )));
            }
        }
        self.expect('(')?;
        let expression = match name {
            "lighten" | "darken" => {
                let color = self.term(TokenType::Color)?;
                self.expect(',')?;
                let points = self.percent()?;
                match name {
                    "lighten" => Expression::Lighten(Box::new(color), points),
                    _ => Expression::Darken(Box::new(color), points),
                }
            }
            "mix" => {
                let first = self.term(TokenType::Color)?;
                self.expect(',')?;
                let second = self.term(TokenType::Color)?;
                self.expect(',')?;
                Expression::Mix(Box::new(first), Box::new(second), self.percent()?)
            }
            _ => return Err(invalid(format!("unknown function {name:?} (lighten, darken, mix)"))),
        };
        self.expect(')')?;
        Ok(expression)
    }

    fn number(&mut self) -> Result<f64, InvalidValue> {
        self.skip_spaces();
        self.read(|c| c.is_ascii_digit() || c == '.')
            .parse::<f64>()
            .ok()
            .filter(|n| n.is_finite())
            .ok_or_else(|| invalid("expected a number"))
    }

    fn percent(&mut self) -> Result<f64, InvalidValue> {
        let value = self.number()?;
        self.expect('%')?;
        match (0.0..=100.0).contains(&value) {
            true => Ok(value),
            false => Err(invalid("a percentage must be between 0% and 100%")),
        }
    }

    fn expect(&mut self, c: char) -> Result<(), InvalidValue> {
        self.skip_spaces();
        match self.peek() == Some(c) {
            true => {
                self.index += c.len_utf8();
                Ok(())
            }
            false => Err(invalid(format!("expected '{c}'"))),
        }
    }

    fn peek(&self) -> Option<char> {
        self.rest().chars().next()
    }

    fn rest(&self) -> &'a str {
        &self.text[self.index..]
    }

    fn read(&mut self, keep: impl Fn(char) -> bool) -> &'a str {
        let start = self.index;
        while let Some(c) = self.peek().filter(|c| keep(*c)) {
            self.index += c.len_utf8();
        }
        &self.text[start..self.index]
    }

    fn skip_spaces(&mut self) {
        while self.peek() == Some(' ') {
            self.index += 1;
        }
    }
}

/// Evaluation of one expression, given how to get a referenced token's value and type.
pub(super) fn evaluate(
    expression: &Expression,
    token_type: TokenType,
    reference: &mut dyn FnMut(&TokenKey, TokenType) -> Result<Value, String>,
) -> Result<Value, String> {
    match expression {
        Expression::Literal(value) => Ok(value.clone()),
        Expression::Reference(key) => reference(key, token_type),
        Expression::Multiply(inner, factor) => match evaluate(inner, token_type, reference)? {
            Value::Length(length) => Ok(Value::Length(length * factor)),
            Value::Number(number) => Ok(Value::Number(number * factor)),
            Value::Color(_) | Value::FontFamily(_) | Value::FontWeight(_) | Value::Keyword(_) => {
                Err(format!("'*' doesn't apply to {} tokens", token_type.name()))
            }
        },
        Expression::Alpha(inner, alpha) => {
            let mut color = color(inner, reference)?;
            color.alpha = *alpha;
            Ok(Value::Color(color))
        }
        Expression::Lighten(inner, points) => Ok(Value::Color(color(inner, reference)?.lightened(*points))),
        Expression::Darken(inner, points) => Ok(Value::Color(color(inner, reference)?.lightened(-points))),
        Expression::Mix(first, second, percent) => {
            let first = color(first, reference)?;
            let second = color(second, reference)?;
            Ok(Value::Color(first.mixed(second, *percent)))
        }
        Expression::Add(a, b) => combine(a, b, token_type, reference, |x, y| x + y),
        Expression::Subtract(a, b) => combine(a, b, token_type, reference, |x, y| x - y),
        Expression::Max(a, b) => combine(a, b, token_type, reference, f64::max),
        Expression::Min(a, b) => combine(a, b, token_type, reference, f64::min),
    }
}

/// Two lengths or numbers into one. A length that comes out negative is clamped to zero, since a size can't be.
fn combine(
    a: &Expression,
    b: &Expression,
    token_type: TokenType,
    reference: &mut dyn FnMut(&TokenKey, TokenType) -> Result<Value, String>,
    operation: fn(f64, f64) -> f64,
) -> Result<Value, String> {
    let a = scalar(evaluate(a, token_type, reference)?, token_type)?;
    let b = scalar(evaluate(b, token_type, reference)?, token_type)?;
    let result = operation(a, b);
    match token_type {
        TokenType::Length => Ok(Value::Length(result.max(0.0))),
        TokenType::Number => Ok(Value::Number(result)),
        TokenType::Color | TokenType::FontFamily | TokenType::FontWeight | TokenType::Keyword(_) => {
            Err(format!("arithmetic doesn't apply to {} tokens", token_type.name()))
        }
    }
}

fn scalar(value: Value, token_type: TokenType) -> Result<f64, String> {
    match value {
        Value::Length(n) | Value::Number(n) => Ok(n),
        Value::Color(_) | Value::FontFamily(_) | Value::FontWeight(_) | Value::Keyword(_) => {
            Err(format!("arithmetic doesn't apply to {} tokens", token_type.name()))
        }
    }
}

fn color(
    expression: &Expression,
    reference: &mut dyn FnMut(&TokenKey, TokenType) -> Result<Value, String>,
) -> Result<Rgba, String> {
    match evaluate(expression, TokenType::Color, reference)? {
        Value::Color(rgba) => Ok(rgba),
        Value::Length(_) | Value::Number(_) | Value::FontFamily(_) | Value::FontWeight(_) | Value::Keyword(_) => {
            Err("a color function needs colors".to_string())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(text: &str, token_type: TokenType) -> Result<Expression, InvalidValue> {
        Expression::parse(&toml::Value::String(text.into()), token_type)
    }

    #[test]
    fn hex_round_trips() {
        assert_eq!(Rgba::parse("#272B30").unwrap().hex(), "#272B30");
        assert_eq!(Rgba::parse("#ffffff21").unwrap().hex(), "#FFFFFF21");
        for bad in ["272B30", "#272B3", "#GG0000", "#272B30A"] {
            assert!(Rgba::parse(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn expressions_parse_for_their_type() {
        assert!(matches!(
            parse("{color.text.primary} @ 0.58", TokenType::Color),
            Ok(Expression::Alpha(..))
        ));
        assert!(matches!(
            parse(
                "mix(lighten({color.accent.fg}, 5%), #000000 @ 0.5, 30%)",
                TokenType::Color
            ),
            Ok(Expression::Mix(..))
        ));
        assert!(matches!(
            parse("{font.body.size} * 0.75", TokenType::Length),
            Ok(Expression::Multiply(..))
        ));
        // Refused: an operator for another type, a function on a length, a bad percentage, an unknown function,
        // trailing text, a color literal for a length.
        for (text, token_type) in [
            ("{font.body.size} @ 0.5", TokenType::Length),
            ("lighten({space.base}, 5%)", TokenType::Length),
            ("lighten({color.accent.fg}, 150%)", TokenType::Color),
            ("brighten({color.accent.fg}, 5%)", TokenType::Color),
            ("{color.accent.fg} junk", TokenType::Color),
            ("{space.base} * #FFFFFF", TokenType::Length),
        ] {
            assert!(parse(text, token_type).is_err(), "{text}");
        }
    }

    /// Sums and `max`/`min` for lengths and numbers: references, bare numbers, nesting; a length never goes below zero.
    #[test]
    fn arithmetic_for_lengths_and_numbers() {
        let value = |text: &str, values: &[(&str, f64)]| {
            let expression = parse(text, TokenType::Length).unwrap();
            let lookup: std::collections::HashMap<String, f64> =
                values.iter().map(|(k, v)| (k.to_string(), *v)).collect();
            let mut reference = |key: &TokenKey, _: TokenType| {
                lookup
                    .get(key.as_str())
                    .map(|n| Value::Length(*n))
                    .ok_or_else(|| format!("no {key}"))
            };
            match evaluate(&expression, TokenType::Length, &mut reference).unwrap() {
                Value::Length(n) => n,
                other @ (Value::Color(_)
                | Value::Number(_)
                | Value::FontFamily(_)
                | Value::FontWeight(_)
                | Value::Keyword(_)) => panic!("{other:?}"),
            }
        };
        let corners = [("corner.m", 4.0), ("row.inset", 8.0)];
        assert_eq!(value("{corner.m} - {row.inset}", &corners), 0.0, "clamped at zero");
        assert_eq!(value("{corner.m} + 2", &corners), 6.0);
        assert_eq!(
            value("max({corner.m} - {row.inset}, {corner.m} * 0.5)", &corners),
            2.0,
            "the fallback when the gap is wider than the corner"
        );
        let concentric = [("corner.m", 16.0), ("row.inset", 8.0)];
        assert_eq!(
            value("max({corner.m} - {row.inset}, {corner.m} * 0.5)", &concentric),
            8.0,
            "concentric when the corner is wider than the gap"
        );
        assert_eq!(value("min(12, {corner.m})", &corners), 4.0);
        // Refused: arithmetic on colors, max on a color, a missing argument.
        assert!(parse("{color.accent.fg} + #000000", TokenType::Color).is_err());
        assert!(parse("max({color.accent.fg}, #000000)", TokenType::Color).is_err());
        assert!(parse("max({corner.m})", TokenType::Length).is_err());
    }

    #[test]
    fn literals_follow_the_type() {
        let family = Expression::parse(&toml::Value::String("Inter".into()), TokenType::FontFamily).unwrap();
        assert_eq!(family, Expression::Literal(Value::FontFamily(vec!["Inter".into()])));
        assert!(Expression::parse(&toml::Value::Integer(-1), TokenType::Length).is_err());
        assert!(Expression::parse(&toml::Value::String("heavyish".into()), TokenType::FontWeight).is_err());
    }

    #[test]
    fn color_math() {
        let black = Rgba::parse("#000000").unwrap();
        let white = Rgba::parse("#FFFFFF").unwrap();
        assert_eq!(black.mixed(white, 50.0).hex(), "#808080");
        assert_eq!(black.lightened(100.0).hex(), "#FFFFFF");
        assert_eq!(white.lightened(-50.0).hex(), "#808080");
    }
}
