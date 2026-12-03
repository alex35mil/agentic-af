import PitonKit
import SwiftUI

/// A session that isn't live, shown where its history will be: the creation steps as they run, a failed step with its
/// error (Retry, Discard), or a stopped session's Resume. A failed first run's prompt is in the prompt box at the
/// bottom, a draft like any prompt box's, edited before the retry sends it. A live session shows its conversation
/// instead (`ConversationView`).
struct SessionStateView: View {
    @Environment(\.theme) private var theme
    let store: Store
    let session: SessionEntry
    /// The failed first run's prompt box, while it fails.
    @State private var draft: PromptDraft?
    /// The trust question a failed launch asks before a retry.
    @State private var trust: TrustNeeded?
    @Environment(\.typography) private var typography

    init(store: Store, session: SessionEntry) {
        self.store = store
        self.session = session
        switch session.state {
        case .failed(.first, _, _, _):
            _draft = State(
                initialValue: PromptDraft(
                    store: store, target: .session(session.key), key: session.draft?.key ?? UUID().uuidString,
                    existing: session.draft?.text))
        case .failed(.resume, _, _, _), .creating, .live, .stopped:
            _draft = State(initialValue: nil)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                switch session.state {
                case .creating(let run, let step):
                    StepsView(steps: steps(for: run), running: step, failed: nil)
                case .failed(let run, let step, let error, let message):
                    StepsView(steps: steps(for: run), running: nil, failed: step)
                    failure(run: run, error: error, message: message)
                case .stopped:
                    Text("Stopped. Resuming starts pi again on this conversation.")
                        .font(typography.content()).foregroundStyle(theme.secondary)
                    Button("Resume") { Task { _ = await store.resume(session.key) } }
                        .buttonStyle(PitonButton(.filled))
                case .live:
                    ProgressView().frame(maxWidth: .infinity)
                }
                if let error = store.lastError {
                    Text(error).font(typography.data(.caption)).foregroundStyle(theme.danger.fg)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .scrollContentBackground(.hidden)
        .background(GridBackground())
        .safeAreaInset(edge: .bottom) {
            if let draft {
                PromptBox(draft: draft, placeholder: "Prompt", send: .first { _ in retry(nil) }) {
                    ModelControls(store: store, source: .firstRun(session.key), choice: session.choice) { choice in
                        Task { _ = await store.choose(session.key, choice) }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, theme.space.s)
                .background(theme.base.opacity(0.94))
            }
        }
        .onChange(of: session.draft?.text) { _, text in draft?.follow(text) }
        .sheet(item: $trust) { needed in
            TrustQuestion(needed: needed) { decision in
                trust = nil
                guard let decision else { return }
                Task {
                    if await store.decideTrust(workspace: session.project, decision, grants: needed.grants) {
                        _ = await store.retry(session.key)
                    }
                }
            }
            .modalKeys()
        }
        .modalDismissal(isPresented: trust != nil) { trust = nil }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(
                "\(URL(fileURLWithPath: session.project).lastPathComponent) \u{00b7} \(session.checkout.label) \u{00b7} "
                    + (session.mode == .host ? "host" : "sandbox"), color: theme.secondary)
            if let item = session.item {
                Text([item.reference, item.title].compactMap { $0 }.joined(separator: " "))
                    .font(typography.data(.caption)).foregroundStyle(theme.dim)
            }
        }
    }

    @ViewBuilder
    private func failure(run: SessionRun, error: StepError, message: String) -> some View {
        Text(message)
            .font(typography.content())
            .foregroundStyle(theme.danger.fg)
            .pitonCard(border: theme.danger.fg.opacity(0.6))
        switch error {
        case .worker(let files?):
            Text("Retrying writes these protected files in the new worker: \(files.files.joined(separator: ", "))")
                .font(typography.data(.caption)).foregroundStyle(theme.secondary)
        case .title, .worker(nil), .trustNeeded, .launch, .prompt, .timedOut, .interrupted, .fileInUse:
            EmptyView()
        }
        HStack {
            Button(retryTitle(error)) { retry(error) }
                .buttonStyle(PitonButton(.filled))
            Spacer()
            switch run {
            case .first:
                Button("Discard", role: .destructive) { Task { _ = await store.discardSession(session.key) } }
                    .buttonStyle(PitonButton(.outline, role: .danger))
            case .resume:
                Button("Cancel") { Task { _ = await store.discardSession(session.key) } }
                    .buttonStyle(PitonButton(.outline, role: .quiet))
            }
        }
    }

    /// The steps a run takes: a resume only starts pi. Every first-run step is shown; a step the session didn't need
    /// (a title it had, a worker it didn't ask for) shows as done once a later one runs.
    private func steps(for run: SessionRun) -> [SessionStep] {
        switch run {
        case .first: SessionStep.allCases
        case .resume: [.launch]
        }
    }

    private func retryTitle(_ error: StepError) -> String {
        switch error {
        case .worker(.some): "Approve and Retry"
        case .trustNeeded: "Decide and Retry"
        case .title, .worker(nil), .launch, .prompt, .timedOut, .interrupted, .fileInUse: "Retry"
        }
    }

    /// Retries with the prompt box's text saved first, answering the failure's question when it has one.
    private func retry(_ error: StepError?) {
        let failure: StepError? =
            switch session.state {
            case .failed(_, _, let error, _): error
            case .creating, .live, .stopped: nil
            }
        Task {
            if let draft { await draft.commit() }
            switch error ?? failure {
            case .trustNeeded(let needed)?: trust = needed
            case .worker(let files?)?: _ = await store.retry(session.key, approve: files.target)
            case .title?, .worker(nil)?, .launch?, .prompt?, .timedOut?, .interrupted?, .fileInUse?, nil:
                _ = await store.retry(session.key)
            }
        }
    }
}

/// The creation steps, each done, running, failed, or still to come.
struct StepsView: View {
    @Environment(\.theme) private var theme
    let steps: [SessionStep]
    let running: SessionStep?
    let failed: SessionStep?
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(steps, id: \.self) { step in
                HStack(spacing: 10) {
                    icon(step)
                        .frame(width: 16)
                    Text(step.progress)
                        .font(typography.content())
                        .foregroundStyle(color(step))
                }
            }
        }
        .pitonCard()
    }

    private enum Phase { case done, running, failed, waiting }

    private func phase(_ step: SessionStep) -> Phase {
        if step == failed { return .failed }
        if step == running { return .running }
        let current = running ?? failed
        guard let current, let index = steps.firstIndex(of: current), let mine = steps.firstIndex(of: step) else {
            return .waiting
        }
        return mine < index ? .done : .waiting
    }

    @ViewBuilder private func icon(_ step: SessionStep) -> some View {
        switch phase(step) {
        case .done: Image(systemName: "checkmark").foregroundStyle(theme.success.fg)
        case .running: ProgressView().controlSize(.small)
        case .failed: Image(systemName: "xmark").foregroundStyle(theme.danger.fg)
        case .waiting: Image(systemName: "circle").foregroundStyle(theme.dim)
        }
    }

    private func color(_ step: SessionStep) -> Color {
        switch phase(step) {
        case .done, .running: theme.text
        case .failed: theme.danger.fg
        case .waiting: theme.dim
        }
    }
}
