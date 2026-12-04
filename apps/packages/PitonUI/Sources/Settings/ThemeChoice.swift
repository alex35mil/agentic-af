import PitonKit
import SwiftUI

/// The theme part of Settings > Appearance: light, dark, or the system's; the theme; and its palette for each
/// appearance. Each choice is the host's (`config.client.toml`, `[appearance]`), written to the device section that's
/// in effect here (every device when none is yet), so it changes what this device draws without hiding another
/// device's own choice. Choosing the theme's default palette removes the choice.
struct ThemeChoice: View {
    let store: Store
    @Environment(\.theme) private var theme

    var body: some View {
        Section {
            Picker("Appearance", selection: mode) {
                Text("System").tag(AppearanceMode.system)
                Text("Light").tag(AppearanceMode.light)
                Text("Dark").tag(AppearanceMode.dark)
            }
            Picker("Theme", selection: themeID) {
                ForEach(themes) { theme in
                    Text(theme.name).tag(theme.id)
                }
            }
            palettePicker(.dark, title: "Dark Palette")
            palettePicker(.light, title: "Light Palette")
            if let error = store.daemon?.theme.error {
                Text(error).font(.caption).foregroundStyle(theme.danger.fg)
            }
            if let contrast = store.daemon?.theme.contrast, !contrast.isEmpty {
                PitonBanner(
                    "Some colors may be hard to read: " + contrast.joined(separator: "; "), role: .warning,
                    systemImage: "eye.trianglebadge.exclamationmark")
            }
        } header: {
            Text("Theme")
        } footer: {
            Text("Themes are files in the host's ~/.config/piton/themes/. Light and dark change only the colors.")
        }
        .disabled(store.daemon == nil)
        Section {
            LabeledContent("Corners") {
                PitonSegmented(
                    selection: cornerStyle,
                    options: [(nil, "Theme's Default"), ("chamfer", "Chamfered"), ("round", "Rounded")])
            }
            cornerSize(.s, title: "Controls", detail: "Buttons, fields, the composer.")
            cornerSize(.m, title: "Overlays", detail: "The command palette.")
            cornerSize(.l, title: "Panels", detail: "Cards, messages, tool calls.")
        } header: {
            Text("Shape")
        } footer: {
            Text(
                "Over any theme. Each style has its own sizes: the cut of a chamfer, or the radius of a rounded corner, in points. These are the \(styleName) sizes."
            )
        }
        .disabled(store.daemon == nil)
    }

    /// A corner size of the style in effect: the theme's until set; the stepper starts from the size the theme gives.
    /// Switching style shows the other style's sizes.
    @ViewBuilder
    private func cornerSize(_ size: CornerSize, title: String, detail: String) -> some View {
        let style = theme.cornerStyle
        let key = sizeKey(size, style)
        LabeledContent {
            HStack(spacing: theme.space.s) {
                if integer(key) != nil {
                    Button("Use the theme's size", systemImage: "arrow.counterclockwise") { write(key, .null) }
                        .buttonStyle(PitonButton(.icon, role: .quiet, size: .s))
                        .help("Use the theme's size")
                }
                PitonStepper(title, value: sizeBinding(size, style), in: 0...24, unit: "pt")
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }

    /// The style in effect, as the footer names it.
    private var styleName: String {
        switch theme.cornerStyle {
        case .chamfer: "chamfered"
        case .round: "rounded"
        }
    }

    private var cornerStyle: Binding<String?> {
        let key = "appearance.tokens.\"shape.corner\""
        return Binding(
            get: { string(key) },
            set: { write(key, $0.map(JSON.string) ?? .null) })
    }

    /// The every-theme override of `size` in `style`: `appearance.tokens."corner.round.m"`.
    private func sizeKey(_ size: CornerSize, _ style: CornerStyle) -> String {
        "appearance.tokens.\"\(size.token(in: style))\""
    }

    /// The override, or the size the theme gives now, for the stepper to start from.
    private func sizeBinding(_ size: CornerSize, _ style: CornerStyle) -> Binding<Int> {
        let key = sizeKey(size, style)
        return Binding(
            get: { integer(key) ?? Int(theme.corner(size, of: style).rounded()) },
            set: { write(key, .integer(Int64($0))) })
    }

    private var themes: [ThemeSummary] { store.daemon?.theme.themes ?? [] }

    private var selected: ThemeSummary? {
        let id = string("appearance.theme") ?? "piton"
        return themes.first { $0.id == id }
    }

    /// The palette picker for `appearance`, shown when the theme has palettes for it, or one is chosen.
    @ViewBuilder
    private func palettePicker(_ appearance: PitonKit.Appearance, title: String) -> some View {
        let options = selected?.palettes.filter { $0.appearance == appearance } ?? []
        if !options.isEmpty {
            Picker(title, selection: palette(appearance)) {
                Text("Theme's Default").tag(String?.none)
                ForEach(options) { palette in
                    Text(palette.name).tag(String?.some(palette.id))
                }
            }
        }
    }

    // MARK: Bindings

    private var mode: Binding<AppearanceMode> {
        Binding(
            get: { string("appearance.mode").flatMap(AppearanceMode.init(rawValue:)) ?? .system },
            set: { write("appearance.mode", $0 == .system ? .null : .string($0.rawValue)) })
    }

    /// Changing the theme also drops the palette choices: they name the old theme's palettes.
    private var themeID: Binding<String> {
        Binding(
            get: { selected?.id ?? "piton" },
            set: { id in
                Task {
                    for key in ["appearance.light_palette", "appearance.dark_palette"] where string(key) != nil {
                        _ = await set(key, .null)
                    }
                    _ = await set("appearance.theme", id == "piton" ? .null : .string(id))
                }
            })
    }

    private func palette(_ appearance: PitonKit.Appearance) -> Binding<String?> {
        let key = paletteKey(appearance)
        return Binding(
            get: { string(key) },
            set: { write(key, $0.map(JSON.string) ?? .null) })
    }

    private func paletteKey(_ appearance: PitonKit.Appearance) -> String {
        switch appearance {
        case .light: "appearance.light_palette"
        case .dark: "appearance.dark_palette"
        }
    }

    // MARK: The host's settings

    private func string(_ key: String) -> String? {
        if case .string(let value)? = store.daemon?.setting(.client, key)?.value { return value }
        return nil
    }

    private func integer(_ key: String) -> Int? {
        switch store.daemon?.setting(.client, key)?.value {
        case .integer(let value)?: Int(value)
        case .number(let value)?: Int(value.rounded())
        case .string?, .bool?, .array?, .object?, .null?, nil: nil
        }
    }

    /// The section in effect on this device, or every device when none is.
    private func section(_ key: String) -> DeviceSection {
        switch store.daemon?.setting(.client, key)?.location {
        case .devices(_, let section): section ?? .default
        case .file, nil: .default
        }
    }

    private func write(_ key: String, _ value: JSON) {
        Task { _ = await set(key, value) }
    }

    private func set(_ key: String, _ value: JSON) async -> Bool {
        await store.setSetting(.client, key, to: value, target: .section(section(key)))
    }
}
