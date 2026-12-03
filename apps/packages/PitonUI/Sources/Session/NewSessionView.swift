import PitonKit
import SwiftUI

/// A session not created yet: the session view with no history, and the prompt box at the bottom with its model and
/// thinking level, where it runs, and sandbox or host. Its text is a draft once there's any (listed in the sidebar,
/// shown on every device). Submitting saves it and creates the session from it; `created` gets the session's key.
struct NewSessionView: View {
    @Environment(\.theme) private var theme
    let store: Store
    @State private var prompt: NewPrompt
    @State private var draft: PromptDraft
    @State private var images: DraftImages
    @State private var workers: [ProjectWorker] = []
    @State private var busy = false
    @Environment(ActionHandler.self) private var actions
    @State private var error: String?
    let created: (SessionKey) -> Void
    /// The prompt was sent as it opened: its owner marks it sent, so it isn't sent again.
    let sent: () -> Void
    @Environment(\.typography) private var typography

    init(
        store: Store, prompt: NewPrompt, sent: @escaping () -> Void = {},
        created: @escaping (SessionKey) -> Void
    ) {
        self.store = store
        self.created = created
        self.sent = sent
        _prompt = State(initialValue: prompt)
        let box = PromptDraft(
            store: store, target: prompt.session.target, key: prompt.id,
            existing: prompt.saved ? prompt.text : nil)
        // A prompt opened from a tracker item starts with its text, not yet saved.
        if !prompt.saved, !prompt.text.isEmpty { box.edit(prompt.text) }
        _draft = State(initialValue: box)
        let saved = store.drafts.first { $0.key == prompt.id }?.images ?? []
        _images = State(initialValue: DraftImages(store: store, draft: box, attached: saved))
    }

    /// The prompt keeps its draft key so the sidebar's draft and this view stay one.
    private var project: String { prompt.session.project }

