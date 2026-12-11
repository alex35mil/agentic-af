//! `config.client.toml` in the global tier: the apps' preferences, served by the host to every client (the Mac app,
//! iPhone, iPad). Settings are grouped (`[appearance]`), and each takes one value for every device or a table of
//! device sections (`code_font = { default = "Iosevka", ipad = "Berkeley Mono" }`); the most specific section that
//! matches a device wins. A device keeps a value of its own in its app, never in a file. `[keyboard]` is in
//! [`super::keyboard`]; `[layout]` and `[session]` are here.

use serde::{Deserialize, Deserializer, Serialize};

/// A device a client runs on, as its view hello says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Device {
    Mac,
    Iphone,
    Ipad,
}

impl Device {
    /// The sections that apply to this device, most specific first.
    pub fn sections(self) -> &'static [DeviceSection] {
        match self {
            Device::Mac => &[DeviceSection::Mac, DeviceSection::Default],
            Device::Iphone => &[DeviceSection::Iphone, DeviceSection::Mobile, DeviceSection::Default],
            Device::Ipad => &[DeviceSection::Ipad, DeviceSection::Mobile, DeviceSection::Default],
        }
    }

    /// The sections more specific than `section` that apply to this device: the ones that would hide a value set
    /// there. Empty when `section` doesn't apply to this device.
    pub fn narrower_than(self, section: DeviceSection) -> &'static [DeviceSection] {
        let sections = self.sections();
        match sections.iter().position(|s| *s == section) {
            Some(index) => &sections[..index],
            None => &[],
        }
    }
}

/// One section of a per-device value: every device, or the devices it names. Named by device, never by OS.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeviceSection {
    /// Every device.
    Default,
    Mac,
    /// iPhone and iPad.
    Mobile,
    Iphone,
    Ipad,
}

impl DeviceSection {
    pub const ALL: [DeviceSection; 5] = [
        DeviceSection::Default,
        DeviceSection::Mac,
        DeviceSection::Mobile,
        DeviceSection::Iphone,
        DeviceSection::Ipad,
    ];
}

/// A value's device sections, as written; at least one is set.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Sections<T> {
    #[serde(default = "none", skip_serializing_if = "Option::is_none")]
    pub default: Option<T>,
    #[serde(default = "none", skip_serializing_if = "Option::is_none")]
    pub mac: Option<T>,
    #[serde(default = "none", skip_serializing_if = "Option::is_none")]
    pub mobile: Option<T>,
    #[serde(default = "none", skip_serializing_if = "Option::is_none")]
    pub iphone: Option<T>,
    #[serde(default = "none", skip_serializing_if = "Option::is_none")]
    pub ipad: Option<T>,
}

fn none<T>() -> Option<T> {
    None
}

impl<T> Sections<T> {
    fn empty() -> Self {
        Self {
            default: None,
            mac: None,
            mobile: None,
            iphone: None,
            ipad: None,
        }
    }

    pub fn get(&self, section: DeviceSection) -> Option<&T> {
        match section {
            DeviceSection::Default => self.default.as_ref(),
            DeviceSection::Mac => self.mac.as_ref(),
            DeviceSection::Mobile => self.mobile.as_ref(),
            DeviceSection::Iphone => self.iphone.as_ref(),
            DeviceSection::Ipad => self.ipad.as_ref(),
        }
    }

    fn slot(&mut self, section: DeviceSection) -> &mut Option<T> {
        match section {
            DeviceSection::Default => &mut self.default,
            DeviceSection::Mac => &mut self.mac,
            DeviceSection::Mobile => &mut self.mobile,
            DeviceSection::Iphone => &mut self.iphone,
            DeviceSection::Ipad => &mut self.ipad,
        }
    }

    fn is_empty(&self) -> bool {
        DeviceSection::ALL.iter().all(|section| self.get(*section).is_none())
    }

    /// Only `default` is set.
    fn only_default(&self) -> bool {
        DeviceSection::ALL
            .iter()
            .all(|section| matches!(section, DeviceSection::Default) == self.get(*section).is_some())
    }
}

/// A client setting's value: the same on every device, or per device section.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(untagged)]
pub enum PerDevice<T> {
    Every(T),
    Sections(Sections<T>),
}

