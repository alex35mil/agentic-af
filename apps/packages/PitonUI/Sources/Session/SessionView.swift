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
    /// The history's width and its content's: what a scroll bar takes between them.
    @State private var scrollWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    /// The history's scroll position: moved as the box resizes, so its bottom edge stays put.
    @State private var position = ScrollPosition()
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
        // The history above the box, not under it: the box's growth shrinks the history's frame, and the history keeps
        // its bottom edge where it was (scrolled by as much as its height changed), wherever it's scrolled, so what was just
        // above the box stays just above it.
        VStack(spacing: 0) {
            history
            box
        }
        // Its bindings while focus is in it.
        .keymapContext(.conversation)
        .onChange(of: hostDraft?.text) { _, text in draft.follow(text) }
        .onChange(of: hostDraft?.images) { _, images in attachments.follow(images) }
        // Watching is driven by the selection in RootView, not by this view's lifecycle: on iPhone the split view
        // reports the detail as gone right after showing it (onDisappear, task cancellation), while it stays visible.
    }

    private var history: some View {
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
            // Its frame shrinks or grows with the box below it: the bottom edge's content stays put.
            // `.defaultScrollAnchor(.bottom, for: .sizeChanges)` doesn't keep the bottom edge when the frame itself
            // shrinks (checked in an AppKit probe: the visible area loses its bottom rows); scrolling by the height's
            // change does, at the bottom and scrolled up, growing and shrinking.
            // `contentOffset` counts the window toolbar's top inset (it's negative at the very top) while
            // `scrollTo(y:)` is in content space: the inset is added back, or every correction lands that much short
            // (the toolbar's height; a probe without a toolbar missed it).
            .onScrollGeometryChange(for: ScrollSpot.self) { geometry in
                ScrollSpot(
                    offset: geometry.contentOffset.y, visible: geometry.containerSize.height,
                    content: geometry.contentSize.height, insetTop: geometry.contentInsets.top,
                    insetBottom: geometry.contentInsets.bottom)
            } action: { old, new in
                guard old.visible != new.visible, old.visible > 0 else { return }
                // Only a history taller than its frame has a bottom edge to keep; a short one rests at its top, and
                // scrolling it anyway fed back into layout until AppKit gave up on the window (a crash on a new
                // session's two items). The same when the scroll is already where it'd go.
                let furthest = new.content - (new.visible - new.insetTop - new.insetBottom)
                guard furthest > 0 else { return }
                let target = min(max(old.offset + old.insetTop + old.visible - new.visible, 0), furthest)
                guard abs(target - (new.offset + new.insetTop)) >= 1 else { return }
                position.scrollTo(y: target)
            }
            .scrollPosition($position)
            .scrollContentBackground(.hidden)
            .background(GridBackground())
            .onChange(of: model?.seq) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: store.outbox(for: session).count) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private var box: some View {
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
    }

    /// Where the history is scrolled, how tall its visible part is, and how tall its content.
    private struct ScrollSpot: Equatable {
        let offset: CGFloat
        let visible: CGFloat
        let content: CGFloat
        let insetTop: CGFloat
        let insetBottom: CGFloat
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
