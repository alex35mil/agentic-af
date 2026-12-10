import Mermaid
import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The theme views draw with: the host's resolved theme (`ResolvedTheme`, the tokens and a palette per appearance),
/// with the palette for the system's appearance, as typed values. Every view takes its colors, fonts, sizes, and
/// shapes from here (`@Environment(\.theme)`); nothing else holds a look. Until the host has ever sent one, the
/// built-in look (`Theme.builtIn`) applies.
struct Theme: Equatable {
    let resolved: ResolvedTheme
    let palette: ResolvedPalette
    /// Every palette color, built once for the theme: a view reads its colors on every redraw, and building one parses
    /// two hex strings.
    private let colors: Colors
    /// The fonts and every text size, resolved once for the theme.
    let typography: Typography

    init(_ resolved: ResolvedTheme, appearance: PitonKit.Appearance) {
        self.resolved = resolved
        palette = resolved.palette(for: appearance)
        colors = Colors(resolved)
        typography = Typography(resolved)
    }

    /// Equal when they draw the same: the colors follow from `resolved`.
    static func == (a: Theme, b: Theme) -> Bool {
        a.resolved == b.resolved && a.palette == b.palette
    }

    // MARK: Colors

    /// The background behind every screen.
    var base: Color { color("color.surface.base") }
    /// A step up from the base: cards, rows, the composer, buttons.
    var raised: Color { color("color.surface.raised") }
    /// Another step up: the user's messages, dialogs, the command palette.
    var overlay: Color { color("color.surface.overlay") }
    var hairline: Color { color("color.border") }
    var grid: Color { color("color.grid") }
    /// Selection, focus, primary actions, a working session.
    var accent: RoleColors { role("accent") }
    /// Done: a tool's result, a finished step, added lines.
    var success: RoleColors { role("success") }
    /// An informational notice.
    var info: RoleColors { role("info") }
    /// Needs input, host mode, a connection being retried.
    var warning: RoleColors { role("warning") }
    /// Errors, destructive actions, stopping, removed lines.
    var danger: RoleColors { role("danger") }
    var text: Color { color("color.text.primary") }
    var secondary: Color { color("color.text.secondary") }
    var dim: Color { color("color.text.tertiary") }
    /// Behind an overlay over the window.
    var scrim: Color { color("color.scrim") }
    /// Behind the Mac's image viewer.
    var backdrop: Color { color("color.backdrop") }
    /// Code of a meaning (`color.syntax.<meaning>`); plain code is `text`.
    func syntax(_ meaning: CodeMeaning) -> Color { color("color.syntax.\(meaning.rawValue)") }
    /// How strongly a status dot glows, 0...1: the glow token's alpha.
    var glow: Double {
        palette.colors["color.glow"].flatMap(ThemeColor.init(hex:))?.alpha ?? 0
    }

    private func role(_ name: String) -> RoleColors {
        RoleColors(
            fg: color("color.\(name).fg"), fill: color("color.\(name).fill"),
            onFill: color("color.\(name).on-fill"))
    }

    func status(_ status: SessionStatus) -> Color {
        switch status {
        case .needsInput: warning.fg
        case .working: accent.fg
        case .idle: dim
        case .stopping: danger.fg
        }
    }

    /// A session's color in the list: a live one's status, else its state's.
    func state(_ state: SessionState) -> Color {
        switch state {
        case .live(let live): status(live.status)
        case .creating: accent.fg
        case .failed: danger.fg
        case .stopped: dim
        }
    }

    // MARK: Type

    /// Extra space between wrapped lines in the session list and conversations.
    var lineSpacing: CGFloat { length("font.line-spacing") }
    var labelTracking: CGFloat { length("font.label.tracking") }

    // MARK: Spacing and shape

    var space: Spacing {
        Spacing(
            xs: length("space.xs"), s: length("space.s"), m: length("space.m"), l: length("space.l"),
            xl: length("space.xl"), xxl: length("space.xxl"))
    }