impl<T> PerDevice<T> {
    /// The value for `device` and the section it comes from: the most specific section set.
    pub fn resolve(&self, device: Device) -> Option<(&T, DeviceSection)> {
        match self {
            PerDevice::Every(value) => Some((value, DeviceSection::Default)),
            PerDevice::Sections(sections) => device
                .sections()
                .iter()
                .find_map(|section| sections.get(*section).map(|value| (value, *section))),
        }
    }

    /// The value of one section as written (a plain value is `default`).
    pub fn get(&self, section: DeviceSection) -> Option<&T> {
        match self {
            PerDevice::Every(value) => matches!(section, DeviceSection::Default).then_some(value),
            PerDevice::Sections(sections) => sections.get(section),
        }
    }

    fn into_sections(self) -> Sections<T> {
        match self {
            PerDevice::Every(value) => Sections {
                default: Some(value),
                ..Sections::empty()
            },
            PerDevice::Sections(sections) => sections,
        }
    }

    /// The value with `section` set to `value` (removed for `None`). Setting a value also removes the sections more
    /// specific than `section` that apply to `device`, so on that device the chosen section is the one in effect;
    /// other devices' sections stay. A value left with only `default` becomes plain; one with no section is `None`.
    pub fn with_section(
        current: Option<Self>,
        section: DeviceSection,
        value: Option<T>,
        device: Device,
    ) -> Option<Self> {
        let mut sections = current.map_or_else(Sections::empty, PerDevice::into_sections);
        if value.is_some() {
            for narrower in device.narrower_than(section) {
                *sections.slot(*narrower) = None;
            }
        }
        *sections.slot(section) = value;
        if sections.is_empty() {
            None
        } else if sections.only_default() {
            sections.default.map(PerDevice::Every)
        } else {
            Some(PerDevice::Sections(sections))
        }
    }
}

impl<'de, T: serde::de::DeserializeOwned> Deserialize<'de> for PerDevice<T> {
    /// A table is the device sections (an unknown section name or an empty table is refused); anything else is the
    /// value for every device. No client setting's own value is a table.
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        let raw = toml::Value::deserialize(deserializer)?;
        match raw {
            toml::Value::Table(_) => {
                let sections = Sections::<T>::deserialize(raw).map_err(D::Error::custom)?;
                match sections.is_empty() {
                    true => Err(D::Error::custom(
                        "a per-device value needs at least one of default, mac, mobile, iphone, ipad",
                    )),
                    false => Ok(PerDevice::Sections(sections)),
                }
            }
            toml::Value::String(_)
            | toml::Value::Integer(_)
            | toml::Value::Float(_)
            | toml::Value::Boolean(_)
            | toml::Value::Datetime(_)
            | toml::Value::Array(_) => T::deserialize(raw).map(PerDevice::Every).map_err(D::Error::custom),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ClientFile {
    #[serde(default)]
    pub appearance: AppearanceGroup,
    /// Key bindings for the apps' actions.
    #[serde(default)]
    pub keyboard: super::keyboard::KeyboardGroup,
    #[serde(default)]
    pub layout: LayoutGroup,
    #[serde(default)]
    pub session: SessionGroup,
}

/// `[session]`: the session's view. Its widgets are one list, in display order; each entry is a widget's name, or a
/// table with its `name` and options. A device's list says everything about that device:
///
/// ```toml
/// [session]
/// widgets = [{ name = "work", extended = true }, "diff", "limits"]   # unset: all five, none extended
/// ```
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct SessionGroup {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub widgets: Option<PerDevice<SessionWidgets>>,
}

/// A device's widgets, in display order, each at most once.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(transparent)]
pub struct SessionWidgets(Vec<SessionWidget>);

impl<'de> Deserialize<'de> for SessionWidgets {
    /// Refuses a widget listed twice: its options would disagree.
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let widgets = Vec::<SessionWidget>::deserialize(deserializer)?;
        for (index, widget) in widgets.iter().enumerate() {
            if widgets[..index].iter().any(|earlier| earlier.name() == widget.name()) {
                return Err(serde::de::Error::custom(format!(
                    "the widget `{}` is listed twice",
                    widget.name()
                )));
            }
        }
        Ok(Self(widgets))
    }
}

/// A widget of the session's view, with its options. Written as its name when no option is set, else as a table with
/// its `name` and the options set, so switching an option back leaves the file as it was.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionWidget {
    /// The work item, its plan, pull requests, and branch.
    Work { extended: bool },
    /// What the checkout changes against its base.
    Diff { extended: bool },
    /// The context window's use and the session's totals.
    Context { extended: bool },
    /// The account's 5-hour and weekly limits: one form only.
    Limits,
    /// Sandbox or host, clients, fnox.
    Environment { extended: bool },
}

