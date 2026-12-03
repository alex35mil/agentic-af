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
    @State private var workers: [ProjectWorker] = []
    @State private var trust: TrustNeeded?
    @State private var busy = false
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
    }

    /// The prompt keeps its draft key so the sidebar's draft and this view stay one.
    private var project: String { prompt.session.project }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SectionLabel(
                    "\(URL(fileURLWithPath: project).lastPathComponent) \u{00b7} new session", color: theme.secondary)
                if let item = prompt.session.item {
                    Text([item.reference, item.title].compactMap { $0 }.joined(separator: " "))
                        .font(typography.data(.caption)).foregroundStyle(theme.dim)
                }
                if let error {
                    Text(error).font(typography.data(.caption)).foregroundStyle(theme.danger.fg)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .scrollContentBackground(.hidden)
        .background(GridBackground())
        .safeAreaInset(edge: .bottom) {
            PromptBox(
                draft: draft, placeholder: "What should the agent do?", state: busy ? .disabled : .enabled,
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
        .sheet(item: $trust) { needed in
            TrustQuestion(needed: needed) { decision in
                trust = nil
                guard let decision else { return }
                Task {
                    if await store.decideTrust(workspace: project, decision, grants: needed.grants) {
                        await create()
                    } else {
                        error = store.lastError
                    }
                }
            }
            .modalKeys()
        }
        .modalDismissal(isPresented: trust != nil) { trust = nil }
    }

    /// What the host has for this prompt's key.
    private enum HostState: Equatable {
        case draft(text: String)
        /// Submitted (here or on another device): the session it created.
        case session(SessionKey)
        case none
    }

    private var hostState: HostState {
        if let saved = store.drafts.first(where: { $0.key == draft.key }) { return .draft(text: saved.text) }
        if let session = store.sessions.first(where: { $0.draft?.key == draft.key }) { return .session(session.key) }
        return .none
    }

    private func follow(_ state: HostState) {
        switch state {
        case .draft(let text): draft.follow(text)
        case .session(let key): created(key)
        case .none: draft.follow(nil)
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
            systemImage: "arrow.triangle.branch", role: .quiet)
    }

    /// Sandbox or host; host in the warning color.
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
            role: prompt.session.mode == .sandbox ? .quiet : .warning)
    }

    private func retarget(_ checkout: CheckoutChoice) {
        var session = prompt.session
        session.checkout = checkout
        apply(session)
    }

    private func apply(_ session: NewSession) {
        prompt.session = session
        let target = session.target
        Task {
            await draft.retarget(target) { key, target in await store.retargetDraft(key: key, target: target) }
        }
    }

    /// Saves the text (so the draft exists), then creates the session from it.
    private func submit(_ text: String) async {
        busy = true
        defer { busy = false }
        draft.edit(text)
        await draft.commit()
        if let failure = draft.error {
            error = failure
            return
        }
        await create()
    }

    private func create() async {
        switch await store.createSession(draft: draft.key) {
        case .created(let entry)?: created(entry.key)
        case .trustNeeded(let needed)?: trust = needed
        case nil: error = store.lastError
        }
    }
}
