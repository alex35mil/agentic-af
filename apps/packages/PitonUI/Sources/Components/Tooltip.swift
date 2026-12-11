import SwiftUI

/// A tooltip as the window draws it (`ActionHandler.tooltip`, `.windowTooltip`): Piton's own surface, in the menus'
/// colors, below the view it explains (`anchor`, in the window's space), or above it near the window's bottom. It never
/// takes a click: the pointer and taps reach what's under it.
@MainActor
struct WindowTooltip: Identifiable {
    let id = UUID()
    let text: String
    let anchor: CGRect
}

/// What a click or a tap on a view with a tooltip does.
enum TooltipTap {
    /// Toggles the tooltip.
    case toggles
    /// A click is its container's (a widget header that switches modes): the Mac shows the tooltip on hover alone. Touch has
    /// no hover, so a tap still toggles it: the only way to read it there.
    case containerClicks
    /// A click and a tap are its container's (a link row opens): the Mac shows the tooltip on hover alone, touch never.
    case containerTaps
}

extension View {
    /// Details for a view, in a Piton tooltip: on the Mac after the pointer rests on the view briefly (much sooner than
    /// the system's) and gone when it leaves; a click, or a tap on touch, toggles it, unless `tap` gives them to the
    /// container. On touch a tooltip a tap shows hides after a few seconds. `text` nil: no tooltip.
    func pitonTooltip(_ text: String?, tap: TooltipTap = .toggles) -> some View {
        modifier(Tooltip(text: text, tap: tap))
    }
}

private struct Tooltip: ViewModifier {
    let text: String?
    let tap: TooltipTap
    @State private var frame: CGRect = .zero
    @State private var pending: Task<Void, Never>?
    @State private var shown: UUID?
    @Environment(ActionHandler.self) private var actions

    /// How long the pointer rests before the tooltip shows: long enough not to flash while crossing the panel.
    private static let delay: Duration = .milliseconds(350)
    /// How long a tap's tooltip stays on touch.
    private static let touchFor: Duration = .seconds(3)

    func body(content: Content) -> some View {
        if let text, shows {
            content
                .contentShape(Rectangle())
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    frame = $0
                }
                #if os(macOS)
                    .onHover { inside in
                        pending?.cancel()
                        guard inside else { return hide() }
                        pending = Task { @MainActor in
                            try? await Task.sleep(for: Self.delay)
                            if !Task.isCancelled { show(text) }
                        }
                    }
                #endif
                // Off where the click is the container's: its own gesture (a header's switch, a link) takes it.
                .gesture(TapGesture().onEnded { toggle(text) }, including: togglesOnTap ? .all : .subviews)
                .onDisappear {
                    pending?.cancel()
                    hide()
                }
        } else {
            content
        }
    }

    /// Whether this platform shows it at all: always on the Mac (hover takes no click); on touch unless the tap is the
    /// container's.
    private var shows: Bool {
        #if os(macOS)
            true
        #else
            switch tap {
            case .toggles, .containerClicks: true
            case .containerTaps: false
            }
        #endif
    }

    /// Whether a click, or a tap on touch, toggles it rather than reaching the container.
    private var togglesOnTap: Bool {
        switch tap {
        case .toggles: true
        case .containerTaps: false
        case .containerClicks:
            #if os(macOS)
                false
            #else
                true
            #endif
        }
    }

    /// Hides its own tooltip when it shows, else shows it now (no hover delay); on touch it hides by itself later.
    private func toggle(_ text: String) {
        pending?.cancel()
        if let shown, actions.tooltip?.id == shown { return hide() }
        show(text)
        #if !os(macOS)
            pending = Task { @MainActor in
                try? await Task.sleep(for: Self.touchFor)
                if !Task.isCancelled { hide() }
            }
        #endif
    }

    private func show(_ text: String) {
        let tooltip = WindowTooltip(text: text, anchor: frame)
        shown = tooltip.id
        actions.tooltip = tooltip
    }

    /// Only its own: another view's tooltip shown since stays.
    private func hide() {
        if let shown, actions.tooltip?.id == shown { actions.tooltip = nil }
        shown = nil
    }
}

/// The tooltip over the window, below its view (above it when there's no room), kept inside the window.
private struct WindowTooltipLayer: View {
    let tooltip: WindowTooltip
    let window: CGRect
    @State private var size: CGSize = .zero
    @Environment(\.theme) private var theme

    var body: some View {
        Text(tooltip.text)
            .font(theme.typography.data(.caption))
            .foregroundStyle(theme.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320, alignment: .leading)
            .padding(.horizontal, theme.space.s + 2)
            .padding(.vertical, theme.space.s)
            .pitonShape(.m, fill: theme.color("menu.background"))
            .fixedSize()
            .onGeometryChange(for: CGSize.self) {
                $0.size
            } action: {
                size = $0
            }
            .offset(x: origin.x, y: origin.y)
            .frame(width: window.width, height: window.height, alignment: .topLeading)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    private var origin: CGPoint {
        let anchor = tooltip.anchor.offsetBy(dx: -window.minX, dy: -window.minY)
        let x = min(max(anchor.minX, 8), max(window.width - size.width - 8, 8))
        let below = anchor.maxY + 6
        let y = below + size.height + 8 <= window.height ? below : max(anchor.minY - size.height - 6, 8)
        return CGPoint(x: x, y: y)
    }
}

extension View {
    /// Draws the window's tooltip over this view (the window's root).
    func windowTooltip(_ tooltip: WindowTooltip?) -> some View {
        overlay {
            if let tooltip {
                GeometryReader { window in
                    WindowTooltipLayer(tooltip: tooltip, window: window.frame(in: .global))
                }
                .id(tooltip.id)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.12), value: tooltip?.id)
    }
}

extension View {
    /// A one-line text cut off with … shows `full` in a tooltip, only while it's cut. Every cut text in a panel goes
    /// through this, so they all follow one rule. `tap` as `pitonTooltip`'s: a link row's label gives its taps to the
    /// row (`.containerTaps`).
    func tooltipWhenCut(_ full: String, tap: TooltipTap = .toggles) -> some View {
        modifier(CutTextTooltip(full: full, tap: tap))
    }
}

private struct CutTextTooltip: ViewModifier {
    let full: String
    let tap: TooltipTap
    @State private var ideal: CGFloat = 0
    @State private var given: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { given = $0 }
            // The same content at its ideal width, never drawn: what it would take uncut.
            .background(
                content
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { ideal = $0 }
            )
            .pitonTooltip(cut ? full : nil, tap: tap)
    }

    private var cut: Bool { ideal > given + 0.5 }
}