    var body: some View {
        // The layout a session keeps until it's live (`SessionStateView`): its project at the top, what's happening in
        // the middle, the box at the bottom. Submitting shows the progress at once, before the host answers.
        VStack(alignment: .leading, spacing: 0) {
            SessionHeader(
                project: project, checkout: checkoutLabel, mode: prompt.session.mode, item: prompt.session.item
            )
            .padding()
            Group {
                if busy {
                    VStack(spacing: theme.space.m) {
                        Text(SessionStep.title.status)
                            .font(typography.content())
                            .foregroundStyle(theme.secondary)
                        PitonProgressBar(active: true).frame(maxWidth: 280)
                    }
                } else if let error {
                    Text(error)
                        .font(typography.content())
                        .foregroundStyle(theme.danger.fg)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .pitonCard(border: theme.danger.fg.opacity(0.6))
                        .frame(maxWidth: 520)
                }
            }
            .padding(theme.space.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(GridBackground())
        .safeAreaInset(edge: .bottom) {
            PromptBox(
                store: store, draft: draft, images: images, placeholder: "What should the agent do?",
                state: busy ? .disabled : .enabled,
                send: .first { text in Task { await submit(text) } }
            ) {
                ModelControls(store: store, source: .draft(listTarget), choice: prompt.session.choice) { choice in
                    var session = prompt.session
                    session.choice = choice
                    apply(session)
                }
                placement
                mode
            }
            .padding(.horizontal)
            .padding(.vertical, theme.space.s)
            .background(theme.base.opacity(0.94))
        }
        .navigationTitle("New session")
        .task { workers = (try? await store.projectWorkers(project)) ?? [] }
        // Sent as it opens (a tracker item's Start): the same submit the user would make, so a failure leaves the text
        // in the box with the error, to send again. Once only: `prompt` keeps its id across retargets.
        .task(id: prompt.id) {
            switch prompt.sending {
            case .now:
                sent()
                await submit(prompt.text)
            case .afterEditing:
                break
            }
        }
        // The host's copy of this prompt: submitted elsewhere, it's that session now; deleted or emptied elsewhere, the
        // box empties and keeps its project and choices.
        .onChange(of: hostState) { _, state in follow(state) }
    }

    /// What the host has for this prompt's key.
    private enum HostState: Equatable {
        case draft(text: String, images: [DraftImage])
        /// Submitted (here or on another device): the session it created.
        case session(SessionKey)
        case none
    }

    private var hostState: HostState {
        if let saved = store.drafts.first(where: { $0.key == draft.key }) {
            return .draft(text: saved.text, images: saved.images)
        }
        if let session = store.sessions.first(where: { $0.draft?.key == draft.key }) { return .session(session.key) }
        return .none
    }

    private func follow(_ state: HostState) {
        switch state {
        case .draft(let text, let saved):
            draft.follow(text)
            images.follow(saved)
        case .session(let key): created(key)
        case .none:
            draft.follow(nil)
            images.follow(nil)
        }
    }

    private var checkoutLabel: String {
        switch prompt.session.checkout {
        case .source: "source"
        case .newWorker: "new worker"
        case .worker(let name): name
        }
    }

    /// Where the model list comes from: the project and where it runs, whatever's chosen (a choice doesn't change the
    /// list, so the list isn't fetched again for one).
    private var listTarget: DraftTarget {
        var session = prompt.session
        session.choice = .defaults
        return session.target
    }

    /// Where it runs: a new worker (the default), the source checkout, or an existing worker.
    private var placement: some View {
        PitonPicker(
            selection: Binding(get: { prompt.session.checkout }, set: { retarget($0) }),
            options: [(CheckoutChoice.newWorker, "New worker"), (.source, "Source")]
                + workers.map { (CheckoutChoice.worker($0.name), $0.name) },
            systemImage: "arrow.triangle.branch")
    }

    /// Sandbox or host; host in the warning color, the one control that isn't neutral: it's a choice to notice.
    private var mode: some View {
        PitonPicker(
            selection: Binding(
                get: { prompt.session.mode },
                set: { mode in
                    var session = prompt.session
                    session.mode = mode
                    apply(session)
                }),
            options: [(LaunchMode.sandbox, "Sandbox"), (.host, "Host")],
            systemImage: prompt.session.mode == .sandbox ? "lock.shield" : "exclamationmark.shield",
            role: prompt.session.mode == .sandbox ? nil : .warning)
    }

    private func retarget(_ checkout: CheckoutChoice) {
        var session = prompt.session
        session.checkout = checkout
        apply(session)
    }

    private func apply(_ session: NewSession) {
        prompt.session = session
        let target = session.target
        // An image added from now on creates the draft for the new choices.
        images.target = target
        Task {
            await draft.retarget(target) { key, target in await store.retargetDraft(key: key, target: target) }
        }
    }

    /// Saves the text (so the draft exists), then creates the session from it. The box is disabled meanwhile; a failure
    /// enables it again with the text, and shows the error where the progress was.
    private func submit(_ text: String) async {
        busy = true
        defer { busy = false }
        error = nil
        draft.edit(text)
        // A draft with images exists on the host already; with only images, there's no text to save.
        await draft.commit()
        if let failure = draft.error {
            error = failure
            return
        }
        await create()
    }

    /// The project's trust question, over everything; trusted (or declined), the session is created.
    private func ask(_ needed: TrustNeeded) {
        actions.dialog = .trust(needed) { decision in
            actions.dialog = nil
            guard let decision else { return }
            Task {
                busy = true
                defer { busy = false }
                if await store.decideTrust(workspace: project, decision, grants: needed.grants) {
                    await create()
                } else {
                    error = store.lastError
                }
            }
        }
    }

    private func create() async {
        switch await store.createSession(draft: draft.key) {
        case .created(let entry)?: created(entry.key)
        case .trustNeeded(let needed)?: ask(needed)
        case nil: error = store.lastError
        }
    }
}
