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

    init(_ resolved: ResolvedTheme, appearance: PitonKit.Appearance) {
        self.resolved = resolved
        palette = resolved.palette(for: appearance)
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

    func notice(_ level: NoticeLevel) -> Color {
        switch level {
        case .info: info.fg
        case .warning: warning.fg
        case .error: danger.fg
        }
    }

    // MARK: Type

    var typography: Typography {
        Typography(
            text: families("font.body.family"), code: families("font.mono.family"),
            sizes: TextSize.allCases.reduce(into: [:]) { sizes, size in sizes[size] = length(size.token) })
    }

    /// Extra space between wrapped lines in the session list and conversations.
    var lineSpacing: CGFloat { length("font.line-spacing") }
    var labelTracking: CGFloat { length("font.label.tracking") }

    // MARK: Spacing and shape

    var space: Spacing {
        Spacing(
            xs: length("space.xs"), s: length("space.s"), m: length("space.m"), l: length("space.l"),
            xl: length("space.xl"), xxl: length("space.xxl"))
    }

    var cut: Cuts { Cuts(s: length("cut.s"), m: length("cut.m"), l: length("cut.l")) }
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
    /// shows instead of failing.
    private func color(_ key: String) -> Color {
        let light = Self.rgba(resolved.light, key)
        let dark = Self.rgba(resolved.dark, key)
        #if os(macOS)
            return Color(
                nsColor: NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                })
        #else
            return Color(uiColor: UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light })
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

    private func number(_ key: String) -> Double {
        if case .number(let value)? = resolved.tokens[key] { return value }
        return 0
    }

    private func length(_ key: String) -> CGFloat { CGFloat(number(key)) }

    private func families(_ key: String) -> [String] {
        if case .families(let families)? = resolved.tokens[key] { return families }
        return []
    }

    private func weight(_ key: String) -> Font.Weight {
        guard case .weight(let name)? = resolved.tokens[key] else { return .regular }
        switch name {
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

/// Chamfer sizes: a control's, an overlay's, a panel's.
struct Cuts: Equatable {
    let s, m, l: CGFloat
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
        case .creating(.first, let step): step.progress
        case .creating(.resume, _): "Resuming"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }
}

extension SessionStep {
    /// What the step is doing, for the list and the steps view.
    var progress: String {
        switch self {
        case .title: "Naming"
        case .worker: "Creating the worker"
        case .launch: "Starting pi"
        case .prompt: "Sending"
        }
    }

    var name: String {
        switch self {
        case .title: "Title"
        case .worker: "Create the worker"
        case .launch: "Start pi"
        case .prompt: "Send the prompt"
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

/// The sizes the UI uses, each a theme token tied to a Dynamic Type style so it scales with the system setting.
enum TextSize: CaseIterable {
    case headline, body, callout, footnote, caption, label

    var token: String {
        switch self {
        case .headline: "font.headline.size"
        case .body: "font.body.size"
        case .callout: "font.callout.size"
        case .footnote: "font.footnote.size"
        case .caption: "font.caption.size"
        case .label: "font.label.size"
        }
    }

    var style: Font.TextStyle {
        switch self {
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption
        case .label: .caption2
        }
    }
}

/// The two font voices: `text` for content and titles, `code` for data, labels, and tool output. Each is the theme's
/// families in order of preference (`system`, `system-mono`: the device's own); the first this device has wins.
struct Typography: Equatable {
    var text: [String]
    var code: [String]
    var sizes: [TextSize: CGFloat]

    func content(_ size: TextSize = .body) -> Font { font(text, size, design: .default) }
    func data(_ size: TextSize = .footnote) -> Font { font(code, size, design: .monospaced) }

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

    /// A panel: fill (the panel color unless given), hairline border (unless given), chamfered corners, and an
    /// optional marker on the leading edge.
    func panel(border: Color? = nil, fill: Color? = nil, marker: Color? = nil) -> some View {
        modifier(Panel(border: border, fill: fill, marker: marker))
    }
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

private struct Panel: ViewModifier {
    let border: Color?
    let fill: Color?
    let marker: Color?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .padding(theme.space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ChamferedRectangle(cut: theme.cut.l).fill(fill ?? theme.raised))
            .overlay(
                ChamferedRectangle(cut: theme.cut.l).stroke(border ?? theme.hairline, lineWidth: theme.borderWidth)
            )
            .overlay(alignment: .leading) {
                if let marker {
                    Rectangle().fill(marker).frame(width: theme.markerWidth, height: theme.space.l)
                }
            }
    }
}

// MARK: Shapes and pieces

/// A rectangle with its top-trailing and bottom-leading corners cut at 45°.
struct ChamferedRectangle: Shape {
    var cut: CGFloat

    func path(in rect: CGRect) -> Path {
        let c = min(cut, rect.width / 2, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - c, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + c))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + c, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - c))
        path.closeSubpath()
        return path
    }
}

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

/// What a button is colored with: a role (its `fg` outlined, its `fill` and `on-fill` when prominent), or the quiet
/// secondary text color for a button that only dismisses.
enum ButtonTone {
    case accent, success, info, warning, danger
    case quiet

    func colors(_ theme: Theme) -> RoleColors {
        switch self {
        case .accent: theme.accent
        case .success: theme.success
        case .info: theme.info
        case .warning: theme.warning
        case .danger: theme.danger
        case .quiet: RoleColors(fg: theme.secondary, fill: theme.secondary, onFill: theme.base)
        }
    }
}

/// Outlined, chamfered buttons in the tone's color; `prominent` fills with it.
struct OutlineButtonStyle: ButtonStyle {
    var prominent = false
    var tone: ButtonTone = .accent
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let colors = tone.colors(theme)
        let control = theme.control
        configuration.label
            .font(theme.typography.data(.caption))
            .tracking(control.tracking)
            .textCase(.uppercase)
            .foregroundStyle(prominent ? colors.onFill : colors.fg)
            .padding(.horizontal, control.paddingH)
            .padding(.vertical, control.paddingV)
            .background(ChamferedRectangle(cut: theme.cut.s).fill(prominent ? colors.fill : theme.raised))
            .overlay(
                ChamferedRectangle(cut: theme.cut.s).stroke(
                    colors.fg.opacity(prominent ? 0 : 0.7), lineWidth: theme.borderWidth)
            )
            .opacity(isEnabled ? (configuration.isPressed ? control.pressed : 1) : control.disabled)
    }
}

/// A square icon button: hairline outline, glyph in the tone's color.
struct IconButtonStyle: ButtonStyle {
    var tone: ButtonTone = .accent
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let color = tone.colors(theme).fg
        let control = theme.control
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: control.iconGlyph, weight: control.iconWeight))
            .foregroundStyle(color)
            .frame(width: control.iconSize, height: control.iconSize)
            .background(ChamferedRectangle(cut: theme.cut.s).fill(theme.raised))
            .overlay(ChamferedRectangle(cut: theme.cut.s).stroke(color.opacity(0.6), lineWidth: theme.borderWidth))
            .opacity(isEnabled ? (configuration.isPressed ? control.pressed : 1) : control.disabled)
    }
}
