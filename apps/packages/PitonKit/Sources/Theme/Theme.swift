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
    /// A named value: a font weight (`semibold`) or a keyword (`shape.corner`'s `round`). The wire doesn't tell them
    /// apart; the token's key does, and its reader decides.
    case name(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let families = try? container.decode([String].self) {
            self = .families(families)
        } else {
            self = .name(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let number): try container.encode(number)
        case .families(let families): try container.encode(families)
        case .name(let name): try container.encode(name)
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
    /// no choices. Bundled as `built-in-theme.json`, which the daemon's tests write (`fixtures`), so it can't drift from
    /// the daemon's.
    public static let builtIn: ResolvedTheme = {
        guard let url = Bundle.module.url(forResource: "built-in-theme", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let theme = try? JSONDecoder().decode(ResolvedTheme.self, from: data)
        else { preconditionFailure("PitonKit's bundled built-in-theme.json is missing or doesn't decode") }
        return theme
    }()
}

/// A theme as the selects list it.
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
    /// Pairs the resolved palettes don't keep readable: a warning to show, not a refusal.
    public let contrast: [String]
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