    /// How corners are drawn: chamfered or rounded.
    var cornerStyle: CornerStyle { CornerStyle(token: name("shape.corner")) }

    /// A corner size in the style in effect: the cut of a chamfer, or the radius of a rounded corner.
    func corner(_ size: CornerSize) -> CGFloat { length(size.token) }

    /// A corner size of `style`, in effect or not: what Settings edits.
    func corner(_ size: CornerSize, of style: CornerStyle) -> CGFloat { length(size.token(in: style)) }
    var borderWidth: CGFloat { length("border.width") }
    var markerWidth: CGFloat { length("marker.width") }
    var gridStep: CGFloat { length("grid.step") }
    var gridLineWidth: CGFloat { length("grid.line-width") }

    // MARK: Controls

    var control: Control {
        Control(
            paddingH: length("control.padding.horizontal"), paddingV: length("control.padding.vertical"),
            tracking: length("control.tracking"), iconSize: length("control.icon.size"),
            iconGlyph: length("control.icon.glyph"), iconWeight: weight("control.icon.weight"),
            pressed: number("control.pressed.opacity"), disabled: number("control.disabled.opacity"))
    }

    // MARK: Lookup

    /// A palette color that adapts: the light palette's value in a light context, the dark palette's in a dark one. The
    /// window is forced to the chosen palette's appearance, so this is the chosen palette's color; adapting lets UIKit
    /// and AppKit controls that took the color once (a menu picker's label, a tint) redraw when light and dark switch.
    /// A token the host didn't send is a mismatch between this app and the daemon: magenta (a color) or zero, so it
    /// shows instead of failing. Components read their own tokens by key (`row.selected.background`).
    func color(_ key: String) -> Color {
        colors.color(key)
    }

    /// The same color as AppKit's or UIKit's, adapting the same way: what a native text view draws with.
    func platformColor(_ key: String) -> PlatformColor {
        colors.platform(key)
    }

    /// Every color of a resolved theme's two palettes, each built once as an adapting color (`color(_:)`): the same
    /// `Color` value every time, so views comparing their inputs see no change. A key outside the palettes is built
    /// when asked, and isn't kept.
    private final class Colors: @unchecked Sendable {
        private let built: [String: (color: Color, platform: PlatformColor)]
        private let resolved: ResolvedTheme

        init(_ resolved: ResolvedTheme) {
            self.resolved = resolved
            let keys = Set(resolved.light.colors.keys).union(resolved.dark.colors.keys)
            built = Dictionary(
                uniqueKeysWithValues: keys.map { key in
                    let platform = Self.adapting(resolved, key)
                    return (key, (Self.color(platform), platform))
                })
        }

        func color(_ key: String) -> Color {
            built[key]?.color ?? Self.color(Self.adapting(resolved, key))
        }

        func platform(_ key: String) -> PlatformColor {
            built[key]?.platform ?? Self.adapting(resolved, key)
        }

        private static func color(_ platform: PlatformColor) -> Color {
            #if os(macOS)
                Color(nsColor: platform)
            #else
                Color(uiColor: platform)
            #endif
        }

        private static func adapting(_ resolved: ResolvedTheme, _ key: String) -> PlatformColor {
            let light = rgba(resolved.light, key)
            let dark = rgba(resolved.dark, key)
            #if os(macOS)
                return NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                }
            #else
                return UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light }
            #endif
        }

        #if os(macOS)
            private static func rgba(_ palette: ResolvedPalette, _ key: String) -> NSColor {
                guard let hex = palette.colors[key], let c = ThemeColor(hex: hex) else { return .systemPink }
                return NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
            }
        #else
            private static func rgba(_ palette: ResolvedPalette, _ key: String) -> UIColor {
                guard let hex = palette.colors[key], let c = ThemeColor(hex: hex) else { return .systemPink }
                return UIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
            }
        #endif
    }

    /// A color of this theme's palette, fixed: for what a native text view draws itself (`DecoratedFragment`), which
    /// has no appearance to adapt to. The window shows this palette, and a palette change rebuilds what used it.
    func resolvedColor(_ key: String) -> CGColor {
        guard let hex = palette.colors[key], let c = ThemeColor(hex: hex) else {
            return CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        }
        return CGColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
    }

    func number(_ key: String) -> Double {
        if case .number(let value)? = resolved.tokens[key] { return value }
        return 0
    }

    func length(_ key: String) -> CGFloat { CGFloat(number(key)) }

    private func name(_ key: String) -> String? {
        if case .name(let name)? = resolved.tokens[key] { return name }
        return nil
    }

    private func weight(_ key: String) -> Font.Weight {
        switch name(key) {
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        default: return .regular
        }
    }
}

