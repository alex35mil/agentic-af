import PitonKit
import SwiftUI

/// One session: a live one's conversation; otherwise its state (`SessionStateView`): its progress, a failure, or
/// Resume.
public struct SessionView: View {
    let store: Store
    let session: SessionKey
    @Environment(ActionHandler.self) private var actions
    @Environment(\.imageLibraries) private var images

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
                ConversationView(
                    store: store, session: session, draft: entry?.draft,
                    images: images?.library(for: session) ?? ImageLibrary(store: store))
            }
        }
        .navigationTitle(entry?.displayTitle ?? "Session")
        #if os(iOS)
            // Inline: a large title stays over the conversation's top and never collapses, since the conversation's scroll view
            // isn't the one the navigation bar tracks.
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            // Everything that can be done to the session, in one menu.
            ToolbarItem(placement: .primaryAction) {
                if let entry {
                    Menu {
                        #if os(iOS)
                            // Here, not in `SessionMenuItems`: the list's rows show those too, for a session that
                            // may not be on screen. Only beside a conversation: a centered screen has no panel. The Mac's
                            // panel is always shown.
                            if entry.live != nil {
                                Button("Context", systemImage: "sidebar.right") {
                                    withAnimation(.easeOut(duration: 0.2)) { actions.contextShown = true }
                                }
                                Divider()
                            }
                        #endif
                        SessionMenuItems(store: store, session: entry)
                    } label: {
                        Label("Session", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
    }
}

/// A live session: the conversation, pending dialogs, and the prompt box.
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
    /// The conversation's scroll position: the only way the app scrolls it, as `scroll` says.
    @State private var position = ScrollPosition()
    /// Where the scroll view starts: at its end, or at the entry of the spot it opens at. Starting at the end, the entry
    /// sits among heights the lazy stack only estimated for rows it hasn't drawn, and a scroll to it lands where the
    /// estimates put it, with the entry never laid out (a bench probe: 900 pt off, out of view; the Mac's log: opened at
    /// the end). Starting at the entry lays it out at once.
    @State private var start: ScrollStart
    /// The scroll view's identity: made again, starting at the entry, when the spot's entry is found after it started.
    @State private var scrollView = 0
    /// Who moves the conversation: it follows the newest items at its end, or stays where the user scrolled it. A session
    /// the user left reading opens hidden at that spot; one the store kept otherwise opens following, at once; one
    /// opened for the first time opens hidden until it settles.
    @State private var scroll: ConversationScroll
    /// The opening conversation's two waits to show it: its geometry resting, and the deadline after the snapshot.
    @State private var opening = OpeningTimers()
    /// Where each entry is in the conversation's content, as it last laid out.
    @State private var frames = EntryFrames()
    /// The `scroll` log's lines about the reading spot.
    @State private var trace = SpotTrace()
    /// A line of the conversation's text, measured: a keyboard step's unit.
    @State private var line: CGFloat = 20
    /// The prompt box's top, in global coordinates (0 until measured): a drag from the history that reaches it hides the
    /// on-screen keyboard.
    @State private var boxTop: CGFloat = 0
    @Environment(ActionHandler.self) private var actions
    @Environment(\.typography) private var typography
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var width
    #endif
    /// The session's images, fetched once while the store keeps the session (`ImageLibraries`).
    let images: ImageLibrary

    init(store: Store, session: SessionKey, draft: SessionDraft?, images: ImageLibrary) {
        self.store = store
        self.session = session
        self.hostDraft = draft
        let box = PromptDraft(
            store: store, target: .session(session), key: draft?.key ?? UUID().uuidString, existing: draft?.text)
        _draft = State(initialValue: box)
        _attachments = State(initialValue: DraftImages(store: store, draft: box, attached: draft?.images ?? []))
        self.images = images
        let start: ConversationScroll.Start =
            if let saved = store.readingSpots[session] { .spot(saved) } else if store.models[session] == nil {
                .opening
            } else { .following }
        _scroll = State(initialValue: ConversationScroll(start: start))
        // A kept model has the spot's entry already: the scroll view starts there.
        let entry: ItemID? =
            switch (start, store.models[session].map { model in { model.locate($0) } }) {
            case (.spot(let saved), let locate?):
                switch locate(saved) {
                case .found(let entry): entry
                case .older, .missing: nil
                }
            case (.spot, nil), (.opening, _), (.following, _): nil
            }
        if let entry {
            _start = State(initialValue: .entry(entry))
            _position = State(initialValue: ScrollPosition(id: entry, anchor: .top))
        } else {
            _start = State(initialValue: .end)
        }
    }

    private var model: SessionModel? { store.models[session] }
    private var live: LiveSession? { store.sessions.first { $0.key == session }?.live }

    var body: some View {
        // The box over the conversation's bottom (a safe-area inset), so the conversation shows through around it: the conversation's
        // visible part ends at the box's top and shrinks as the box grows. Following, the conversation stays at its end;
        // scrolled up, it keeps its bottom edge where it was, so what was just above the box stays just above it
        // (`ConversationScroll`; checked in an AppKit probe with the box as an inset).
        conversation
            .safeAreaInset(edge: .bottom, spacing: 0) { box }
            .background(GridBackground())
            // Its bindings while focus is in it.
            .keymapContext(.conversation)
            // The host's draft, under whichever device's box made it: the box joins it (`PromptDraft.follow`).
            .onChange(of: hostDraft.map { HostDraft(key: $0.key, text: $0.text) }) { _, host in
                draft.follow(session: host)
            }
            .onChange(of: hostDraft?.images) { _, images in attachments.follow(images) }
            // The keys' moves, from anywhere in the window while this conversation is on screen.
            .onChange(of: actions.scrollRequest) { _, request in
                if let request { move(request.move) }
            }
        // Watching is driven by the selection in RootView, not by this view's lifecycle: on iPhone the split view
        // reports the detail as gone right after showing it (onDisappear, task cancellation), while it stays visible.
    }

    private var conversation: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Self.entrySpacing) {
                if let model {
                    ForEach(model.entries) { entry in
                        EntryView(
                            entry: entry, turnCopy: model.turnCopies[entry.id], store: store, session: session,
                            images: images
                        )
                        .id(entry.id)
                        // Where it is in the content: reading spots are read from these, and placed by them.
                        // Content-space frames change only on layout, not as the conversation scrolls.
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .named(Self.content))
                        } action: {
                            frame in
                            frames.frames[entry.id] = frame
                            frames.laidOut = true
                            if let spot = scroll.placing, spot.entry == entry.id {
                                trace.placed(session: session, spot: spot, frame: frame, metrics: scroll.metrics)
                                handle(.entry(entry.id, top: frame.minY, bottom: frame.maxY))
                            }
                        }
                        // Out of the lazy stack: its frame goes stale as entries around it change.
                        .onDisappear { frames.frames[entry.id] = nil }
                    }
                }
                // What waits for the agent, until it's delivered: editable, removable, switchable.
                if let queue = model?.state?.queue, !queue.messages.isEmpty {
                    QueuedMessagesView(
                        queue: queue, markdown: model?.queuedMarkdown ?? [:], session: session, images: images,
                        highlighter: CodeHighlighter(store), change: { change($0) }, edit: { open($0) })
                }
                // What pi is doing now: a compaction (also one inside a run) says so over the run's verb.
                if let compaction = model?.state?.compaction {
                    ActiveCompactionView(compaction: compaction)
                } else if let run = model?.state?.run {
                    ActiveRunView(run: run)
                }
            }
            // The same inset as the box's band on the sides and below, so the cards and the box line up. None above: the
            // first card starts where the conversation's area does, level with the context panel's first box, which
            // has none either; a top inset inside the scroll content scrolled away and left them misaligned.
            .padding(.horizontal, theme.space.l)
            .padding(.bottom, theme.space.l)
            // The scroll view spans the conversation's area, so it scrolls with the pointer anywhere in it; the cards
            // keep to the column, as the box does.
            .inConversationColumn()
            // The content's own space: the scroll view's content starts here, so a frame in it is a content y.
            .coordinateSpace(.named(Self.content))
            // A line of the conversation's text, as a keyboard step: measured, as the theme's font and spacing make it.
            .background(alignment: .topLeading) {
                // Read here, on the main actor: the geometry closure isn't.
                let spacing = theme.lineSpacing
                Text("Line").font(typography.content()).lineSpacing(spacing).hidden()
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height + spacing
                    } action: {
                        line = $0
                    }
                    .accessibilityHidden(true)
            }
            // An expanded tool block takes at most part of what shows of the conversation.
            .environment(\.conversationHeight, scroll.metrics?.visible)
        }
        .id(scrollView)
        // No scroll bar, whatever the pointing device: with a mouse connected, the Mac's scroll bars are always shown
        // and take room, a bar down the middle of the window beside a centered column. The ↓ button above the box
        // takes the conversation back to its end.
        .scrollIndicators(.never)
        // Its first frame at the end: a kept session shows at once, with no hidden wait to get there. Not when it starts
        // at a spot's entry.
        .defaultScrollAnchor(start.anchor, for: .initialOffset)

        // Every scroll the app makes goes through `scroll` (`ConversationScroll`), one state for who moves the conversation:
        // following its end, the user scrolling, or the user reading away from it. Its geometry and the user's scroll
        // phase are its inputs; a command it returns is applied to the one `position`. Two scrollers that each decided
        // on their own (a jump to a bottom marker on every change, and keeping the bottom edge as the box resized) fought:
        // a session opened short of its end, and a working session pulled the reader back down.
        // `contentOffset` counts the window toolbar's top inset (negative at the very top) while `scrollTo(y:)` is in
        // content space: `ScrollMetrics` keeps both, and the machine adds the inset back.
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            ScrollMetrics(
                offset: geometry.contentOffset.y, visible: geometry.containerSize.height,
                content: geometry.contentSize.height, insetTop: geometry.contentInsets.top,
                insetBottom: geometry.contentInsets.bottom)
        } action: { _, new in
            handle(.geometry(new))
            // A spot being placed: is it there now? Its entry reports only when it lays out, not when the scroll moves.
            // Not before the stack laid out after the change: until then its frame is the old layout's.
            if let spot = scroll.placing, frames.laidOut, let frame = frames.frames[spot.entry] {
                handle(.entry(spot.entry, top: frame.minY, bottom: frame.maxY))
            }
            // Hidden, it shows once the geometry rests; shown with a spot still reaching past the content, the wait for
            // it ends there too.
            let waits: Bool =
                switch scroll.placement {
                case .reaching?: true
                case .seeking?, nil: !scroll.shows
                }
            if model != nil, waits { opening.rested { handle(.settled) } }
        }
        // Whether there's older history to load: the snapshot says, and each page after it.
        .onChange(of: model?.hasMore, initial: true) { _, more in
            if let more { handle(.hasEarlier(more)) }
        }
        // Opening at a saved spot: where its item is, as the model comes and as each page toward it lands.
        .onChange(of: model?.entries.first?.id, initial: true) { locate() }
        // The scroll to a spot's entry, sent again until the entry reports from within the view: iOS drops one sent
        // while the compact split view pushes the conversation (a probe: dropped at appear, landing ~40 ms later).
        .onChange(of: scroll.placement, initial: true) { _, placement in
            switch placement {
            case .seeking(let spot)?:
                startAt(spot.entry)
                opening.retrying { handle(.retry) }
            case .reaching?, nil: opening.stopRetrying()
            }
        }
        // Items went in above (a page of older history): what was at the visible top stays there. The frames are still
        // the last layout's when this runs (checked in an AppKit probe), so the spot is the one the user saw.
        .onChange(of: model?.entries.first?.id) { old, new in
            // Older ids only: a reset's new items have higher ids, and replace the old ones rather than go above them.
            guard let old, let new, new < old, let spot = frames.spot(at: scroll.metrics?.position) else { return }
            frames.laidOut = false
            handle(.itemsAbove(spot))
        }
        // At most 1 s after the snapshot, whatever it does: a session streaming faster than every 300 ms never rests,
        // and it shows then, following its end as any following conversation does.
        .onChange(of: model == nil, initial: true) { _, missing in
            guard !missing, !scroll.shows else { return }
            // The items are here: to the target again (a spot's entry wasn't there to scroll to before).
            handle(.appear)
            // Where the spot is, even in an empty snapshot (no first entry to change): there, it's missing.
            locate()
            startOpeningWaits()
        }
        // A spot found after pages loaded toward it: the waits start once its entry is being placed.
        .onChange(of: scroll.searching == nil) { _, found in
            if found, model != nil, !scroll.shows { startOpeningWaits() }
        }
        .opacity(scroll.shows ? 1 : 0)
        // Until the snapshot comes, the spinner shows over the hidden conversation, centered in the column like the box: the
        // scroll view spans the whole area, whose center isn't the column's.
        .overlay {
            if model == nil { PitonSpinner(.standalone, label: "Loading").inConversationColumn() }
        }
        // While older history loads, a spinner over the conversation's top: an overlay, so it doesn't push the content.
        .overlay(alignment: .top) {
            switch scroll.history {
            case .loading:
                PitonSpinner(.inline, label: "Loading earlier messages").padding(.top, theme.space.s)
                    .inConversationColumn()
            case .none, .available, .failed:
                EmptyView()
            }
        }
        // The user's own scroll (a wheel, a trackpad, a drag, its momentum): only they move it meanwhile, and where it
        // comes to rest decides whether it follows again (at the end) or stays (away from it).
        .onScrollPhaseChange { _, phase in
            switch phase {
            case .idle: handle(.userIdle)
            case .tracking, .interacting, .decelerating: handle(.userScrolling)
            // The app's own animated scroll.
            case .animating: break
            @unknown default: break
            }
        }
        .scrollPosition($position)
        .scrollContentBackground(.hidden)
        // On iOS, a tap on the history, or a drag from it that reaches the box, hides the on-screen keyboard (not with a
        // hardware keyboard).
        .dismissesKeyboard(below: boxTop)
        .animation(.easeInOut(duration: 0.15), value: scroll.offersBottom)
        // Opening goes to its target (hidden until it settles), and sending a message follows the conversation.
        .onAppear { handle(.appear) }
        .onChange(of: store.outbox(for: session).count) { old, new in
            if new > old { handle(.follow) }
        }
    }

    /// One event into the conversation's scroll state; the command it returns is applied. A change of mode is logged (the
    /// `scroll` category, at debug), so a session that opens short of its end can be traced.
    private func handle(_ event: ConversationScroll.Event) {
        let before = scroll.mode
        let command = scroll.handle(event)
        apply(command)
        save()
        guard scroll.mode != before || command != nil else { return }
        let at =
            scroll.metrics.map { "position=\(Int($0.offset + $0.insetTop)) end=\(Int($0.furthest))" } ?? "no geometry"
        AppLogging.shared.record(
            "conversation session=\(session) \(event.name) \(before) -> \(scroll.mode) command=\(command.map { "\($0)" } ?? "none") \(at)",
            category: "scroll")
    }

    private func apply(_ command: ConversationScrollCommand?) {
        switch command {
        case .toBottom?: position.scrollTo(edge: .bottom)
        case .to(let y)?: position.scrollTo(y: y)
        case .toEntry(let id)?:
            trace.seek(session: session, entry: id, frame: frames.frames[id], metrics: scroll.metrics)
            position.scrollTo(id: id, anchor: .top)
        case .loadEarlier?:
            Task {
                let load = await store.loadEarlier(session)
                handle(.loadedEarlier(load))
                // A page toward the spot opened at: the model with it is here (it's published before the reply returns).
                locate()
            }
        case nil: break
        }
    }

    /// Keeps where the user left the conversation for the session, as it changes: the spot while reading, none while
    /// following. Not on disappearing: on the iPhone the split view reports the detail as gone while it's still shown.
    private func save() {
        switch scroll.saving {
        case .unchanged: break
        case .following: store.readingSpots[session] = nil
        case .reading:
            guard let view = model?.resumePoint?.view, let spot = frames.spot(at: scroll.metrics?.position) else {
                return
            }
            let saved = SavedSpot(view: view, spot: spot)
            guard store.readingSpots[session] != saved else { return }
            store.readingSpots[session] = saved
            trace.saved(session: session, spot: spot, frame: frames.frames[spot.entry], metrics: scroll.metrics)
        }
    }

    /// An opening conversation about to seek its spot's entry starts its scroll view there, made again if it started
    /// elsewhere (the entry was found once the snapshot or a page came). Hidden meanwhile, so nothing shows the change.
    /// Only while it opens: a spot placed later (a page above, a keyboard reveal) scrolls in the view it's in.
    private func startAt(_ entry: ItemID) {
        guard !scroll.shows, start != .entry(entry) else { return }
        start = .entry(entry)
        position = ScrollPosition(id: entry, anchor: .top)
        frames = EntryFrames()
        scrollView += 1
    }

    /// While the conversation looks for the spot it opens at: where the spot's item is in the model now.
    private func locate() {
        guard let saved = scroll.searching, let model, model.resumePoint != nil else { return }
        handle(.located(model.locate(saved)))
    }

    /// The opening's waits to show it, once it has what it shows (not while it loads pages toward its spot).
    private func startOpeningWaits() {
        guard scroll.searching == nil else { return }
        opening.deadline { handle(.settled) }
        opening.rested { handle(.settled) }
    }

    /// A move the keys asked for, as the conversation's state takes it.
    private func move(_ request: ScrollRequest.Move) {
        let move: ConversationMove? =
            switch request {
            case .lines(let count): .by(points: CGFloat(count) * line)
            case .bottom: .bottom
            case .firstResponse: model?.entries.latestResponses.first.map(ConversationMove.reveal)
            case .lastResponse: model?.entries.latestResponses.last.map(ConversationMove.reveal)
            }
        guard let move else { return }
        let top: CGFloat? =
            switch move {
            case .reveal(let id): frames.frames[id]?.minY
            case .by, .bottom: nil
            }
        handle(.move(move, entryTop: top))
    }

    /// The conversation's content coordinate space.
    /// A constant, so the geometry closures (which aren't on the main actor) can read it.
    nonisolated private static let content = "conversation.content"

    /// The room between the conversation's entries.
    static let entrySpacing: CGFloat = 14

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
                DialogCard(dialog: dialog, diff: { try await store.fileReview(session, dialog: dialog.id) }) { answer in
                    Task { await store.answer(session, dialog: dialog.id, with: answer) }
                }
            }
            // Its own view, its inputs the session and its draft: this view redraws as the conversation scrolls (the
            // scroll state is its), and the box's text field was laid out again each time (`piton-bench --draft`).
            LiveBox(store: store, session: session, draft: draft, attachments: attachments)
                // Above the box, as far above it as the send button is inside it (`prompt.padding`): shown while the user
                // reads away from the end. On the box's own surface and outline, quieter than the conversation's buttons. An
                // overlay of the box, so it takes no room.
                .overlay(alignment: bottomButton.alignment) {
                    if scroll.offersBottom {
                        let pad = theme.length("prompt.padding")
                        Button("Scroll to Bottom", systemImage: "arrow.down") { handle(.follow) }
                            .buttonStyle(PromptControl(kind: .floatingIcon))
                            .help("Scroll to the bottom")
                            .offset(x: bottomButton.inset(pad), y: -(theme.length("prompt.control.height") + pad))
                            .transition(.opacity)
                    }
                }
        }
        .padding(.horizontal, theme.space.l)
        // Lined up with the conversation's cards: the same column in the same area.
        .inConversationColumn()
        // Room below only. Nothing behind the box but the screen's canvas: the conversation shows through around it. A band
        // of its own never matched the canvas, its grid lines included, whatever its tint.
        .padding(.bottom, theme.space.s)
        .onGeometryChange(for: CGFloat.self) {
            $0.frame(in: .global).minY
        } action: {
            boxTop = $0
        }
    }

    /// Where the ↓ button sits across the box, by the window's width, as the app's layout goes (`RemoteRoot`):
    /// compact (the iPhone, a narrow iPad window) centered, under the thumb; regular (the Mac, an iPad) in line with the
    /// send button.
    private var bottomButton: BottomButtonPlacement {
        #if os(iOS)
            switch width {
            case .compact?: .centered
            case .regular?, nil: .bySend
            @unknown default: .bySend
            }
        #else
            .bySend
        #endif
    }

    private enum BottomButtonPlacement {
        case centered
        case bySend

        var alignment: Alignment {
            switch self {
            case .centered: .top
            case .bySend: .topTrailing
            }
        }

        /// How far in from the box's trailing edge: the send button's inset, or none when centered.
        func inset(_ pad: CGFloat) -> CGFloat {
            switch self {
            case .centered: 0
            case .bySend: -pad
            }
        }
    }

    private var queue: QueueActions {
        QueueActions(store: store, session: session, draft: draft, attachments: attachments)
    }

    private func open(_ message: QueuedMessage) { queue.open(message) }

    private func change(_ change: QueueChange) { queue.change(change) }
}

