import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// Every session grouped by project (its workers under it), in an order that never follows state (`Store.projects`), with
/// a button to start one. Each project's header counts its sessions needing the user. A project's stopped sessions fold
/// under one row; its history (every stopped conversation, pi's own files included) is in the project's menu.
struct SessionListView: View {
    @Bindable var store: Store
    @Binding var selected: Selected?
    @Environment(ActionHandler.self) private var actions
    @Environment(\.theme) private var theme
    /// The project whose history is open.
    @State private var history: ProjectGroup?

    init(store: Store, selected: Binding<Selected?>) {
        self.store = store
        self._selected = selected
    }

    /// The selected session's key.
    private var selection: SessionKey? {
        if case .session(let key) = selected { key } else { nil }
    }

    public var body: some View {
        ScrollViewReader { proxy in
            List(selection: nativeSelection) {
                if store.sessions.isEmpty && store.drafts.isEmpty {
                    PitonEmptyState(emptyTitle, systemImage: "terminal", hint: emptyDescription)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                ForEach(store.projects) { project in
                    // An ordinary, nonselectable header row: native Section chrome adds another divider and its own
                    // platform-dependent spacing on top of ours.
                    ProjectHeader(project: project) { anchor in projectMenu(project, anchor) }
                        .listRowStyle()
                        .selectionDisabled()
                    ForEach(project.drafts) { draft in draftRow(draft) }
                    let stopped = project.checkouts.flatMap(\.sessions).filter(\.isStopped)
                    ForEach(project.checkouts) { checkout in
                        ForEach(actions.shownSessions(checkout, in: project)) { session in row(session) }
                    }
                    if !stopped.isEmpty {
                        StoppedToggle(
                            count: stopped.count, unfolded: actions.unfoldedProjects.contains(project.path)
                        ) {
                            actions.toggleStopped(in: project.path)
                        }
                        .listRowStyle()
                        .selectionDisabled()
                    }
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 0)
            // Its bindings while focus is in the list.
            .keymapContext(.sessionList)
            .scrollContentBackground(.hidden)
            .background(GridBackground())
            #if os(macOS)
                // A click never takes focus from the prompt box, so its caret doesn't blink away and back.
                .background(ListRefusesFocus())
                .onChange(of: selection) { _, key in
                    if let key { proxy.scrollTo(key) }
                }
            #endif
        }
        .safeAreaInset(edge: .top) { LinkBanner(link: store.link, endpoint: store.endpoint) }
        .sheet(item: $history) { project in
            ProjectHistoryView(store: store, project: project.path, name: project.name) { key in
                history = nil
                if let key { selected = .session(key) }
            }
            .modalKeys()
        }
        .modalDismissal(isPresented: history != nil) { history = nil }
        .navigationTitle("Sessions")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New session", systemImage: "plus") { actions.perform(.newSession, on: Self.path) }
                    .disabled(!actions.canRun(.newSession, on: Self.path))
            }
            #if os(iOS)
                // The palette without a keyboard.
                ToolbarItem(placement: .secondaryAction) {
                    Button("Command Palette", systemImage: "command") {
                        actions.perform(.commandPalette, on: Self.path)
                    }
                }
            #endif
        }
    }

    /// The list's buttons run in its context.
    private static let path = KeymapContext.sessionList.path

    /// A row's identity in the native list: a session, or a draft.
    enum RowKey: Hashable {
        case session(SessionKey)
        case draft(String)
    }

    /// iPhone uses List selection to navigate the split view: it's `selected` itself, so a selection made elsewhere (the
    /// new-session picker, History, a submitted prompt) navigates too. On the Mac, plain buttons update our selection
    /// without opting into the native blue row highlight; the card's border is the selection indicator.
    private var nativeSelection: Binding<RowKey?>? {
        #if os(macOS)
            nil
        #else
            Binding(
                get: {
                    switch selected {
                    case .session(let key)?: .session(key)
                    case .newSession(let prompt)?: .draft(prompt.id)
                    case nil: nil
                    }
                },
                set: { key in
                    switch key {
                    case .session(let session)?: selected = .session(session)
                    case .draft(let key)?:
                        // The open prompt's own row keeps its unsaved state; another draft opens from the host's copy.
                        if case .newSession(let prompt)? = selected, prompt.id == key { return }
                        if let draft = store.drafts.first(where: { $0.key == key }),
                            let prompt = NewPrompt(draft: draft)
                        {
                            selected = .newSession(prompt)
                        }
                    case nil: selected = nil
                    }
                })
        #endif
    }

