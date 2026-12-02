import Foundation

/// Light or dark: what a palette is designed for.
public enum Appearance: String, Codable, Sendable, Hashable {
    case light
    case dark
}

/// Follow the system's appearance, or always one.
public enum AppearanceMode: String, Codable, Sendable, Hashable, CaseIterable {
    case system
    case light
    case dark
}

/// A color with components in 0...1 (sRGB), from `#RRGGBB` or `#RRGGBBAA`.
public struct ThemeColor: Sendable, Hashable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init?(hex: String) {
        guard hex.wholeMatch(of: /#([0-9a-fA-F]{6}|[0-9a-fA-F]{8})/) != nil,
            let value = UInt64(hex.dropFirst(), radix: 16)
        else { return nil }
        let hasAlpha = hex.count == 9
        let rgb = hasAlpha ? value >> 8 : value
        red = Double((rgb >> 16) & 0xFF) / 255
        green = Double((rgb >> 8) & 0xFF) / 255
        blue = Double(rgb & 0xFF) / 255
        alpha = hasAlpha ? Double(value & 0xFF) / 255 : 1
    }
}

/// A resolved token value: a number (a length in points, or a plain number), font families in order of preference, or
/// a font weight.
public enum TokenValue: Sendable, Hashable, Codable {
    case number(Double)
    case families([String])
    case weight(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let families = try? container.decode([String].self) {
            self = .families(families)
        } else {
            self = .weight(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let number): try container.encode(number)
        case .families(let families): try container.encode(families)
        case .weight(let weight): try container.encode(weight)
        }
    }
}

/// One palette, resolved: its colors by token key.
public struct ResolvedPalette: Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    /// What it was designed for: how the system's own controls draw over it.
    public let appearance: Appearance
    public let colors: [String: String]

    public init(id: String, name: String, appearance: Appearance, colors: [String: String]) {
        self.id = id
        self.name = name
        self.appearance = appearance
        self.colors = colors
    }
}

/// The theme this device draws with, resolved by the host: every token but the colors, and the palette for each
/// system appearance (with a fixed mode, both are that mode's).
public struct ResolvedTheme: Codable, Sendable, Hashable {
    public let theme: String
    public let name: String
    public let mode: AppearanceMode
    public let tokens: [String: TokenValue]
    public let light: ResolvedPalette
    public let dark: ResolvedPalette

    public init(
        theme: String, name: String, mode: AppearanceMode, tokens: [String: TokenValue], light: ResolvedPalette,
        dark: ResolvedPalette
    ) {
        self.theme = theme
        self.name = name
        self.mode = mode
        self.tokens = tokens
        self.light = light
        self.dark = dark
    }

    public func palette(for appearance: Appearance) -> ResolvedPalette {
        switch appearance {
        case .light: light
        case .dark: dark
        }
    }
}