impl SessionWidget {
    pub const NAMES: [&'static str; 5] = ["work", "diff", "context", "limits", "environment"];

    pub fn name(self) -> &'static str {
        match self {
            SessionWidget::Work { .. } => "work",
            SessionWidget::Diff { .. } => "diff",
            SessionWidget::Context { .. } => "context",
            SessionWidget::Limits => "limits",
            SessionWidget::Environment { .. } => "environment",
        }
    }
}

/// A widget's table form, as written: `name` picks the widget, and each takes only its own options.
#[derive(Deserialize)]
#[serde(tag = "name", rename_all = "snake_case", deny_unknown_fields)]
enum WidgetTable {
    Work {
        #[serde(default)]
        extended: bool,
    },
    Diff {
        #[serde(default)]
        extended: bool,
    },
    Context {
        #[serde(default)]
        extended: bool,
    },
    Limits {},
    Environment {
        #[serde(default)]
        extended: bool,
    },
}

impl From<WidgetTable> for SessionWidget {
    fn from(table: WidgetTable) -> Self {
        match table {
            WidgetTable::Work { extended } => SessionWidget::Work { extended },
            WidgetTable::Diff { extended } => SessionWidget::Diff { extended },
            WidgetTable::Context { extended } => SessionWidget::Context { extended },
            WidgetTable::Limits {} => SessionWidget::Limits,
            WidgetTable::Environment { extended } => SessionWidget::Environment { extended },
        }
    }
}

impl<'de> Deserialize<'de> for SessionWidget {
    /// A name is the widget with no option set; a table is its name and options.
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        let raw = toml::Value::deserialize(deserializer)?;
        let table = match raw {
            toml::Value::String(name) => toml::Value::Table(toml::Table::from_iter([(
                "name".to_string(),
                toml::Value::String(name),
            )])),
            toml::Value::Table(_) => raw,
            toml::Value::Integer(_)
            | toml::Value::Float(_)
            | toml::Value::Boolean(_)
            | toml::Value::Datetime(_)
            | toml::Value::Array(_) => {
                return Err(D::Error::custom(
                    "a widget is its name, or a table with its `name` and options",
                ));
            }
        };
        WidgetTable::deserialize(table)
            .map(SessionWidget::from)
            .map_err(D::Error::custom)
    }
}

impl Serialize for SessionWidget {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        match self {
            SessionWidget::Work { extended: true }
            | SessionWidget::Diff { extended: true }
            | SessionWidget::Context { extended: true }
            | SessionWidget::Environment { extended: true } => {
                let mut map = serializer.serialize_map(Some(2))?;
                map.serialize_entry("name", self.name())?;
                map.serialize_entry("extended", &true)?;
                map.end()
            }
            SessionWidget::Work { extended: false }
            | SessionWidget::Diff { extended: false }
            | SessionWidget::Context { extended: false }
            | SessionWidget::Limits
            | SessionWidget::Environment { extended: false } => serializer.serialize_str(self.name()),
        }
    }
}

/// `[layout]`: how the apps arrange a session's window:
///
/// ```toml
/// [layout]
/// column_max_width = 860          # points; unset: the apps' default
/// session_cards = "compact"       # normal, compact; unset: normal
/// ```
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LayoutGroup {
    /// The widest the conversation column (the conversation and the prompt box) gets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub column_max_width: Option<PerDevice<ColumnWidth>>,
    /// How much each session card in the session list shows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_cards: Option<PerDevice<SessionCards>>,
}

/// How the session list draws a session: its full card, or one line.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionCards {
    /// Where it runs and its state, the title, then its item, draft, mode, clients, and last activity.
    Normal,
    /// One line: its state's dot, the title, and the draft mark.
    Compact,
}

impl SessionCards {
    pub const NAMES: [&'static str; 2] = ["normal", "compact"];
}

/// The conversation column's maximum width in points, within [`ColumnWidth::RANGE`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub struct ColumnWidth(u32);

impl ColumnWidth {
    /// Narrower would leave no room for the cards; wider than any screen is a typo.
    pub const RANGE: std::ops::RangeInclusive<u32> = 480..=2400;