/// A live session's prompt box: its text and images, sending, the queued message open in it, and its model controls.
/// A view of its own, so what it reads is the session's state and its draft, never the conversation's scroll state: the
/// conversation's view redraws as it scrolls, and the box's text field, built again each time, laid out again
/// (`piton-bench --draft`). Its height still reaches the conversation, through the safe-area inset it sits in.
private struct LiveBox: View {
    let store: Store
    let session: SessionKey
    let draft: PromptDraft
    let attachments: DraftImages

    private var model: SessionModel? { store.models[session] }
    private var queue: QueueActions {
        QueueActions(store: store, session: session, draft: draft, attachments: attachments)
    }

    var body: some View {
        PromptBox(
            store: store, draft: draft, images: attachments,
            placeholder: isWorking ? "Steer or follow up…" : "Message",
            send: .live(
                working: isWorking, send: { mode, text in send(mode, text) },
                abort: { Task { await store.abort(session) } },
                editing: editing.map { message in
                    QueueEditing(lane: message.lane) { queue.change(.cancelEdit(draft: draft.key)) }
                },
                // The queued message closest to the box: the last one shown that can still change.
                editLast: model?.state?.queue.messages.last(where: \.changeable).map { message in
                    { queue.open(message) }
                }),
            unsent: UnsentMessages(
                messages: store.outbox(for: session), edit: { message in takeBack(message) },
                delete: { message in delete(message) })
        ) {
            ModelControls(
                store: store, source: .live(session), choice: .defaults,
                current: (model?.state?.model, model?.state?.thinkingLevel)
            ) { choice in change(choice) }
        }
    }

