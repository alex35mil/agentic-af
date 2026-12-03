import PitonKit
import SwiftUI

/// One session: a live one's conversation; otherwise its state (`SessionStateView`): its progress, a failure, or
/// Resume.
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
                // One view per run: a first run's box stays put (and keeps what's typed) from its steps to its failure
                // and back; a resume or a stopped session is another.
                SessionStateView(store: store, session: entry).id("\(session)-\(entry.state.screen)")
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

/// A live session: the history, pending dialogs, and the prompt box.
struct ConversationView: View {
    @Environment(\.theme) private var theme
    let store: Store
    let session: SessionKey
    /// The host's copy of the prompt box's draft.
    let hostDraft: SessionDraft?
    /// The prompt box's text: a draft the host keeps, so it's there on every device and after a restart.
    @State private var draft: PromptDraft
    /// The prompt box's images, kept with its draft.
    @State private var attachments: DraftImages
    /// The history's scroll position, moved by as much as the prompt box resizes.
    @State private var position = ScrollPosition()
    /// How far the history is scrolled, and how far it can go.
    @State private var scrolled = ScrollSpot(offset: 0, bottom: 0)
    /// The prompt box's height (and its questions and dialogs above it): what covers the history's bottom.
    @State private var boxHeight: CGFloat = 0
    /// The history's width and its content's: what a scroll bar takes between them.
    @State private var scrollWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @Environment(ActionHandler.self) private var actions
    /// The session's images, fetched once while the conversation is open.
    @State private var images: ImageLibrary

    init(store: Store, session: SessionKey, draft: SessionDraft?) {
        self.store = store
        self.session = session
        self.hostDraft = draft
        let box = PromptDraft(
            store: store, target: .session(session), key: draft?.key ?? UUID().uuidString, existing: draft?.text)
        _draft = State(initialValue: box)
        _attachments = State(initialValue: DraftImages(store: store, draft: box, attached: draft?.images ?? []))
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
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.width
                } action: {
                    contentWidth = $0
                }
            }
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                scrollWidth = $0
            }
            // How far the history is scrolled, and how far it can go: the prompt box's growth moves it by as much.
            .onScrollGeometryChange(for: ScrollSpot.self) { geometry in
                ScrollSpot(
                    offset: geometry.contentOffset.y,
                    bottom: geometry.contentSize.height + geometry.contentInsets.bottom
                        - geometry.containerSize.height)
            } action: { _, spot in
                scrolled = spot
            }
            .scrollPosition($position)
            // The prompt box grows or shrinks over the history's bottom edge (by its measured height, whatever the
            // scroll view makes of the inset): the history moves by as much, wherever it's scrolled, so what was just
            // above the box stays there and the box never covers the lines being read. At the bottom it stays at the
            // bottom.
            .onChange(of: boxHeight) { old, new in
                let delta = new - old
                guard delta != 0, old > 0 else { return }
                let atBottom = scrolled.bottom - scrolled.offset <= 2
                if atBottom {
                    // Once the layout took the new inset in.
                    Task { @MainActor in proxy.scrollTo("bottom", anchor: .bottom) }
                } else {
                    position.scrollTo(y: max(scrolled.offset + delta, 0))
                }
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
                PromptBox(
                    store: store, draft: draft, images: attachments,
                    placeholder: isWorking ? "Steer or follow up…" : "Message",
                    send: .live(
                        working: isWorking, send: { mode, text in send(mode, text) },
                        abort: { Task { await store.abort(session) } })
                ) {
                    ModelControls(
                        store: store, source: .live(session), choice: .defaults,
                        current: (model?.state?.model, model?.state?.thinkingLevel)
                    ) { choice in change(choice) }
                }
            }
            .padding(.horizontal)
            // Lined up with the history's cards: a scroll bar that takes room (the Mac's, with a mouse) narrows them.
            .padding(.trailing, scroller)
            .padding(.vertical, theme.space.s)
            .background(theme.base.opacity(0.94))
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                boxHeight = $0
            }
        }
        // Its bindings while focus is in it.
        .keymapContext(.conversation)
        .onChange(of: hostDraft?.text) { _, text in draft.follow(text) }
        .onChange(of: hostDraft?.images) { _, images in attachments.follow(images) }
        // Watching is driven by the selection in RootView, not by this view's lifecycle: on iPhone the split view
        // reports the detail as gone right after showing it (onDisappear, task cancellation), while it stays visible.
    }

    /// How far the history is scrolled from its top, and the furthest it can go.
    private struct ScrollSpot: Equatable {
        let offset: CGFloat
        let bottom: CGFloat
    }

    /// The width a scroll bar takes beside the history (none when it floats over it).
    private var scroller: CGFloat { max(scrollWidth - contentWidth, 0) }

    private var isWorking: Bool {
        switch model?.state?.status ?? live?.status ?? .idle {
        case .working, .needsInput: true
        case .idle, .stopping: false
        }
    }

    /// A model or level picked in the box: the pi uses it from its next turn, and the state shows it.
    private func change(_ choice: ModelChoice) {
        let current = model?.state
        Task {
            if let ref = choice.model, ref != current?.model?.ref {
                _ = await store.setModel(session, ref)
            } else if let level = choice.thinking, level != current?.thinkingLevel {
                _ = await store.setThinking(session, level)
            }
        }
    }

    private func send(_ mode: SendMode, _ text: String) {
        // The store keeps it until the daemon confirms it, re-sending after a reconnect. The host drops the draft when
        // the message is sent; the box empties now, and saves that so it follows the host's copy again.
        // The images go with it: the host reads them from the draft when it sends, and drops them with it.
        let images = attachments.attached.count
        store.send(session, text: text, mode: mode, draft: images > 0 ? draft.key : nil, images: images)
        attachments.follow(nil)
        draft.edit("")
        // With images, the host drops the draft itself once it sent them; saving the emptied text now would delete
        // the draft, and its images with it, before the message reads them.
        guard images == 0 else { return }
        let draft = draft
        Task { await draft.commit() }
    }
}