    #[cfg(test)]
    pub fn points(self) -> u32 {
        self.0
    }
}

impl TryFrom<u32> for ColumnWidth {
    type Error = String;

    fn try_from(points: u32) -> Result<Self, String> {
        match Self::RANGE.contains(&points) {
            true => Ok(Self(points)),
            false => Err(format!(
                "column_max_width must be {} to {} points, not {points}",
                Self::RANGE.start(),
                Self::RANGE.end()
            )),
        }
    }
}

impl<'de> Deserialize<'de> for ColumnWidth {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let points = u32::deserialize(deserializer)?;
        Self::try_from(points).map_err(serde::de::Error::custom)
    }
}

/// `[appearance]`: the theme (see [`super::theme`]), light or dark, the palettes, and the user's token overrides:
///
/// ```toml
/// [appearance]
/// theme = "piton"                 # unset: piton
/// mode = "system"                 # system, light, dark
/// dark_palette = "midnight"       # unset: the theme's default
///
/// [appearance.tokens]             # every theme; no colors
/// "font.mono.family" = "Berkeley Mono"
///
/// [appearance.overrides.piton.tokens]                # one theme
/// "font.body.size" = 15
/// [appearance.overrides.piton.palettes.midnight]     # one theme's palette: colors
/// "color.accent.fg" = "#7AE7FF"
/// ```
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AppearanceGroup {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub theme: Option<PerDevice<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<PerDevice<super::theme::Mode>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub light_palette: Option<PerDevice<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dark_palette: Option<PerDevice<String>>,
    /// Every theme's overrides: any token but colors.
    #[serde(default, skip_serializing_if = "indexmap::IndexMap::is_empty")]
    pub tokens: super::theme::TokenValues,
    /// One theme's overrides, by theme id.
    #[serde(default, skip_serializing_if = "indexmap::IndexMap::is_empty")]
    pub overrides: indexmap::IndexMap<String, ThemeOverrides>,
}

/// The user's overrides for one theme: its tokens, and its palettes' colors.
#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ThemeOverrides {
    #[serde(default, skip_serializing_if = "indexmap::IndexMap::is_empty")]
    pub tokens: super::theme::TokenValues,
    #[serde(default, skip_serializing_if = "indexmap::IndexMap::is_empty")]
    pub palettes: indexmap::IndexMap<String, super::theme::TokenValues>,
}

impl AppearanceGroup {
    /// The overrides name tokens that exist, in a place that takes them, with values of their types.
    pub fn check(&self) -> Result<(), String> {
        use super::theme::{Place, check_values};
        check_values("appearance.tokens", &self.tokens, Place::Theme).map_err(|e| e.to_string())?;
        for (theme, overrides) in &self.overrides {
            check_values(
                &format!("appearance.overrides.{theme}.tokens"),
                &overrides.tokens,
                Place::Theme,
            )
            .map_err(|e| e.to_string())?;
            for (palette, colors) in &overrides.palettes {
                check_values(
                    &format!("appearance.overrides.{theme}.palettes.{palette}"),
                    colors,
                    Place::Palette,
                )
                .map_err(|e| e.to_string())?;
            }
        }
        Ok(())
    }

