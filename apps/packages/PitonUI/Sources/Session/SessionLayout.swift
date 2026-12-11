import PitonKit
import SwiftUI

/// The detail beside the session list: the conversation column (the conversation's items and the prompt box), at most the host's
/// `layout.column_max_width` wide (`LayoutPreferences`), centered on the window rather than on the detail, so the
/// sidebar doesn't push it off center (`ConversationLayout` places it); and the side panel of the selected session's widgets.
///
/// - **Mac:** the panel is docked to the column's right edge. When the window can't hold both, the column moves left
///   only as far as it must, then narrows; when it would get narrower than `layout.column.min.width`, the panel isn't
///   shown. With no session selected there's no panel.
/// - **Touch:** the panel slides in over the conversation from the right edge: a leftward swipe starting anywhere over
///   the conversation pulls it in (`PanelSwipe`), a rightward one or a tap on the scrim puts it away. The session's
///   "…" menu opens it too (`ActionHandler.contextShown`).
///
/// It owns the arrangement only: the views inside place themselves in the column with `.inConversationColumn()`, so
/// a scroll view can still span the conversation's whole area (it scrolls with the pointer anywhere in it) while its
/// content keeps to the column.
struct SessionLayout<Content: View>: View {
    let store: Store
    /// The selected session, whose context the panel shows; nil: no panel.
    let session: SessionKey?
    @ViewBuilder var content: () -> Content
    @Environment(\.theme) private var theme
    @Environment(ActionHandler.self) private var actions
    @Environment(\.windowWidth) private var windowWidth
    #if os(iOS)
        /// The panel's visible width while a finger moves it; nil otherwise.
        @State private var dragged: CGFloat?
    #endif

    private var maxWidth: Double { Double(LayoutPreferences().columnMaxWidth(store.daemon)) }

    var body: some View {
        GeometryReader { geometry in
            let layout = layout(geometry)
            // One place for the conversation whatever the arrangement: in two branches it would be two views, and
            // the panel showing or hiding (a resize, the sidebar collapsing) would rebuild it, losing its scroll
            // position, its box's focus and draft.
            HStack(alignment: .top, spacing: 0) {
                content()
                    .environment(
                        \.conversationColumn,
                        ConversationColumn(leading: CGFloat(layout.leading), width: CGFloat(layout.width))
                    )
                    .frame(width: CGFloat(layout.area))
                switch (session, layout.panel) {
                case (let session?, .docked):
                    SessionWidgetsView(store: store, session: session)
                        .frame(width: theme.length("layout.panel.width"))
                case (nil, _), (.some, .hidden):
                    EmptyView()
                }
                Spacer(minLength: 0)
            }
            #if os(iOS)
                // A leftward swipe anywhere over the conversation pulls the panel in, as a rightward one anywhere goes
                // back to the list.
                .gesture(
                    pull(width: panelWidth(in: geometry.size.width), isEnabled: session != nil && !actions.contextShown)
                )
                .overlay {
                    if let session {
                        sliding(session, width: panelWidth(in: geometry.size.width))
                    }
                }
            #endif
        }
        // Around the column and the panel: the same canvas as the conversation's.
        .background(GridBackground())
        #if os(iOS)
            .modalDismissal(isPresented: actions.contextShown && session != nil) { close() }
            // No panel to show (the session stopped, or its screen is a centered one): it's away, so it doesn't come
            // back open when the session goes live.
            .onChange(of: session == nil) { _, none in
                if none { actions.contextShown = false }
            }
        #endif
    }

    /// Where the column and the panel go: the detail's place in the window decides where the window's center is.
    ///
    /// Its place comes from sizes, never its position: the detail always ends at the window's trailing edge, so it
    /// starts the window's width less its own in. A position moves during a navigation transition (the back swipe
    /// slides the detail right): read live, the column narrowed with every point of a slow swipe, its text re-wrapped,
    /// and the conversation jumped under the finger.
    private func layout(_ geometry: GeometryProxy) -> ConversationLayout {
        let detail = Double(geometry.size.width)
        // Before the window is measured: the detail as the window.
        let window = max(Double(windowWidth), detail)
        #if os(macOS)
            let panel = ConversationLayout.PanelRequest.docked(
                width: Double(theme.length("layout.panel.width")),
                minColumn: Double(theme.length("layout.column.min.width")))
        #else
            let panel = ConversationLayout.PanelRequest.none
        #endif
        return ConversationLayout(
            detailMinX: window - detail, detailWidth: detail, windowWidth: window, maxWidth: maxWidth,
            panel: session == nil ? .none : panel)
    }

    // MARK: Touch

    #if os(iOS)
        /// Never the whole screen: the conversation shows at its edge, to tap back to.
        private func panelWidth(in available: CGFloat) -> CGFloat {
            min(theme.length("layout.panel.width"), available * 0.85)
        }

        @ViewBuilder
        private func sliding(_ session: SessionKey, width: CGFloat) -> some View {
            let visible = dragged ?? (actions.contextShown ? width : 0)
            ZStack(alignment: .trailing) {
                theme.scrim
                    .opacity(width > 0 ? visible / width : 0)
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                    .allowsHitTesting(visible > 0)
                HStack(spacing: 0) {
                    PitonDivider(axis: .vertical)
                    SessionWidgetsView(store: store, session: session)
                        .padding(.leading, theme.space.l)
                        .background(theme.base)
                }
                .frame(width: width)
                .offset(x: width - visible)
                .allowsHitTesting(visible > 0)
                .accessibilityHidden(visible == 0)
            }
            // A rightward swipe anywhere, on the panel or the scrim, puts it away.
            .gesture(push(width: width, isEnabled: actions.contextShown))
        }

        /// Leftwards: the panel follows the finger; let go past half (or flicked), it opens.
        private func pull(width: CGFloat, isEnabled: Bool) -> PanelSwipe {
            PanelSwipe(direction: .leftward, isEnabled: isEnabled) { moved in
                dragged = min(moved, width)
            } ended: { carried in
                settle(open: carried > width / 2)
            }
        }

        /// Rightwards: it follows the finger; let go past half (or flicked), it closes.
        private func push(width: CGFloat, isEnabled: Bool) -> PanelSwipe {
            PanelSwipe(direction: .rightward, isEnabled: isEnabled) { moved in
                dragged = width - min(moved, width)
            } ended: { carried in
                settle(open: carried < width / 2)
            }
        }

        private func settle(open: Bool) {
            withAnimation(.easeOut(duration: 0.2)) {
                actions.contextShown = open
                dragged = nil
            }
        }

        private func close() { settle(open: false) }
    #endif
}

/// The conversation column the views in a `SessionLayout` keep to, in the conversation's area.
struct ConversationColumn: Equatable {
    /// From the area's leading edge to the column's.
    var leading: CGFloat
    /// The column's width.
    var width: CGFloat

    /// Outside a `SessionLayout`: the whole width.
    static let unbounded = ConversationColumn(leading: 0, width: .infinity)
}

extension EnvironmentValues {
    @Entry var conversationColumn = ConversationColumn.unbounded
    /// The window's width, measured at the root (`RootView`); 0 until it is.
    @Entry var windowWidth: CGFloat = 0
}

extension View {
    /// Keeps this to the conversation column: its leading edge where the column starts in the space it gets, at most
    /// the column's width. The conversation's content and the prompt box both use it, so they line up.
    func inConversationColumn() -> some View { modifier(InConversationColumn()) }
}

private struct InConversationColumn: ViewModifier {
    @Environment(\.conversationColumn) private var column

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: column.width)
            .padding(.leading, column.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
