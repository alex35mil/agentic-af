import PitonKit
import SwiftUI

/// A session that isn't live: its project, checkout, and state centered where the conversation will be (`CreationProgress`,
/// `SessionHeader` above its status), and a first run's prompt box at the bottom. While a first run's steps run, its prompt stays in
/// the box, disabled; when they fail, it's enabled again with the text, and sending it retries, answering the failure's
/// question (approving a new worker's protected files, trusting the project) in a dialog first. Once the session is live,
/// its conversation takes over (`ConversationView`), with the same box in the same place.
struct SessionStateView: View {
    @Environment(\.theme) private var theme
    let store: Store
    let session: SessionEntry
    /// A first run's prompt box: its draft and images, disabled while the steps run.
    @State private var box: (draft: PromptDraft, images: DraftImages)?
    @Environment(\.typography) private var typography
    @Environment(ActionHandler.self) private var actions

    init(store: Store, session: SessionEntry) {
        self.store = store
        self.session = session
        switch session.state {
        case .creating(.first, _), .failed(.first, _, _, _):
            let draft = PromptDraft(
                store: store, target: .session(session.key), key: session.draft?.key ?? UUID().uuidString,
                existing: session.draft?.text)
            let images = DraftImages(store: store, draft: draft, attached: session.draft?.images ?? [])
            _box = State(initialValue: (draft, images))
        case .creating(.resume, _), .failed(.resume, _, _, _), .live, .stopped:
            _box = State(initialValue: nil)
        }
    }

    private var draft: PromptDraft? { box?.draft }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CreationProgress(store: store, session: session) { retry() }
            if let error = store.lastError {
                Text(error).font(typography.data(.caption)).foregroundStyle(theme.danger.fg).padding(.horizontal)
            }
        }
        // In the conversation column, where the conversation's items will be.
        .inConversationColumn()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(GridBackground())
        .safeAreaInset(edge: .bottom) {
            if let box {
                PromptBox(
                    store: store, draft: box.draft, images: box.images, placeholder: "Prompt", state: promptState,
                    send: .first { _ in retry() }
                ) {
                    ModelControls(store: store, source: .firstRun(session.key), choice: session.choice) { choice in
                        Task { _ = await store.choose(session.key, choice) }
                    }
                }
                .padding(.horizontal)
                .inConversationColumn()
                .padding(.vertical, theme.space.s)
            }
        }
        // The host's draft, under whichever device's box made it: the box joins it (`PromptDraft.follow`).
        .onChange(of: session.draft.map { HostDraft(key: $0.key, text: $0.text) }) { _, host in
            draft?.follow(session: host)
        }
        .onChange(of: session.draft?.images) { _, images in box?.images.follow(images) }
    }

    /// Disabled while the steps run; enabled once they failed, to edit and send again.
    private var promptState: PromptState {
        switch session.state {
        case .creating: .disabled
        case .failed, .live, .stopped: .enabled
        }
    }

    /// Retries the failed run: the box's text saved first, its question asked first when it has one.
    private func retry() {
        guard case .failed(_, _, let error, _) = session.state else { return }
        Task {
            if let draft { await draft.commit() }
            switch error {
            case .trustNeeded(let needed): askTrust(needed)
            case .worker(let files?): askApproval(files)
            case .title, .worker(nil), .launch, .prompt, .timedOut, .interrupted, .fileInUse:
                _ = await store.retry(session.key)
            }
        }
    }

    private func askTrust(_ needed: TrustNeeded) {
        let key = session.key
        let project = session.project
        actions.dialog = .trust(needed) { decision in
            actions.dialog = nil
            guard let decision else { return }
            Task {
                if await store.decideTrust(workspace: project, decision, grants: needed.grants) {
                    _ = await store.retry(key)
                }
            }
        }
    }

    /// A new worker's update changes protected files: approving them (that commit) retries.
    private func askApproval(_ files: ProtectedFilesUpdate) {
        let key = session.key
        let question = ProtectedFilesQuestion(files: files) { approved in
            actions.dialog = nil
            guard approved else { return }
            Task { _ = await store.retry(key, approve: files.target) }
        }
        actions.dialog = WindowDialog(question) { actions.dialog = nil }
    }
}

/// Asks to approve the protected files a new worker's update writes, which the sandbox can't: approving retries with
/// them. `answer` gets whether they're approved.
struct ProtectedFilesQuestion: View {
    let files: ProtectedFilesUpdate
    let answer: (Bool) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        PitonDialog(
            title: "Approve the protected files?",
            message: "Retrying writes these protected files in the new worker, which the sandbox can't write.",
            actions: [DialogAction(title: "Approve and Retry", primary: true) { answer(true) }],
            content: list
        ) { answer(false) }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            ForEach(files.files, id: \.self) { file in
                Text(file).font(theme.typography.data(.caption)).foregroundStyle(theme.text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The project a session (or a new one) is in, its checkout, the item it's for (`#472`), and "host" when it runs
/// outside the sandbox, on one line, centered: what a session screen shows above its status before its conversation (the
/// window's title has the item's title). Sandbox, the default, isn't named.
struct SessionHeader: View {
    let project: String
    let checkout: String
    let mode: LaunchMode
    let item: SessionItem?
    @Environment(\.theme) private var theme

    var body: some View {
        SectionLabel(parts.joined(separator: " \u{00b7} "), color: theme.secondary)
            .truncationMode(.middle)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    private var parts: [String] {
        var parts = [URL(fileURLWithPath: project).lastPathComponent, checkout]
        if let reference = item?.reference { parts.append(reference) }
        switch mode {
        case .host: parts.append("host")
        case .sandbox: break
        }
        return parts
    }
}