    /// An unsent message back into the box (Edit): its text, and its images, still in the box's draft (on the host, or
    /// waiting on this device). The box is empty: it's offered only then.
    private func takeBack(_ message: Store.Outgoing) {
        guard store.withdraw(message.id, for: .edit) != nil else { return }
        if message.draft != nil {
            attachments.follow(store.sessions.first { $0.key == session }?.draft?.images)
            attachments.restore()
        }
        draft.edit(message.text)
        let draft = draft
        Task { await draft.commit() }
    }

    /// Drops an unsent message and its images (Delete). A box sent with images left its text on the host, for the host
    /// to drop with the message: the box saves what it shows now (empty, or typed since), so the text doesn't come back.
    private func delete(_ message: Store.Outgoing) {
        guard store.withdraw(message.id, for: .delete) != nil, message.draft == draft.key else { return }
        let draft = draft
        Task { await draft.commit() }
    }

    /// The queued message open in the prompt box, as the state shows it.
    private var editing: QueuedMessage? {
        model?.state?.queue.messages.first { $0.state == .editing }
    }

    private var isWorking: Bool {
        let live = store.sessions.first { $0.key == session }?.live
        switch model?.state?.status ?? live?.status ?? .idle {
        case .working, .needsInput: return true
        case .idle, .stopping: return false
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
        // A queued message open in the box is saved as edited, in its place and lane; the box gets back what it had.
        if editing != nil {
            let draft = draft
            let queue = queue
            Task {
                await draft.commit()
                switch await store.saveEdit(session, text: text, draft: draft.key) {
                case .edited(let box)?: await queue.apply(.box(box))
                case .delivered?, nil: break
                }
            }
            return
        }
        // The store keeps it until the daemon confirms it, re-sending after a reconnect. The host drops the draft when
        // the message is sent; the box empties now, and saves that so it follows the host's copy again.
        // The images go with it: the host reads them from the draft when it sends, and drops them with it. Images still
        // on their way count too: the message goes after their uploads, in the store's queue.
        let images = attachments.attached.map(\.id) + attachments.waiting.map(\.id)
        store.send(session, text: text, mode: mode, draft: images.isEmpty ? nil : draft.key, images: images)
        attachments.cleared()
        attachments.sent()
        draft.sent()
        draft.edit("")
        // With images, the host drops the draft itself once it sent them; saving the emptied text now would delete
        // the draft, and its images with it, before the message reads them.
        guard images.isEmpty else { return }
        let draft = draft
        Task { await draft.commit() }
    }
}

/// Changes to a session's queue from its conversation (a queued message's menu) and its prompt box (Esc, ↑, Cancel):
/// opening one in the box, a change, and putting what the daemon answers in the box.
@MainActor
private struct QueueActions {
    let store: Store
    let session: SessionKey
    let draft: PromptDraft
    let attachments: DraftImages

