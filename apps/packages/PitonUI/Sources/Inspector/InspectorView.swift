import PitonKit
import SwiftUI

/// The Inspector on screen: the kind its subject is. `RootView` shows it over the whole window (no sidebar, no
/// conversation) while the window's `ActionHandler` has one open. Its keys are the `inspector` keymap context's.
struct InspectorView: View {
    let inspector: SessionInspector

    var body: some View {
        switch inspector.subject {
        case .diagram(let diagram, let page): DiagramInspector(diagram: diagram, page: page)
        }
    }
}

/// What every kind of Inspector shares: a bar over the kind's content, on the canvas. The bar has a quiet back button
/// and what it inspects (a section label) at the leading edge, the kind's view switch (a diagram's Diagram | Source) in
/// the middle, and its actions (copy) at the trailing edge.
struct InspectorFrame<Switch: View, Actions: View, Content: View>: View {
    /// What it inspects, as a section label ("Mermaid").
    let title: String
    @ViewBuilder var switcher: () -> Switch
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var content: () -> Content
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography
    @Environment(ActionHandler.self) private var handler

    var body: some View {
        VStack(spacing: 0) {
            // The ends take the same room, so the switch sits in the middle of the bar.
            HStack(spacing: theme.space.s) {
                HStack(spacing: theme.space.s) {
                    Button("Close Inspector", systemImage: "chevron.left") { handler.perform(.closeInspector) }
                        .buttonStyle(PitonButton(.glyph, role: .quiet))
                        .help(closeHelp)
                    Text(title.uppercased())
                        .font(typography.data(.label))
                        .tracking(theme.labelTracking)
                        .foregroundStyle(theme.dim)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                switcher()
                    .fixedSize()
                HStack(spacing: theme.space.s) {
                    Spacer(minLength: 0)
                    actions()
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, theme.space.m)
            .padding(.vertical, theme.space.s)
            // Its controls take clicks, never keyboard focus (no focus ring): every one has its key (Esc, ⇥, ⌘C), and
            // the Inspector's keys don't follow focus.
            .focusable(false)
            .focusEffectDisabled()
            PitonDivider()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.base)
        .keymapContext(.inspector)
    }

    /// The close button's tooltip: its title, and the key that does it on this path.
    private var closeHelp: String {
        let chord = handler.keymap.menuChord(for: .closeInspector, on: handler.path)
        return chord.map { "Close Inspector (\(KeyEquivalents.display($0)))" } ?? "Close Inspector"
    }
}

extension EnvironmentValues {
    /// Opens a part of the shown session in the Inspector (a diagram's expand button); does nothing outside a window.
    @Entry var openInspector = OpenInspector.none
}

/// Opens `subject` in the window's Inspector. Equal per window, so a view reading it isn't invalidated when the window
/// redraws.
struct OpenInspector: Equatable {
    let id: ObjectIdentifier?
    let open: @MainActor (SessionInspector.Subject) -> Void

    static let none = OpenInspector(id: nil) { _ in }

    @MainActor
    init(_ handler: ActionHandler) {
        id = ObjectIdentifier(handler)
        open = { [weak handler] subject in handler?.inspect(subject) }
    }

    private init(id: ObjectIdentifier?, open: @escaping @MainActor (SessionInspector.Subject) -> Void) {
        self.id = id
        self.open = open
    }

    @MainActor func callAsFunction(_ subject: SessionInspector.Subject) { open(subject) }

    static func == (a: OpenInspector, b: OpenInspector) -> Bool { a.id == b.id }
}