/// A role's colors: `fg` on regular surfaces, `fill` behind a filled element, `onFill` on that fill.
struct RoleColors {
    let fg, fill, onFill: Color
}

struct Spacing: Equatable {
    let xs, s, m, l, xl, xxl: CGFloat
}

struct Control: Equatable {
    let paddingH, paddingV, tracking, iconSize, iconGlyph: CGFloat
    let iconWeight: Font.Weight
    /// Opacities.
    let pressed, disabled: Double
}

extension Theme {
    /// The built-in look before the host has ever sent a theme.
    static var builtIn: ResolvedTheme { ResolvedTheme.builtIn }
}

extension EnvironmentValues {
    @Entry var theme = Theme(Theme.builtIn, appearance: .dark)
}

extension SessionStatus {
    /// How the apps name the status.
    var label: String {
        switch self {
        case .needsInput: "Needs input"
        case .working: "Working"
        case .idle: "Idle"
        case .stopping: "Stopping"
        }
    }
}

extension SessionState {
    /// How the apps name the state: a live session's status, else the state.
    var label: String {
        switch self {
        case .live(let live): live.status.label
        case .creating(.first, let step): step.status
        case .creating(.resume, _): "Resuming"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }
}

extension SessionState {
    /// Which screen a session that isn't live shows: a first run's (its prompt box), a resume's, or a stopped one's.
    var screen: String {
        switch self {
        case .creating(.first, _), .failed(.first, _, _, _): "first"
        case .creating(.resume, _), .failed(.resume, _, _, _): "resume"
        case .stopped: "stopped"
        case .live: "live"
        }
    }
}

// MARK: Typography

/// A font the user chose: the system's, or an installed (or, on the phone, imported) family. A client preference: set
/// through the host (its config.client.toml, per device section) or on this device only.
public enum FontChoice: Hashable, Sendable, RawRepresentable {
    case system
    case family(String)

    /// A preference value: a family name, or nil for the system font.
    init(preference: String?) {
        self = preference.map(FontChoice.family) ?? .system
    }

    /// As a preference value.
    var preference: String? {
        switch self {
        case .system: nil
        case .family(let name): name
        }
    }

    public init?(rawValue: String) {
        if rawValue == "system" {
            self = .system
        } else if rawValue.hasPrefix("family:"), rawValue.count > "family:".count {
            self = .family(String(rawValue.dropFirst("family:".count)))
        } else {
            return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .system: "system"
        case .family(let name): "family:\(name)"
        }
    }
}

/// The sizes the UI draws text at, each tied to a Dynamic Type style so it scales with the system setting: the text
/// styles every screen shares, small uppercase labels (`label`, also a role), and the roles: a kind of text on one
/// screen with its own token, so it can change alone. A role's other texts (a box's values, a message's headings) are a
/// fixed ratio of its token, the proportion they had to it, so one setting moves them together.
enum TextSize: Hashable, CaseIterable {
    case headline, body, callout, footnote, caption, label
    /// A session's name on its card in the session list.
    case sessionCardTitle
    /// The context panel's boxes.
    case contextBox(ContextBox)
    /// A message's text in the conversation.
    case message(Message)
    /// Code in the conversation.
    case conversationCode(ConversationCode)

    enum ContextBox: Hashable, CaseIterable {
        /// Row and meter labels.
        case text
        /// Values and details beside them: a meter's value, a row's detail, counts.
        case value
        /// Large figures: the Diff box's totals, the Context box's stats.
        case figure
        /// Small notes: a stat's name, a tag.
        case note
    }