    /// Opens a queued message in the prompt box: what the box had comes back when the edit ends. Text typed here and not
    /// saved yet is saved first, so it's what comes back.
    func open(_ message: QueuedMessage) {
        Task {
            await draft.commit()
            await apply(store.changeQueue(session, .edit(message.id, draft: draft.key)))
        }
    }

    func change(_ change: QueueChange) {
        Task { await apply(store.changeQueue(session, change)) }
    }

    /// A queue change's outcome: the box shows what the daemon put in it, or the refusal.
    func apply(_ outcome: QueueOutcome?) async {
        switch outcome {
        case .box(let host)?:
            draft.follow(session: host.map { HostDraft(key: $0.key, text: $0.text) })
            attachments.follow(host?.images)
        case .refused(_, let message)?:
            store.lastError = message
        case .done?, nil:
            break
        }
    }
}

/// Where a conversation's scroll view starts.
private enum ScrollStart: Equatable {
    /// Its end, as a conversation opened for the first time or kept following does.
    case end
    /// The entry of the spot it opens at.
    case entry(ItemID)

    var anchor: UnitPoint? {
        switch self {
        case .end: .bottom
        case .entry: nil
        }
    }
}

/// The `scroll` log's lines about the reading spot (debug): when it's saved, each scroll to its entry, and when its entry
/// reports while it's placed, so a return that misses says which step did. A reference, so logging never redraws.
@MainActor
private final class SpotTrace {
    /// Scrolls to the entry since the last spot was placed: the first and every fifth are logged, the resends being 30 ms
    /// apart and the log keeping at most 20 lines a second.
    private var seeks = 0