    /// A session not created yet: its first line, where it'll run, and a menu to delete it.
    private func draftRow(_ draft: Draft) -> some View {
        let isSelected: Bool = {
            if case .newSession(let prompt) = selected { prompt.id == draft.key } else { false }
        }()
        return Group {
            #if os(macOS)
                Button {
                    if let prompt = NewPrompt(draft: draft) { selected = .newSession(prompt) }
                } label: {
                    DraftRow(draft: draft, selected: isSelected).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            #else
                DraftRow(draft: draft, selected: isSelected).tag(RowKey.draft(draft.key))
            #endif
        }
        .listRowStyle()
        .contextMenu {
            Button("Delete Draft", systemImage: "trash", role: .destructive) {
                Task {
                    _ = try? await store.saveDraft(
                        key: draft.key, target: draft.target, text: "", at: UInt64(Date().timeIntervalSince1970 * 1000))
                    if isSelected { selected = nil }
                }
            }
        }
    }

    private func row(_ session: SessionEntry) -> some View {
        Group {
            #if os(macOS)
                Button {
                    selected = .session(session.key)
                } label: {
                    SessionRow(session: session, selected: selection == session.key)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == session.key ? .isSelected : [])
            #else
                SessionRow(session: session, selected: selection == session.key)
                    .tag(RowKey.session(session.key))
            #endif
        }
        .id(session.key)
        .listRowStyle()
        .contextMenu { SessionMenuItems(store: store, session: session) }
        .swipeActions(edge: .trailing) {
            if session.live != nil {
                Button("Stop", systemImage: "xmark") { actions.confirmStop(session) }
                    .tint(theme.danger.fg)
            }
        }
    }

    /// A project's menu under its `…`: a new session there, and its history.
    private func projectMenu(_ project: ProjectGroup, _ anchor: CGRect) {
        let entries = [
            MenuEntry(id: "new", title: "New Session", systemImage: "plus") { actions.create(in: project.path) },
            MenuEntry(id: "history", title: "History\u{2026}", systemImage: "clock.arrow.circlepath") {
                history = project
            },
        ]
        actions.menu = WindowMenu(
            anchor: anchor, side: .below,
            content: AnyView(PitonMenuList(entries: entries, close: { actions.menu = nil })))
    }

    private var emptyTitle: String {
        switch store.link {
        case .connected: "No sessions"
        case .connecting, .retrying: "Not connected"
        }
    }

    private var emptyDescription: String {
        switch store.link {
        case .connected: "Start one here, or with :Pi in Neovim."
        case .connecting: "Connecting to Piton on \(store.endpoint.label)…"
        case .retrying(let error, _): error
        }
    }
}

#if os(macOS)
    /// Makes the list it's attached to refuse keyboard focus: a click on a row or on the empty area below them leaves
    /// focus where it was. A Mac `List` is an `NSTableView` that becomes first responder on any click that isn't on a
    /// button; SwiftUI has no modifier for that (`.focusable(false)` doesn't stop it, checked in a probe). The table is
    /// found among the views beside this one, nearest first.
    private struct ListRefusesFocus: NSViewRepresentable {
        func makeNSView(context: Context) -> NSView { Finder() }
        func updateNSView(_ view: NSView, context: Context) {}

        final class Finder: NSView {
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard window != nil else { return }
                // Once the list's table has joined the window too.
                DispatchQueue.main.async { [weak self] in
                    var container = self?.superview
                    while let view = container {
                        if let table = Self.table(in: view) {
                            table.refusesFirstResponder = true
                            return
                        }
                        container = view.superview
                    }
                    AppLogging.shared.record("session_list.table_not_found", category: "prompt", detail: .info)
                }
            }

            private static func table(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView { return table }
                for child in view.subviews {
                    if let table = table(in: child) { return table }
                }
                return nil
            }
        }
    }
#endif

extension View {
    /// A row on the grid: no system background or separator.
    fileprivate func listRowStyle() -> some View {
        self
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
    }
}

