import PitonKit
import SwiftUI

/// One session: a live one's conversation; otherwise its state (`SessionStateView`): its steps, a failure, or Resume.
public struct SessionView: View {
    let store: Store
    let session: SessionKey
    @Environment(ActionHandler.self) private var actions

    public init(store: Store, session: SessionKey) {
        self.store = store
        self.session = session
    }

    private var entry: SessionEntry? { store.sessions.first { $0.key == session } }

    public var body: some View {
        Group {
            if let entry, entry.live == nil {
                // A new state gets a new view: a failed run's prompt box starts from its draft.
                SessionStateView(store: store, session: entry).id("\(session)-\(entry.state.label)")
            } else {
                ConversationView(store: store, session: session, draft: entry?.draft)
            }
        }
        .navigationTitle(entry?.displayTitle ?? "Session")
        .toolbar {
            // Everything that can be done to the session, in one menu.
            ToolbarItem(placement: .primaryAction) {
                if let entry {
                    Menu {
                        SessionMenuItems(store: store, session: entry)
                    } label: {
                        Label("Session", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
    }
}

/// A live session: the history, pending dialogs, and the prompt.
struct ConversationView: View {
    @Environment(\.theme) private var theme
    let store: Store
    let session: SessionKey
    /// The host's copy of the composer's draft.
    let hostDraft: SessionDraft?
    /// The composer's text: a draft the host keeps, so it's there on every device and after a restart.
    @State private var draft: PromptDraft
    @State private var saving: Task<Void, Never>?
    @Environment(ActionHandler.self) private var actions
    /// The session's images, fetched once while the conversation is open.
    @State private var images: ImageLibrary

    init(store: Store, session: SessionKey, draft: SessionDraft?) {
        self.store = store
        self.session = session
        self.hostDraft = draft
        _draft = State(
            initialValue: PromptDraft(
                store: store, target: .session(session), key: draft?.key ?? UUID().uuidString, existing: draft?.text))
        _images = State(initialValue: ImageLibrary(store: store, session: session))
    }

    private var model: SessionModel? { store.models[session] }
    private var live: LiveSession? { store.sessions.first { $0.key == session }?.live }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if model?.hasMore == true {
                        Button("Load earlier") { Task { await store.loadEarlier(session) } }
                            .buttonStyle(PitonButton(.outline, role: .quiet))
                            .frame(maxWidth: .infinity)
                    }
                    if let model {
                        ForEach(model.items) { item in
                            ItemView(item: item, store: store, session: session, images: images)
                                .id(item.id)
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    ForEach(store.outbox(for: session)) { message in
                        OutgoingView(message: message, store: store)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .scrollContentBackground(.hidden)
            .background(GridBackground())
            .onChange(of: model?.seq) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: store.outbox(for: session).count) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                ForEach(model?.state?.questions ?? []) { question in
                    switch question.kind {
                    case .command:
                        CommandQuestionCard(question: question) { decision in
                            Task { await store.decide(session, question: question.id, decision) }
                        }
                    }
                }
                ForEach(model?.state?.dialogs ?? []) { dialog in
                    DialogCard(dialog: dialog) { answer in
                        Task { await store.answer(session, dialog: dialog.id, with: answer) }
                    }
                }
                Composer(
                    draft: Binding(get: { draft.text }, set: { edit($0) }), working: isWorking,
                    send: { mode in send(mode) },
                    abort: { Task { await store.abort(session) } })
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(theme.base.opacity(0.94))
        }
        // Its bindings while focus is in it.
        .keymapContext(.conversation)
        .onChange(of: hostDraft?.text) { _, text in draft.follow(text) }
        .onDisappear {
            guard saving != nil else { return }
            saving?.cancel()
            let draft = draft
            Task { await draft.commit() }
        }
        // Watching is driven by the selection in RootView, not by this view's lifecycle: on iPhone the split view
        // reports the detail as gone right after showing it (onDisappear, task cancellation), while it stays visible.
    }

    private var isWorking: Bool {
        switch model?.state?.status ?? live?.status ?? .idle {
        case .working, .needsInput: true
        case .idle, .stopping: false
        }
    }

    /// The composer changed: saved after a pause in typing.
    private func edit(_ text: String) {
        draft.edit(text)
        saving?.cancel()
        let draft = draft
        saving = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await draft.commit()
        }
    }

    private func send(_ mode: SendMode) {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        saving?.cancel()
        saving = nil
        // The store keeps it until the daemon confirms it, re-sending after a reconnect. The host drops the draft when
        // the message is sent; the box empties now, and saves that so it follows the host's copy again.
        store.send(session, text: text, mode: mode)
        draft.edit("")
        let draft = draft
        Task { await draft.commit() }
    }
}