    func saved(session: SessionKey, spot: ReadingSpot, frame: CGRect?, metrics: ScrollMetrics?) {
        record(
            "spot saved session=\(session) entry=\(spot.entry) offset=\(Int(spot.offset)) top=\(Self.top(frame)) \(Self.at(metrics))"
        )
    }

    func seek(session: SessionKey, entry: ItemID, frame: CGRect?, metrics: ScrollMetrics?) {
        seeks += 1
        guard seeks == 1 || seeks % 5 == 0 else { return }
        record(
            "spot seek session=\(session) entry=\(entry) count=\(seeks) frame=\(frame.map { "\(Int($0.minY))..\(Int($0.maxY))" } ?? "none") \(Self.at(metrics))"
        )
    }

    func placed(session: SessionKey, spot: ReadingSpot, frame: CGRect, metrics: ScrollMetrics?) {
        seeks = 0
        record(
            "spot placed session=\(session) entry=\(spot.entry) top=\(Int(frame.minY)) target=\(Int(frame.minY + spot.offset)) \(Self.at(metrics))"
        )
    }

    private func record(_ line: String) { AppLogging.shared.record(line, category: "scroll") }

    private static func top(_ frame: CGRect?) -> String { frame.map { "\(Int($0.minY))" } ?? "none" }

