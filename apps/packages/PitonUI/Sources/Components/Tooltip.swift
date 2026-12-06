import SwiftUI

extension View {
    /// Details for a view, in Piton's look: on the Mac they show after the pointer rests on the view briefly (much
    /// sooner than the system's tooltip) and go when it leaves; on touch a tap shows them. Nothing to click on the Mac:
    /// a tooltip isn't a control. `text` nil: no tooltip.
    func pitonTooltip(_ text: String?) -> some View {
        modifier(Tooltip(text: text))
    }
}

private struct Tooltip: ViewModifier {
    let text: String?
    @State private var shown = false
    @State private var pending: Task<Void, Never>?
    @Environment(\.theme) private var theme

    /// How long the pointer rests before the tooltip shows: long enough not to flash while crossing the panel.
    private static let delay: Duration = .milliseconds(350)

    func body(content: Content) -> some View {
        if let text {
            content
                .contentShape(Rectangle())
                #if os(macOS)
                    .onHover { inside in
                        pending?.cancel()
                        guard inside else {
                            shown = false
                            return
                        }
                        pending = Task { @MainActor in
                            try? await Task.sleep(for: Self.delay)
                            if !Task.isCancelled { shown = true }
                        }
                    }
                    .onDisappear { pending?.cancel() }
                #else
                    .onTapGesture { shown.toggle() }
                #endif
                .popover(isPresented: $shown, arrowEdge: .bottom) {
                    Text(text)
                        .font(theme.typography.data(.caption))
                        .foregroundStyle(theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 320, alignment: .leading)
                        .padding(theme.space.s + 2)
                        .presentationCompactAdaptation(.popover)
                }
        } else {
            content
        }
    }
}

/// What a tap on a cut text does on touch.
enum CutTextTap {
    /// Shows the full text: nothing else takes the tap.
    case showsFullText
    /// Belongs to the row (a link opens): the full text is the Mac's tooltip alone, so the tap still opens it.
    case belongsToRow
}

extension View {
    /// A one-line text cut off with … shows `full` in a tooltip, only while it's cut. Every cut text in a panel goes
    /// through this, so they all follow one rule.
    func tooltipWhenCut(_ full: String, tap: CutTextTap = .showsFullText) -> some View {
        modifier(CutTextTooltip(full: full, tap: tap))
    }
}

private struct CutTextTooltip: ViewModifier {
    let full: String
    let tap: CutTextTap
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
            .pitonTooltip(cut && shows ? full : nil)
    }

    private var cut: Bool { ideal > given + 0.5 }

    /// Whether this platform shows it: always on the Mac (hover takes no click); on touch only when the tap is free.
    private var shows: Bool {
        #if os(macOS)
            true
        #else
            switch tap {
            case .showsFullText: true
            case .belongsToRow: false
            }
        #endif
    }
}