/// A project's name and session count, above its sessions, with its menu: new sessions there, and its history.
struct ProjectHeader: View {
    @Environment(\.theme) private var theme
    let project: ProjectGroup
    /// Opens the project's menu under the given frame.
    let menu: (CGRect) -> Void
    @State private var frame: CGRect = .zero
    @Environment(\.typography) private var typography

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(theme.accent.fg).frame(width: theme.markerWidth, height: theme.space.m)
            SectionLabel(project.name, color: theme.text)
            // The order doesn't show what needs the user: this does.
            if project.attention > 0 {
                PitonBadge("\(project.attention)", role: .danger)
                    .accessibilityLabel("\(project.attention) need you")
            }
            Rectangle().fill(theme.hairline).frame(height: 1)
            Text("\(project.sessionCount)")
                .font(typography.data(.label))
                .foregroundStyle(theme.dim)
            Button {
                menu(frame)
            } label: {
                Label("\(project.name) menu", systemImage: "ellipsis")
            }
            .buttonStyle(PitonButton(.glyph, role: .quiet))
            .focusable(false)
            .fixedSize()
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .global)
            } action: {
                frame = $0
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 4)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The fold for a project's stopped sessions.
struct StoppedToggle: View {
    @Environment(\.theme) private var theme
    let count: Int
    let unfolded: Bool
    let toggle: () -> Void
    @Environment(\.typography) private var typography

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: unfolded ? "chevron.down" : "chevron.right")
                Text(unfolded ? "Hide stopped" : "\(count) stopped")
            }
            .font(typography.data(.caption))
            .foregroundStyle(theme.dim)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SessionRow: View {
    @Environment(\.theme) private var theme
    let session: SessionEntry
    let selected: Bool
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SectionLabel(session.checkout.label, color: theme.secondary)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                StatusDot(state: session.state)
                SectionLabel(session.state.label, color: theme.state(session.state))
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(session.displayTitle)
                .font(typography.content())
                .foregroundStyle(session.isStopped ? theme.secondary : theme.text)
                .lineLimit(1)
            HStack(spacing: 10) {
                switch session.mode {
                case .sandbox: Text("sandbox")
                case .host: Text("host").foregroundStyle(theme.warning.fg)
                }
                if let clients = session.live?.clients, clients > 0 {
                    Label("\(clients)", systemImage: "macbook.and.iphone")
                        .labelStyle(.titleAndIcon)
                }
                if let reference = session.item?.reference {
                    Text(reference)
                }
            }
            .font(typography.data(.caption))
            .foregroundStyle(theme.dim)
        }
        .pitonCard(border: selected ? theme.accent.fg : theme.hairline)
    }
}

struct StatusDot: View {
    @Environment(\.theme) private var theme
    let state: SessionState

    var body: some View {
        PitonStatusDot(color: theme.state(state), label: state.label)
    }
}

extension SessionEntry {
    var isStopped: Bool {
        switch state {
        case .stopped: true
        case .creating, .live, .failed: false
        }
    }

    /// The title, else its prompt's first line, else "New session".
    var displayTitle: String {
        if let title { return title }
        return draft.flatMap { $0.text.split(separator: "\n").first.map(String.init) } ?? "New session"
    }
}

/// A session not created yet, in the sidebar: where it'll run and its first line.
struct DraftRow: View {
    @Environment(\.theme) private var theme
    let draft: Draft
    let selected: Bool
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SectionLabel(checkoutLabel, color: theme.secondary)
                Spacer(minLength: 8)
                SectionLabel("Draft", color: theme.secondary)
            }
            Text(draft.text.split(separator: "\n").first.map(String.init) ?? "")
                .font(typography.content())
                .foregroundStyle(theme.text)
                .lineLimit(1)
        }
        .pitonCard(border: selected ? theme.accent.fg : theme.hairline)
    }

    private var checkoutLabel: String {
        guard case .newSession(let session) = draft.target else { return "" }
        return session.checkout.label
    }
}

extension Checkout {
    /// How a row names where the session runs.
    var label: String {
        switch self {
        case .source: "source"
        case .newWorker: "new worker"
        case .worker(let name): name
        }
    }
}

extension CheckoutChoice {
    /// How a row names where a session not created yet will run, as `Checkout.label` does for one that exists.
    var label: String {
        switch self {
        case .source: "source"
        case .newWorker: "new worker"
        case .worker(let name): name
        }
    }
}

struct LinkBanner: View {
    @Environment(\.theme) private var theme
    let link: Store.Link
    let endpoint: Endpoint
    @Environment(\.typography) private var typography

    var body: some View {
        switch link {
        case .connected:
            EmptyView()
        case .connecting:
            banner("Connecting to \(endpoint.label)…", systemImage: "antenna.radiowaves.left.and.right")
        case .retrying(let error, let attempt):
            banner("Reconnecting (\(attempt)): \(error)", systemImage: "exclamationmark.triangle")
        }
    }

    private func banner(_ text: String, systemImage: String) -> some View {
        PitonBanner(text, role: .warning, systemImage: systemImage)
            .lineLimit(2)
            .padding(.horizontal, theme.space.m)
            .padding(.vertical, theme.space.xs)
            .background(theme.base)
    }
}
