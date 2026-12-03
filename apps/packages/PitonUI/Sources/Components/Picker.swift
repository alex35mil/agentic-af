import SwiftUI

/// One value a picker offers: its title, and an optional second line (a model's `provider/id`).
struct PickerOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var subtitle: String?

    var id: String { subtitle.map { "\(title)\n\($0)" } ?? title }
}

/// Where a picker's options come from: given, or loaded when it opens (the progress line sweeps meanwhile, and a
/// failure shows in its place).
enum PickerOptions<Value: Hashable> {
    case given([PickerOption<Value>])
    case loading
    case failed(String)
}

/// Choose one of several values from a button showing the chosen one: Piton's picker, the options in a `PitonMenuList`
/// popover (searchable when it's long). `label` is what the button shows (the chosen option's title, or a default's),
/// with an optional leading symbol; `open` runs when the popover opens, to load the options. Disabled
/// (`.disabled(true)`), it shows its value and doesn't open.
struct PitonPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: PickerOptions<Value>
    let label: String
    var systemImage: String?
    var role: Role = .accent
    var title: String?
    var open: () -> Void = {}
    @State private var shown = false
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    init(
        selection: Binding<Value>, options: PickerOptions<Value>, label: String, systemImage: String? = nil,
        role: Role = .accent, title: String? = nil, open: @escaping () -> Void = {}
    ) {
        _selection = selection
        self.options = options
        self.label = label
        self.systemImage = systemImage
        self.role = role
        self.title = title
        self.open = open
    }

    /// A picker over fixed options, showing the chosen one's title.
    init(selection: Binding<Value>, options: [(Value, String)], systemImage: String? = nil, role: Role = .accent) {
        let given = options.map { PickerOption(value: $0.0, title: $0.1) }
        self.init(
            selection: selection, options: .given(given),
            label: given.first { $0.value == selection.wrappedValue }?.title ?? "", systemImage: systemImage,
            role: role)
    }

    var body: some View {
        Button {
            shown = true
            open()
        } label: {
            HStack(spacing: theme.space.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: theme.length("font.caption.size")))
                        .foregroundStyle(role.colors(theme).fg)
                }
                Text(label)
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(role.colors(theme).fg)
                    .lineLimit(1)
                if isEnabled {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: theme.length("font.caption.size") * 0.8, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                }
            }
            .padding(.horizontal, theme.space.s)
            .padding(.vertical, theme.space.xs)
            .contentShape(PitonShape(.s, in: theme))
            .opacity(isEnabled ? 1 : theme.control.disabled)
        }
        .buttonStyle(PickerButton())
        .help(title ?? label)
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            menu.presentationCompactAdaptation(.popover)
        }
    }

    @ViewBuilder private var menu: some View {
        switch options {
        case .given(let options):
            PitonMenuList(
                entries: options.map { option in
                    MenuEntry(
                        id: option.id, title: option.title, subtitle: option.subtitle,
                        systemImage: option.value == selection ? "checkmark" : nil,
                        run: { selection = option.value })
                },
                title: title, close: { shown = false })
        case .loading:
            VStack(alignment: .leading, spacing: theme.space.s) {
                if let title {
                    Text(title).font(theme.typography.content(.footnote)).foregroundStyle(theme.dim)
                }
                PitonProgressBar(active: true)
            }
            .padding(theme.space.m)
            .frame(width: 240)
            .pitonShape(.m, fill: theme.color("menu.background"))
        case .failed(let message):
            Text(message)
                .font(theme.typography.data(.caption))
                .foregroundStyle(theme.danger.fg)
                .padding(theme.space.m)
                .frame(maxWidth: 320, alignment: .leading)
                .pitonShape(.m, fill: theme.color("menu.background"))
        }
    }
}

/// The picker's button: the hover layer of a quiet control while the pointer is over it.
private struct PickerButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovered(configuration: configuration)
    }

    private struct Hovered: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.theme) private var theme
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .stateLayers(
                    hovering && isEnabled ? .read("row.hover", from: theme) : StateLayers(),
                    radius: theme.length("row.radius")
                )
                .opacity(configuration.isPressed ? theme.control.pressed : 1)
                #if os(macOS)
                    .onHover { hovering = $0 }
                #endif
        }
    }
}