    enum Message: Hashable, CaseIterable {
        /// Paragraphs, lists, quotes, inline code.
        case text
        /// Headings of level 1 and 2.
        case heading
        /// Smaller headings and tables.
        case subheading
    }

    enum ConversationCode: Hashable, CaseIterable {
        /// Code blocks and diffs.
        case text
        /// A tool call's input and output.
        case output
    }

    static let allCases: [TextSize] =
        [.headline, .body, .callout, .footnote, .caption, .label, .sessionCardTitle]
        + ContextBox.allCases.map(TextSize.contextBox) + Message.allCases.map(TextSize.message)
        + ConversationCode.allCases.map(TextSize.conversationCode)

    /// The theme token it's sized from.
    var token: String {
        switch self {
        case .headline: "font.headline.size"
        case .body: "font.body.size"
        case .callout: "font.callout.size"
        case .footnote: "font.footnote.size"
        case .caption: "font.caption.size"
        case .label: "font.label.size"
        case .sessionCardTitle: "session-list.card.title.size"
        case .contextBox: "context-panel.box.text.size"
        case .message: "conversation.message.text.size"
        case .conversationCode: "conversation.code.text.size"
        }
    }

    /// Its points from its token's: the token's own for a style and a role's main text; for a role's other texts, a
    /// share of it rounded to a whole point, so they stay whole whatever the role is set to. Each share gives the size
    /// they had at the role's iOS default (a box's values 12 where its text is 15) and the nearest whole size at the
    /// Mac's, a point smaller (values 12 where the text is 14).
    func points(token: CGFloat) -> CGFloat {
        let share: CGFloat
        switch self {
        case .headline, .body, .callout, .footnote, .caption, .label, .sessionCardTitle, .contextBox(.text),
            .message(.text), .conversationCode(.text):
            return token
        case .contextBox(.value): share = 0.825
        case .contextBox(.figure): share = 16 / 15
        case .contextBox(.note): share = 13 / 15
        case .message(.heading): share = 17 / 16
        case .message(.subheading): share = 15 / 16
        case .conversationCode(.output): share = 12 / 13
        }
        return (token * share).rounded()
    }

    var style: Font.TextStyle {
        switch self {
        case .headline, .message(.heading): .headline
        case .body, .sessionCardTitle, .message(.text), .contextBox(.figure): .body
        case .callout, .contextBox(.text), .message(.subheading): .callout
        case .footnote, .contextBox(.note), .conversationCode(.text): .footnote
        case .caption, .contextBox(.value), .conversationCode(.output): .caption
        case .label: .caption2
        }
    }

    #if os(iOS)
        var uiStyle: UIFont.TextStyle {
            switch self {
            case .headline, .message(.heading): .headline
            case .body, .sessionCardTitle, .message(.text), .contextBox(.figure): .body
            case .callout, .contextBox(.text), .message(.subheading): .callout
            case .footnote, .contextBox(.note), .conversationCode(.text): .footnote
            case .caption, .contextBox(.value), .conversationCode(.output): .caption1
            case .label: .caption2
            }
        }
    #endif
}

#if os(macOS)
    typealias PlatformColor = NSColor
    typealias PlatformFont = NSFont
#else
    typealias PlatformColor = UIColor
    typealias PlatformFont = UIFont
#endif

/// The two font voices: `text` for content and titles, `code` for data, labels, and tool output. Each is the theme's
/// families in order of preference (`system`, `system-mono`: the device's own); the first this device has wins.
struct Typography: Equatable {
    var text: [String]
    var code: [String]
    var sizes: [TextSize: CGFloat]

    /// A resolved theme's: its two families and each size's points, from its token's.
    init(_ resolved: ResolvedTheme) {
        func families(_ key: String) -> [String] {
            if case .families(let families)? = resolved.tokens[key] { return families }
            return []
        }
        text = families("font.body.family")
        code = families("font.mono.family")
        sizes = TextSize.allCases.reduce(into: [:]) { sizes, size in
            if case .number(let token)? = resolved.tokens[size.token] {
                sizes[size] = size.points(token: CGFloat(token))
            }
        }
    }

