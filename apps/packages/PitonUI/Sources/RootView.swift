import PitonKit
import SwiftUI

/// What the app's split view shows: the sessions (list and conversation) or the settings (sections and the chosen one).
public enum RootMode: Hashable, Sendable {
    case sessions
    case settings
}

/// The app: a sidebar and the content beside it. On the Mac and the iPhone it shows sessions only; their settings live
/// elsewhere (the Settings window, the phone's Settings tab). On the iPad (`settings` set) a switcher at the bottom of
/// the sidebar flips it between sessions and settings; each keeps its selection while the other is shown.
public struct RootView: View {
    @Environment(\.theme) private var theme
    let store: Store
    let settings: DeviceSettings?
    @State private var mode = RootMode.sessions
    /// The window's actions, and the state they change: the selection, the new-session sheet, the palette.
    @State private var actions: ActionHandler
    @State private var section: SettingsSection?
    /// The image viewer, for every image strip in the app.
    @State private var viewer: ImageViewerModel
    /// Each shown session's images, kept while the store keeps its model.
    @State private var images: ImageLibraries
    /// The window's width: the conversation column is centered on it (`SessionLayout`).
    @State private var windowWidth: CGFloat = 0

    /// What the iPad's settings mode needs: the Mac's address, a device setting.
    public struct DeviceSettings {
        let host: Binding<String>
        let port: Binding<Int>

        public init(host: Binding<String>, port: Binding<Int>) {
            self.host = host
            self.port = port
        }
    }

    /// `store` is owned by the app, which starts and stops it (on the Mac it's shared with the menu bar item). With
    /// `settings`, the sidebar can switch to the settings (the iPad). With `initialSession`, the window opens with that
    /// session selected (the conversation bench, `piton-bench`).
    public init(store: Store, settings: DeviceSettings? = nil, initialSession: SessionKey? = nil) {
        self.store = store
        self.settings = settings
        let actions = ActionHandler(store: store)
        if let initialSession { actions.select(initialSession) }
        _actions = State(initialValue: actions)
        let viewer = ImageViewerModel()
        viewer.theme = { [weak store] in store?.theme }
        _viewer = State(initialValue: viewer)
        _images = State(initialValue: ImageLibraries(store: store))
    }

    private var selection: SessionKey? { actions.selection }

    /// The column a compact split view (iPhone) shows: the detail whenever something is selected, so a selection with no
    /// list row (a new prompt from the picker, not saved yet) navigates too; going back clears the selection.
    private var compactColumn: Binding<NavigationSplitViewColumn> {
        Binding(
            get: { actions.selected == nil ? .sidebar : .detail },
            set: { column in
                if column == .sidebar { actions.selected = nil }
            })
    }