extension ResolvedTheme {
    /// What the apps draw with before the host has ever sent a theme: the built-in theme as the daemon resolves it with
    /// no choices (Light and Graphite). `builtInThemeMatchesTheDaemon` checks it against the daemon's `theme.json` fixture.
    public static let builtIn: ResolvedTheme = {
        /// A role's three colors: `fill` is its `fg`.
        func role(_ name: String, _ fg: String, onFill: String) -> [String: String] {
            ["color.\(name).fg": fg, "color.\(name).fill": fg, "color.\(name).on-fill": onFill]
        }
        let base = "#272B30"
        let colors: [String: String] = [
            "color.border": "#FFFFFF21", "color.backdrop": "#000000CC", "color.glow": "#FFFFFFCC",
            "color.grid": "#FFFFFF05", "color.ink": "#FFFFFF", "color.scrim": "#00000059",
            "color.surface.base": base, "color.surface.raised": "#2D3238", "color.surface.overlay": "#34393F",
            "color.text.primary": "#FFFFFFEB", "color.text.secondary": "#FFFFFF94",
            "color.text.tertiary": "#FFFFFF5C",
        ]
        .merging(role("accent", "#00F0FF", onFill: base)) { a, _ in a }
        .merging(role("success", "#4DE08F", onFill: base)) { a, _ in a }
        .merging(role("info", "#FFFFFF5C", onFill: base)) { a, _ in a }
        .merging(role("warning", "#FFD60A", onFill: base)) { a, _ in a }
        .merging(role("danger", "#FF4D6E", onFill: base)) { a, _ in a }
        let numbers: [String: Double] = [
            "border.width": 1, "control.icon.glyph": 15, "control.icon.size": 38,
            "control.padding.horizontal": 14, "control.padding.vertical": 8, "control.tracking": 1.2,
            "font.body.size": 16, "font.callout.size": 15, "font.caption.size": 12, "font.footnote.size": 13,
            "font.headline.size": 17, "font.label.size": 10, "font.label.tracking": 1.6, "font.line-spacing": 5,
            "grid.line-width": 0.5, "grid.step": 28, "marker.width": 2, "control.disabled.opacity": 0.35,
            "control.pressed.opacity": 0.6, "cut.l": 9, "cut.m": 8, "cut.s": 6, "space.base": 4,
            "space.l": 16, "space.m": 12, "space.s": 8, "space.xl": 24, "space.xs": 4, "space.xxl": 32,
        ]
        var tokens = numbers.mapValues(TokenValue.number)
        tokens["font.body.family"] = .families(["system"])
        tokens["font.mono.family"] = .families(["system-mono"])
        tokens["control.icon.weight"] = .weight("semibold")
        let graphite = ResolvedPalette(id: "graphite", name: "Graphite", appearance: .dark, colors: colors)
        let light = ResolvedPalette(
            id: "light", name: "Light", appearance: .light,
            colors: [
                "color.border": "#14171A21", "color.backdrop": "#000000CC", "color.glow": "#FFFFFF00",
                "color.grid": "#14171A09", "color.ink": "#14171A", "color.scrim": "#0000002E",
                "color.surface.base": "#E8EBEE", "color.surface.raised": "#F0F2F4",
                "color.surface.overlay": "#F8F9FA", "color.text.primary": "#14171AEB",
                "color.text.secondary": "#14171AA8", "color.text.tertiary": "#14171A7A",
            ]
            .merging(role("accent", "#006E86", onFill: "#FFFFFF")) { a, _ in a }
            .merging(role("success", "#0E7543", onFill: "#FFFFFF")) { a, _ in a }
            .merging(role("info", "#14171A7A", onFill: "#FFFFFF")) { a, _ in a }
            .merging(role("warning", "#8A5A00", onFill: "#FFFFFF")) { a, _ in a }
            .merging(role("danger", "#C01D3B", onFill: "#FFFFFF")) { a, _ in a })
        return ResolvedTheme(
            theme: "piton", name: "Piton", mode: .system, tokens: tokens, light: light, dark: graphite)
    }()
}

/// A theme as the pickers list it.
public struct ThemeSummary: Codable, Sendable, Hashable, Identifiable {
    public struct Palette: Codable, Sendable, Hashable, Identifiable {
        public let id: String
        public let name: String
        public let appearance: Appearance
    }

    public let id: String
    public let name: String
    /// Its palettes and the ones it inherits.
    public let palettes: [Palette]
}

/// The theme state the host sends: the resolved theme, or why the selection can't be used, and every theme.
public struct ThemeState: Codable, Sendable, Hashable {
    public let resolved: ResolvedTheme?
    public let error: String?
    public let themes: [ThemeSummary]
}

/// This device's copy of the last theme the host resolved for it, for starting offline. A selection the host can't
/// resolve keeps the last good one.
public struct ThemeCache {
    let defaults: UserDefaults
    static let key = "appearance.theme"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func cache(_ state: DaemonState) {
        guard let resolved = state.theme.resolved, let data = try? JSONEncoder().encode(resolved) else { return }
        defaults.set(data, forKey: Self.key)
    }

    public func theme() -> ResolvedTheme? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(ResolvedTheme.self, from: data)
    }
}