    private static func at(_ metrics: ScrollMetrics?) -> String {
        metrics.map { "position=\(Int($0.position)) content=\(Int($0.content)) visible=\(Int($0.visible))" }
            ?? "no geometry"
    }
}

/// Where each entry is in the conversation's content, as it last laid out: a reference, so recording a frame never
/// redraws the conversation.
@MainActor
private final class EntryFrames {
    var frames: [ItemID: CGRect] = [:]
    /// False from items going in above until an entry reports its frame again: until then the frames are the layout's
    /// from before.
    var laidOut = true

    /// The entry at content `y` (the first whose bottom is below it, so the gap above an entry counts as its), and how far
    /// into it `y` is.
    func spot(at y: CGFloat?) -> ReadingSpot? {
        guard let y,
            let (id, frame) = frames.filter({ $0.value.maxY > y }).min(by: { $0.value.minY < $1.value.minY })
        else { return nil }
        return ReadingSpot(entry: id, offset: y - frame.minY)
    }
}

/// The opening conversation's waits to show it: its geometry resting 300 ms (each new geometry restarts it), and 1 s after
/// the snapshot whatever it does. In an AppKit probe switching between two sessions whose items measure 50–450 ms after
/// showing, 120 ms showed a couple of frames short of the end on every switch; 300 ms showed none.
///
/// Unstructured tasks, not `.task`: on the iPhone the split view reports the detail as gone right after showing it and
/// cancels its view tasks while it stays on screen, which left the conversation hidden for good (it never settled; seen in a
/// phone's log). Showing twice is harmless: `settled` does nothing once the conversation shows.
@MainActor
private final class OpeningTimers {
    private var rest: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    private var retry: Task<Void, Never>?

    /// A spot's entry is being sought: `tick` runs every 30 ms until `stopRetrying`, at most 2 s. The scroll to the entry
    /// is sent again each time, since iOS drops one sent while the compact split view pushes the conversation.
    func retrying(_ tick: @escaping @MainActor () -> Void) {
        guard retry == nil else { return }
        retry = Task { @MainActor in
            for _ in 0..<66 {
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return }
                tick()
            }
        }
    }

    func stopRetrying() {
        retry?.cancel()
        retry = nil
    }

    /// The geometry changed: `settled` runs once it has rested 300 ms.
    func rested(_ settled: @escaping @MainActor () -> Void) {
        rest?.cancel()
        rest = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            settled()
        }
    }

    /// The snapshot came: `settled` runs within 1 s, once.
    func deadline(_ settled: @escaping @MainActor () -> Void) {
        guard limit == nil else { return }
        limit = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            settled()
        }
    }

    deinit {
        rest?.cancel()
        limit?.cancel()
        retry?.cancel()
    }
}
