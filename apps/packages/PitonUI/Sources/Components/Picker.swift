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

/// An open picker's menu, as the window draws it (`ActionHandler.menu`, `.windowMenu`): the same `PitonMenuList` the
/// selector's ⌘K opens, over everything, anchored to the control that opened it (`anchor`, in the window's space): above
/// it (a prompt box's controls, at the window's bottom) or below it (a sidebar project header's `…`); or centered
/// over the window when a key opened it.
@MainActor
struct WindowMenu: Identifiable {
    /// Which side of its control a menu opens on.
    enum Side {
        case above, below
    }

    let id = UUID()
    let anchor: CGRect?
    var side: Side = .above
    let content: AnyView
}

/// The symbol a picker's control leads with: a system symbol, or the agent's robot (`RobotMark`).
enum PickerIcon {
    case symbol(String)
    case robot
}

/// Choose one of several values from a control showing the chosen one: Piton's picker. Its options open in a
/// `PitonMenuList` over everything (`WindowMenu`), the one the selector's ⌘K opens: searchable when long, ↑↓ and ↩, Esc
/// closes. `label` is what the control shows (the chosen option's title, or a default's), with an optional leading
/// symbol; `open` runs when it opens, to load the options. `opening` changes when a key asks to open it (the picker's
/// keymap action). Disabled (`.disabled(true)`), it shows its value and doesn't open.
struct PitonPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: PickerOptions<Value>
    let label: String
    var icon: PickerIcon?
    var role: Role?
    var title: String?
    var open: () -> Void = {}
    /// A key's request to open it: each new value opens it.
    var opening: Int = 0
    @State private var frame: CGRect = .zero
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(ActionHandler.self) private var actions

    init(
        selection: Binding<Value>, options: PickerOptions<Value>, label: String, icon: PickerIcon? = nil,
        role: Role? = nil, title: String? = nil, opening: Int = 0, open: @escaping () -> Void = {}
    ) {
        _selection = selection
        self.options = options
        self.label = label
        self.icon = icon
        self.role = role
        self.title = title
        self.opening = opening
        self.open = open
    }

    /// A picker over fixed options, showing the chosen one's title.
    init(selection: Binding<Value>, options: [(Value, String)], icon: PickerIcon? = nil, role: Role? = nil) {
        let given = options.map { PickerOption(value: $0.0, title: $0.1) }
        self.init(
            selection: selection, options: .given(given),
            label: given.first { $0.value == selection.wrappedValue }?.title ?? "", icon: icon, role: role)
    }

    var body: some View {
        Button {
            show(anchored: true)
        } label: {
            HStack(spacing: theme.space.xs) {
                // The symbol under its label, muted as the chevron is: the label is what's read.
                switch icon {
                case .symbol(let name)?: Image(systemName: name).opacity(0.7)
                case .robot?: RobotMark(size: theme.length("font.footnote.size")).opacity(0.7)
                case nil: EmptyView()
                }
                Text(label)
                if isEnabled {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: theme.length("font.caption.size") * 0.8, weight: .semibold))
                        .opacity(0.7)
                }
            }
        }
        .buttonStyle(PromptControl(role: role))
        .help(title ?? label)
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .global)
        } action: {
            frame = $0
        }
        // The menu follows the options as they load.
        .onChange(of: optionsID) { if isShown { show(anchored: shownAnchored) } }
        .onChange(of: opening) { if isEnabled { show(anchored: false) } }
    }

    @State private var shownID: UUID?
    @State private var shownAnchored = true

    private var isShown: Bool { shownID != nil && actions.menu?.id == shownID }

    /// What the options are now, to follow a load.
    private var optionsID: String {
        switch options {
        case .given(let options): options.map(\.id).joined(separator: "\u{1}")
        case .loading: "loading"
        case .failed(let message): "failed:" + message
        }
    }

    private func show(anchored: Bool) {
        if !isShown { open() }
        let menu = WindowMenu(anchor: anchored ? frame : nil, content: AnyView(list))
        shownID = menu.id
        shownAnchored = anchored
        actions.menu = menu
    }

    private func close() {
        if isShown { actions.menu = nil }
        shownID = nil
    }

    @ViewBuilder private var list: some View {
        switch options {
        case .given(let options):
            PitonMenuList(
                entries: options.map { option in
                    MenuEntry(
                        id: option.id, title: option.title, subtitle: option.subtitle,
                        chosen: option.value == selection, run: { selection = option.value })
                },
                title: title, close: { close() })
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

/// The open menu over the window: above its control's frame (`anchor`), its leading edges lined up, or centered.
private struct WindowMenuLayer: View {
    let menu: WindowMenu
    /// The window's frame, in the same space as the anchor.
    let window: CGRect
    let close: () -> Void
    @State private var size: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
            menu.content
                .fixedSize()
                .onGeometryChange(for: CGSize.self) {
                    $0.size
                } action: {
                    size = $0
                }
                .offset(x: origin.x, y: origin.y)
        }
        .frame(width: window.width, height: window.height, alignment: .topLeading)
    }

    /// Where the menu's top-leading corner goes, in the window.
    private var origin: CGPoint {
        guard let anchor = menu.anchor else {
            return CGPoint(x: (window.width - size.width) / 2, y: (window.height - size.height) / 2)
        }
        // Beside the control with a small gap, kept inside the window.
        let x = min(max(anchor.minX - window.minX, 8), max(window.width - size.width - 8, 8))
        let y: CGFloat =
            switch menu.side {
            case .above: max(anchor.minY - window.minY - size.height - 6, 8)
            case .below: min(anchor.maxY - window.minY + 6, max(window.height - size.height - 8, 8))
            }
        return CGPoint(x: x, y: y)
    }
}

extension View {
    /// Draws the window's open menu over this view (the window's root): above the control that opened it, or centered
    /// when a key did. A click outside closes it; so do Esc and ⌘W (the modal stack).
    func windowMenu(_ menu: WindowMenu?, close: @escaping () -> Void) -> some View {
        overlay {
            if let menu {
                GeometryReader { window in
                    WindowMenuLayer(
                        menu: menu, window: window.frame(in: .global), close: close)
                }
                .id(menu.id)
            }
        }
        .modalDismissal(isPresented: menu != nil, close: close)
    }
}