    /// A size's points: for what's sized beside text (an icon, a mark), as a share of that text's.
    func points(_ size: TextSize) -> CGFloat { sizes[size] ?? 0 }

    func content(_ size: TextSize = .body) -> Font { font(text, size, design: .default) }
    func data(_ size: TextSize = .footnote) -> Font { font(code, size, design: .monospaced) }

    /// The same fonts as AppKit's or UIKit's, for a native text view: a family scales with Dynamic Type on iOS, as
    /// `content` and `data` do.
    func platformContent(_ size: TextSize = .body) -> PlatformFont { platformFont(text, size, monospaced: false) }
    func platformData(_ size: TextSize = .footnote) -> PlatformFont { platformFont(code, size, monospaced: true) }

    /// The code voice's face, as a drawing in the theme's type (a Mermaid diagram) takes it at its own sizes: the first
    /// of its families this device has, as `platformData` resolves them.
    var codeFace: DiagramFonts.Face {
        for family in code {
            switch family {
            case "system": return .system
            case "system-mono": return .systemMono
            default: if FontLibrary.has(family) { return .family(family) }
            }
        }
        return .systemMono
    }

    private func platformFont(_ families: [String], _ size: TextSize, monospaced: Bool) -> PlatformFont {
        let points = sizes[size] ?? 0
        for family in families {
            switch family {
            case "system": return .systemFont(ofSize: points)
            case "system-mono": return .monospacedSystemFont(ofSize: points, weight: .regular)
            default:
                guard FontLibrary.has(family) else { continue }
                #if os(macOS)
                    if let font = NSFontManager.shared.font(
                        withFamily: family, traits: [], weight: 5, size: points)
                    {
                        return font
                    }
                #else
                    let descriptor = UIFontDescriptor(fontAttributes: [.family: family])
                    return UIFontMetrics(forTextStyle: size.uiStyle).scaledFont(
                        for: UIFont(descriptor: descriptor, size: points))
                #endif
            }
        }
        return monospaced ? .monospacedSystemFont(ofSize: points, weight: .regular) : .systemFont(ofSize: points)
    }

    private func font(_ families: [String], _ size: TextSize, design: Font.Design) -> Font {
        let points = sizes[size] ?? 0
        for family in families {
            switch family {
            case "system": return .system(size: points, design: .default)
            case "system-mono": return .system(size: points, design: .monospaced)
            default:
                if FontLibrary.has(family) { return .custom(family, size: points, relativeTo: size.style) }
            }
        }
        return .system(size: points, design: design)
    }
}

extension EnvironmentValues {
    /// The theme's type; a shortcut for `theme.typography`, set with it.
    @Entry var typography = Theme(Theme.builtIn, appearance: .dark).typography
}

/// Forces the window to the palette's appearance, so the system's own controls match it. Always forced, never `nil`: a
/// forced scheme isn't reliably cleared (the Mac keeps the last one), so following the system means choosing the
/// palette from `SystemAppearance`, never from the window's scheme. The Mac sets the window's scheme; iOS sets its windows' style directly (`SystemAppearance.force`), since SwiftUI's scheme there reaches the
/// window scene, whose traits must stay the system's.
private struct ForcedAppearance: ViewModifier {
    let appearance: PitonKit.Appearance

    func body(content: Content) -> some View {
        #if os(macOS)
            content.preferredColorScheme(appearance == .light ? .light : .dark)
        #else
            content
                // The window style is outside SwiftUI: the environment follows it once set.
                .onChange(of: appearance, initial: true) { _, appearance in
                    SystemAppearance.shared.force(appearance)
                }
        #endif
    }
}

/// Applies the theme to a whole scene: the host's resolved theme (or this device's cached one), with the palette for
/// the system's appearance, this device's own font choices over the theme's, and the system controls drawn to match.
/// Settings forms keep the system's type; conversation views opt into the reading type with `readingType()`.
struct PitonTheme: ViewModifier {
    let resolved: ResolvedTheme?
    @State private var fonts = FontPreferences()
    /// The system's appearance, not this window's: the window is forced to the palette's (below).
    @State private var system = SystemAppearance.shared