    /// What `device` selects.
    pub fn selection(&self, device: Device) -> super::theme::Selection<'_> {
        use super::theme::Appearance;
        fn on(value: &Option<PerDevice<String>>, device: Device) -> Option<&str> {
            value
                .as_ref()
                .and_then(|value| value.resolve(device))
                .map(|(value, _)| value.as_str())
        }
        let theme = on(&self.theme, device);
        let overrides = self.overrides.get(theme.unwrap_or(super::theme::BUILT_IN));
        let palettes = [
            (Appearance::Light, on(&self.light_palette, device)),
            (Appearance::Dark, on(&self.dark_palette, device)),
        ]
        .into_iter()
        .filter_map(|(appearance, id)| id.map(|id| (appearance, id)))
        .collect();
        super::theme::Selection {
            theme,
            mode: self
                .mode
                .as_ref()
                .and_then(|mode| mode.resolve(device))
                .map(|(mode, _)| *mode)
                .unwrap_or_default(),
            palettes,
            tokens: Some(&self.tokens),
            theme_tokens: overrides.map(|o| &o.tokens),
            palette_tokens: overrides.map(|o| &o.palettes),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(text: &str) -> Result<ClientFile, toml::de::Error> {
        toml::from_str(text)
    }

    fn font(text: &str) -> PerDevice<String> {
        parse(&format!("[appearance]\ntheme = {text}\n"))
            .unwrap()
            .appearance
            .theme
            .unwrap()
    }

    #[test]
    fn plain_values_and_sections_parse() {
        assert_eq!(font("\"Iosevka\""), PerDevice::Every("Iosevka".into()));
        let sections = font("{ default = \"Iosevka\", ipad = \"Berkeley Mono\" }");
        assert_eq!(
            sections.get(DeviceSection::Default).map(String::as_str),
            Some("Iosevka")
        );
        assert_eq!(
            sections.get(DeviceSection::Ipad).map(String::as_str),
            Some("Berkeley Mono")
        );
        assert_eq!(sections.get(DeviceSection::Mac), None);
        // Refused: an unknown section, an empty table, a wrong type in a section or as the plain value, an ungrouped
        // key, an unknown group.
        for bad in [
            "[appearance]\ntheme = { ipda = \"x\" }\n",
            "[appearance]\ntheme = {}\n",
            "[appearance]\ntheme = { mac = 1 }\n",
            "[appearance]\ntheme = 1\n",
            "theme = \"x\"\n",
            "[looks]\ntheme = \"x\"\n",
        ] {
            assert!(parse(bad).is_err(), "{bad}");
        }
        let err = parse("[appearance]\ntheme = { ipda = \"x\" }\n").unwrap_err();
        assert!(err.to_string().contains("ipda"), "{err}");
    }

    #[test]
    fn the_most_specific_section_wins() {
        let value = font("{ default = \"D\", mobile = \"M\", ipad = \"P\" }");
        let resolved = |device| value.resolve(device).map(|(v, s)| (v.as_str(), s));
        assert_eq!(resolved(Device::Mac), Some(("D", DeviceSection::Default)));
        assert_eq!(resolved(Device::Iphone), Some(("M", DeviceSection::Mobile)));
        assert_eq!(resolved(Device::Ipad), Some(("P", DeviceSection::Ipad)));
        // No section for a device: nothing (the app's default).
        let mac_only = font("{ mac = \"X\" }");
        assert_eq!(mac_only.resolve(Device::Iphone), None);
        assert_eq!(
            mac_only.resolve(Device::Mac).map(|(v, s)| (v.as_str(), s)),
            Some(("X", DeviceSection::Mac))
        );
        assert_eq!(
            PerDevice::Every("E".to_string()).resolve(Device::Ipad),
            Some((&"E".to_string(), DeviceSection::Default))
        );
    }

    #[test]
    fn setting_a_section_hides_nothing_on_this_device() {
        let set = |current: Option<PerDevice<String>>, section, value: Option<&str>, device| {
            PerDevice::with_section(current, section, value.map(str::to_string), device)
        };
        let start = font("{ default = \"D\", mobile = \"M\", ipad = \"P\", iphone = \"I\", mac = \"C\" }");
        // An iPad choosing every iPhone and iPad drops its own `ipad`; the iPhone's stays.
        let mobile = set(Some(start.clone()), DeviceSection::Mobile, Some("N"), Device::Ipad).unwrap();
        assert_eq!(mobile.get(DeviceSection::Ipad), None);
        assert_eq!(mobile.get(DeviceSection::Iphone).map(String::as_str), Some("I"));
        assert_eq!(
            mobile.resolve(Device::Ipad).map(|(_, s)| s),
            Some(DeviceSection::Mobile)
        );
        // An iPad choosing every device drops `ipad` and `mobile`; `mac` and `iphone` stay.
        let every = set(Some(start.clone()), DeviceSection::Default, Some("E"), Device::Ipad).unwrap();
        assert_eq!(
            every.resolve(Device::Ipad).map(|(v, s)| (v.as_str(), s)),
            Some(("E", DeviceSection::Default))
        );
        assert_eq!(every.get(DeviceSection::Mobile), None);
        assert_eq!(every.get(DeviceSection::Mac).map(String::as_str), Some("C"));
        assert_eq!(every.get(DeviceSection::Iphone).map(String::as_str), Some("I"));
        // A Mac choosing every device drops `mac` only.
        let mac = set(Some(start.clone()), DeviceSection::Default, Some("E"), Device::Mac).unwrap();
        assert_eq!(mac.get(DeviceSection::Mac), None);
        assert_eq!(mac.get(DeviceSection::Ipad).map(String::as_str), Some("P"));
        // A section that doesn't apply to this device removes nothing else.
        let other = set(Some(start.clone()), DeviceSection::Mac, Some("Z"), Device::Iphone).unwrap();
        assert_eq!(other.get(DeviceSection::Iphone).map(String::as_str), Some("I"));
        // Removing one section removes only it.
        let removed = set(Some(start), DeviceSection::Ipad, None, Device::Ipad).unwrap();
        assert_eq!(removed.get(DeviceSection::Mobile).map(String::as_str), Some("M"));
        assert_eq!(removed.get(DeviceSection::Ipad), None);
    }

    #[test]
    fn values_collapse_to_plain_and_to_nothing() {
        let plain = PerDevice::with_section(None, DeviceSection::Default, Some("D".to_string()), Device::Mac);
        assert_eq!(plain, Some(PerDevice::Every("D".to_string())));
        let mac = PerDevice::with_section(None, DeviceSection::Mac, Some("C".to_string()), Device::Mac).unwrap();
        assert!(matches!(mac, PerDevice::Sections(_)));
        // Back to plain once only `default` is left; nothing once no section is.
        let both = PerDevice::with_section(Some(mac), DeviceSection::Default, Some("D".to_string()), Device::Iphone);
        let back = PerDevice::with_section(both, DeviceSection::Mac, None, Device::Mac);
        assert_eq!(back, Some(PerDevice::Every("D".to_string())));
        assert_eq!(
            PerDevice::with_section(back, DeviceSection::Default, None, Device::Mac),
            None
        );
    }

    /// The column width takes a whole number of points in its range, plainly or per device.
    #[test]
    fn column_width_is_checked() {
        let width = |text: &str| {
            parse(&format!("[layout]\ncolumn_max_width = {text}\n")).map(|file| file.layout.column_max_width.unwrap())
        };
        assert_eq!(
            width("860").unwrap().resolve(Device::Mac).map(|(w, _)| w.points()),
            Some(860)
        );
        let sections = width("{ default = 860, mac = 1200 }").unwrap();
        assert_eq!(sections.resolve(Device::Mac).map(|(w, _)| w.points()), Some(1200));
        assert_eq!(sections.resolve(Device::Ipad).map(|(w, _)| w.points()), Some(860));
        for bad in ["479", "2401", "0", "-1", "860.5", "\"wide\"", "{ mac = 100 }"] {
            assert!(width(bad).is_err(), "{bad}");
        }
        let err = width("100").unwrap_err().to_string();
        assert!(err.contains("480 to 2400"), "{err}");
        assert!(parse("[layout]\nsidebar = 1\n").is_err());
    }

    #[test]
    fn session_cards_take_a_density_per_device() {
        let cards = |text: &str| {
            parse(&format!("[layout]\nsession_cards = {text}\n")).map(|file| file.layout.session_cards.unwrap())
        };
        let sections = cards("{ default = \"normal\", iphone = \"compact\" }").unwrap();
        assert_eq!(
            sections.resolve(Device::Mac).map(|(c, _)| *c),
            Some(SessionCards::Normal)
        );
        assert_eq!(
            sections.resolve(Device::Iphone).map(|(c, _)| *c),
            Some(SessionCards::Compact)
        );
        for bad in ["\"tiny\"", "1", "true"] {
            assert!(cards(bad).is_err(), "{bad}");
        }
    }

    /// Written back, a plain value is the value and sections are a table: what the file holds.
    #[test]
    fn serializes_as_written() {
        let file = parse(
            "[appearance]\nmode = \"dark\"\ntheme = { mac = \"A\", ipad = \"B\" }\n\n[appearance.tokens]\n\"font.mono.family\" = \"Iosevka\"\n",
        )
        .unwrap();
        assert_eq!(
            serde_json::to_value(&file).unwrap(),
            serde_json::json!({
                "appearance": {
                    "theme": {"mac": "A", "ipad": "B"},
                    "mode": "dark",
                    "tokens": {"font.mono.family": "Iosevka"},
                },
                "keyboard": {},
                "layout": {},
                "session": {},
            })
        );
        // Read back from JSON, as the apps' writes are.
        let json: PerDevice<serde_json::Value> = serde_json::from_value(serde_json::json!({"ipad": "B"})).unwrap();
        assert_eq!(json.get(DeviceSection::Ipad), Some(&serde_json::json!("B")));
    }

    fn widgets(text: &str) -> Result<PerDevice<SessionWidgets>, toml::de::Error> {
        parse(&format!("[session]\nwidgets = {text}\n")).map(|file| file.session.widgets.unwrap())
    }

    fn on(value: &PerDevice<SessionWidgets>, device: Device) -> Vec<SessionWidget> {
        value.resolve(device).map(|(w, _)| w.0.clone()).unwrap_or_default()
    }

    /// One list of names, in display order.
    #[test]
    fn widgets_are_a_plain_list() {
        let value = widgets("[\"limits\", \"work\", \"environment\"]").unwrap();
        assert_eq!(
            on(&value, Device::Ipad),
            [
                SessionWidget::Limits,
                SessionWidget::Work { extended: false },
                SessionWidget::Environment { extended: false },
            ]
        );
        assert_eq!(on(&widgets("[]").unwrap(), Device::Mac), []);
    }

    /// Names and tables mix, and each device takes its own list, as the issue's example writes them.
    #[test]
    fn widgets_mix_names_and_tables_per_device() {
        let value = widgets(
            r#"{ default = [{ name = "work", extended = true }, "diff", "context", "limits", "environment"], mac = [{ name = "work", extended = true }, { name = "diff", extended = true }, "context", "limits", "environment"], iphone = ["work", "limits"] }"#,
        )
        .unwrap();
        let rest = [
            SessionWidget::Context { extended: false },
            SessionWidget::Limits,
            SessionWidget::Environment { extended: false },
        ];
        let ipad = [
            &[
                SessionWidget::Work { extended: true },
                SessionWidget::Diff { extended: false },
            ][..],
            &rest,
        ]
        .concat();
        let mac = [
            &[
                SessionWidget::Work { extended: true },
                SessionWidget::Diff { extended: true },
            ][..],
            &rest,
        ]
        .concat();
        assert_eq!(on(&value, Device::Ipad), ipad);
        assert_eq!(on(&value, Device::Mac), mac);
        assert_eq!(
            on(&value, Device::Iphone),
            [SessionWidget::Work { extended: false }, SessionWidget::Limits]
        );
        // A table with no option set is the widget's default form.
        assert_eq!(
            on(
                &widgets("[{ name = \"diff\" }, { name = \"limits\" }]").unwrap(),
                Device::Mac
            ),
            [SessionWidget::Diff { extended: false }, SessionWidget::Limits]
        );
    }

    /// An unknown or repeated name, an option a widget doesn't take, or an entry of another shape fails the file; so
    /// does the old `[context]`.
    #[test]
    fn widgets_are_checked() {
        for (bad, says) in [
            ("[\"wrok\"]", "wrok"),
            ("[{ name = \"wrok\" }]", "wrok"),
            (
                "[\"diff\", { name = \"diff\", extended = true }]",
                "`diff` is listed twice",
            ),
            ("{ iphone = [\"work\", \"work\"] }", "`work` is listed twice"),
            ("[{ name = \"limits\", extended = true }]", "extended"),
            ("[{ name = \"work\", collapsed = true }]", "collapsed"),
            ("[{ extended = true }]", "name"),
            ("[1]", "a widget is its name"),
            ("\"work\"", ""),
        ] {
            let err = widgets(bad).unwrap_err().to_string();
            assert!(err.contains(says), "{bad}: {err}");
        }
        for old in [
            "[context]\npanels = [\"work\"]\n",
            "[context]\nextended = [\"diff\"]\n",
            "[session]\npanels = [\"work\"]\n",
        ] {
            assert!(parse(old).is_err(), "{old}");
        }
    }

    /// Written back, an entry with no option set is its name and one with options a table: what the file holds.
    #[test]
    fn widgets_serialize_as_written() {
        let value =
            widgets("[{ name = \"work\", extended = true }, { name = \"diff\", extended = false }, \"limits\"]")
                .unwrap();
        assert_eq!(
            serde_json::to_value(&value).unwrap(),
            serde_json::json!([{"name": "work", "extended": true}, "diff", "limits"])
        );
        // Read back from JSON, as the apps' writes are.
        let json: SessionWidgets =
            serde_json::from_value(serde_json::json!(["context", {"name": "environment", "extended": true}])).unwrap();
        assert_eq!(
            json.0,
            [
                SessionWidget::Context { extended: false },
                SessionWidget::Environment { extended: true }
            ]
        );
    }
}