    /// The sidebar is hidden while the Inspector shows: it takes the whole window. Hiding it by hand, otherwise, stays the
    /// user's.
    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { actions.inspector == nil ? sidebarColumns : .detailOnly },
            set: { visibility in if actions.inspector == nil { sidebarColumns = visibility } })
    }

    @State private var sidebarColumns = NavigationSplitViewVisibility.automatic

    /// The Inspector pushed on the detail column's stack: the system's back (iPhone's button and edge swipe, the Mac's
    /// and iPad's) closes it.
    private var inspectorPath: Binding<[SessionInspector]> {
        Binding(
            get: { actions.inspector.map { [$0] } ?? [] },
            set: { path in if path.isEmpty { actions.inspector = nil } })
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: columns, preferredCompactColumn: compactColumn) {
            sidebar
                // Room for a title and the workspace/status line; the user can still drag it.
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 480)
                .canvasBars()
                #if os(iOS)
                    .toolbar {
                        if settings != nil {
                            ToolbarItem(placement: .bottomBar) {
                                Picker("Show", selection: $mode) {
                                    Label("Sessions", systemImage: "bubble.left.and.text.bubble.right")
                                    .tag(RootMode.sessions)
                                    Label("Settings", systemImage: "gearshape").tag(RootMode.settings)
                                }
                                .pickerStyle(.segmented)
                                .fixedSize()
                            }
                        }
                    }
                #endif
        } detail: {
            NavigationStack(path: inspectorPath) {
                detail
                    .navigationDestination(for: SessionInspector.self) { inspector in
                        InspectorView(inspector: inspector)
                            .canvasBars()
                            .toolbar(.hidden, for: .automatic)
                            #if os(iOS)
                                .toolbar(.hidden, for: .tabBar)
                            #endif
                    }
            }
        }
        .environment(\.openInspector, OpenInspector(actions))
        .readingType()
        .environment(\.windowWidth, windowWidth)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            windowWidth = $0
        }
        // Every modal joins the window's modal stack, so Esc and ⌘W close the topmost one. Inside `.environment` below:
        // they read the handler from it.
        // The new-session flow, a selector over the window like the palette: it joins the modal stack itself.
        .overlay {
            if let start = actions.picking {
                NewSessionPicker(store: store, start: start) { chosen in
                    actions.picking = nil
                    actions.selected = .newSession(NewPrompt(chosen))
                } showSession: { key in
                    actions.picking = nil
                    actions.select(key)
                } close: {
                    actions.picking = nil
                }
                .id(start.id)
            }
        }
        .stopSessionConfirmation(store: store, session: $actions.stopping)
        .modalDismissal(isPresented: actions.stopping != nil) { actions.stopping = nil }
        .renameSessionPrompt(store: store, session: $actions.renaming)
        .modalDismissal(isPresented: actions.renaming != nil) { actions.renaming = nil }
        .deleteSessionConfirmation(store: store, session: $actions.deleting)
        .modalDismissal(isPresented: actions.deleting != nil) { actions.deleting = nil }
        .sheet(item: $actions.deletingWorker) { worker in
            DeleteWorkerSheet(store: store, worker: worker, current: actions.selection) {
                actions.deletingWorker = nil
            }
            .modalKeys()
        }
        .modalDismissal(isPresented: actions.deletingWorker != nil) { actions.deletingWorker = nil }
        .sheet(isPresented: $actions.refreshingCredentials) {
            CredentialRefreshSheet(store: store) { actions.refreshingCredentials = false }
                .modalKeys()
        }
        .modalDismissal(isPresented: actions.refreshingCredentials) { actions.refreshingCredentials = false }
        .overlay {
            // It joins the modal stack itself (`PitonSelector`), under the id its key handling checks.
            if let path = actions.palette {
                CommandPalette(handler: actions, path: path)
            }
        }
        .overlay {
            // The session picker (⌘T), a selector like the palette: it joins the modal stack itself.
            if actions.switchingSession {
                SessionPicker(handler: actions)
            }
        }
        // A picker's menu (the prompt box's model, thinking, where it runs), over everything.
        .windowMenu(actions.menu) { actions.menu = nil }
        // A tooltip, over everything but never in the way of a click.
        .windowTooltip(actions.tooltip)
        // A question over everything (the trust question, a new worker's protected files): over the sidebar and any
        // selector too.
        .windowDialog(actions.dialog)
        #if os(iOS)
            // Over the whole app, without a sheet: the conversation shows through as a swipe down fades the backdrop.
            .overlay {
                if let gallery = viewer.gallery {
                    ImageViewer(gallery: gallery) { viewer.close() }
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewer.gallery == nil)
            .modalDismissal(isPresented: viewer.gallery != nil) { viewer.close() }
        #endif
        .environment(viewer)
        .environment(\.imageLibraries, images)
        .onChange(of: store.shown) { _, shown in images.prune(keeping: shown) }
        .environment(actions)
        .focusedSceneValue(\.actionHandler, actions)
        // Every key goes through the keymap first.
        .keyDispatch(actions)
        // The selection is the source of truth for which session is watched: it changes only when the user navigates
        // (on iPhone, going back clears it). View appear/disappear events aren't reliable for this on iPhone. It stays
        // watched while the iPad shows the settings, so switching back finds it current. Only a live session has a view
        // to watch: a draft is watched once it goes live, and a session that stops is let go.
        .onChange(of: watched, initial: true) { old, new in
            guard old != new else { return }
            if let old { store.unwatch(old) }
            if let new { store.watch(new) }
        }
    }

    /// The selected session while it's live.
    private var watched: SessionKey? {
        guard let selection, store.sessions.first(where: { $0.key == selection })?.live != nil else { return nil }
        return selection
    }

    private var selectedBinding: Binding<Selected?> {
        Binding(get: { actions.selected }, set: { actions.selected = $0 })
    }

    @ViewBuilder private var sidebar: some View {
        switch (mode, settings) {
        case (.sessions, _), (.settings, nil):
            SessionListView(store: store, selected: selectedBinding)
        case (.settings, .some):
            #if os(iOS)
                SettingsSidebar(sections: deviceSections, section: $section)
            #else
                SessionListView(store: store, selected: selectedBinding)
            #endif
        }
    }

    @ViewBuilder private var detail: some View {
        switch (mode, settings) {
        case (.sessions, _), (.settings, nil):
            sessionDetail
        case (.settings, .some(let device)):
            #if os(iOS)
                NavigationStack {
                    DeviceSettingsSection(
                        section: section ?? .general, store: store, host: device.host, port: device.port)
                }
            #else
                sessionDetail
            #endif
        }
    }

    /// The selected session in the conversation column, with its context panel (`SessionLayout`).
    private var sessionDetail: some View {
        SessionLayout(store: store, session: shownSession) { selectedDetail }
    }

    /// The session whose context the panel shows: the selected one while its conversation shows (it's live). A session
    /// being created, failed, or stopped shows a centered screen instead, with no panel, as a new session does.
    private var shownSession: SessionKey? { watched }

    @ViewBuilder private var selectedDetail: some View {
        if case .newSession(let prompt) = actions.selected {
            NewSessionView(store: store, prompt: prompt) {
                if case .newSession(let shown) = actions.selected, shown.id == prompt.id {
                    actions.selected = .newSession(shown.sent)
                }
            } created: { key in
                actions.select(key)
            }
            .id(prompt.id)
            .canvasBars()
            #if os(iOS)
                .toolbar(.hidden, for: .tabBar)
            #endif
        } else if let selection, store.sessions.contains(where: { $0.key == selection }) {
            SessionView(store: store, session: selection)
                .id(selection)
                .canvasBars()
                #if os(iOS)
                    // The phone's tab bar belongs to the top level (Sessions | Settings), not to a conversation.
                    .toolbar(.hidden, for: .tabBar)
                #endif
        } else {
            PitonEmptyState("Select a session", symbol: .robot)
                .background(GridBackground())
                .canvasBars()
        }
    }
}