    func body(content: Content) -> some View {
        let theme = Theme(withDeviceFonts(resolved ?? Theme.builtIn), appearance: system.appearance)
        content
            .environment(\.theme, theme)
            .environment(\.typography, theme.typography)
            .tint(theme.accent.fg)
            .modifier(ForcedAppearance(appearance: theme.palette.appearance))
    }

    /// A font this device keeps for itself replaces the theme's family; the host's choices already did on the host.
    private func withDeviceFonts(_ resolved: ResolvedTheme) -> ResolvedTheme {
        var tokens = resolved.tokens
        for (preference, key) in [(ClientPreference.textFont, "font.body.family"), (.codeFont, "font.mono.family")] {
            if case .thisDevice(let family) = fonts.source(preference) {
                tokens[key] = .families([family ?? (preference == .codeFont ? "system-mono" : "system")])
            }
        }
        return ResolvedTheme(
            theme: resolved.theme, name: resolved.name, mode: resolved.mode, tokens: tokens, light: resolved.light,
            dark: resolved.dark)
    }
}

struct ReadingType: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .font(theme.typography.content())
            .lineSpacing(theme.lineSpacing)
    }
}

extension View {
    /// Piton's theme for a scene's root view: `resolved` is the host's theme for this device (`Store.theme`), nil
    /// before there's a connection (the built-in look).
    public func pitonTheme(_ resolved: ResolvedTheme?) -> some View { modifier(PitonTheme(resolved: resolved)) }

    /// The user's text font and roomier line spacing, for the session list and conversations.
    func readingType() -> some View { modifier(ReadingType()) }

    /// The Mac's window toolbar in the canvas color, so the window reads as one surface. Apply to each column's root
    /// view. Nothing on iOS: its bar is already transparent over the grid, and forcing a bar background there hid the
    /// large navigation title.
    func canvasBars() -> some View { modifier(CanvasBars()) }

    /// A Form or List on the theme's canvas instead of the system's grouped background (black on iOS in dark). Its rows
    /// keep theirs: `PitonForm` and `PitonList` set both, and are what views use.
    func themedForm() -> some View { modifier(ThemedForm()) }
}

private struct ThemedForm: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(theme.base.ignoresSafeArea())
    }
}

private struct CanvasBars: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        #if os(macOS)
            content
                .toolbarBackground(theme.base, for: .windowToolbar)
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        #else
            content
        #endif
    }
}

// MARK: Pieces

/// A small uppercase, letter-spaced label in the code font: `AGENT`, `TOOL CALL`. Tertiary text unless `color` says.
struct SectionLabel: View {
    let text: String
    var color: Color?
    @Environment(\.theme) private var theme

    init(_ text: String, color: Color? = nil) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text.uppercased())
            .font(theme.typography.data(.label))
            .tracking(theme.labelTracking)
            .foregroundStyle(color ?? theme.dim)
            .lineLimit(1)
    }
}

/// The canvas behind every screen, with a faint grid.
struct GridBackground: View {
    @Environment(\.theme) private var theme

    var body: some View {
        let step = theme.gridStep
        let grid = theme.grid
        let width = theme.gridLineWidth
        Canvas { context, size in
            guard step > 0 else { return }
            var path = Path()
            for x in stride(from: 0, through: size.width, by: step) {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: 0, through: size.height, by: step) {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(path, with: .color(grid), lineWidth: width)
        }
        .background(theme.base)
        .ignoresSafeArea()
    }
}

/// A dashed hairline between turns.
struct DashedRule: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Line()
            .stroke(theme.hairline, style: StrokeStyle(lineWidth: theme.borderWidth, dash: [3, 4]))
            .frame(height: theme.borderWidth)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            return path
        }
    }
}
