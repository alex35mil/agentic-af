import Foundation

/// A prompt the new-session flow chose: where it runs, the text it starts with, and whether it's sent at once.
public struct ChosenPrompt: Equatable, Sendable {
    /// When the prompt is sent.
    public enum Sending: Equatable, Sendable {
        /// At once: the session is created from it as it opens (a tracker item's Start).
        case now
        /// When the user submits it, after editing (an empty prompt, a tracker item's Edit Prompt).
        case afterEditing
    }

    public let session: NewSession
    public let text: String
    public let sending: Sending

    public init(session: NewSession, text: String, sending: Sending) {
        self.session = session
        self.text = text
        self.sending = sending
    }

    /// An empty prompt: there's nothing to send until the user writes it.
    static func empty(_ session: NewSession) -> ChosenPrompt {
        ChosenPrompt(session: session, text: "", sending: .afterEditing)
    }
}

/// The new-session flow's steps, without any view: choosing a project (its trust question asked when it's chosen),
/// picking a tracker item for it, or opening a prompt. Where Continue goes is the host's (`OpenedProject.next`); this
/// only follows it. The views (PitonUI's picker) render it and run its actions.
@MainActor
@Observable
public final class NewSessionSteps {
    public enum Step: Equatable, Sendable {
        case project
        /// The project's trust question, before anything else.
        case trust(project: String, needed: TrustNeeded)
        case tracker(OpenedProject)
        /// The existing workers to pick from.
        case workers(project: String, [ProjectWorker])
    }

    /// What an action asks for, once the project is open.
    public enum Goal: Equatable, Sendable {
        /// The host's next step for the project.
        case next
        /// An empty prompt where the host's next step would run it: its checkout when that's a prompt, else a new
        /// worker (a project with a tracker, where Continue would list it).
        case emptyPrompt
        case tracker
        case prompt(CheckoutChoice)
        case existingWorker
    }

    /// What the host answers, injected so the steps run without a connection in tests.
    public struct Host {
        public var open: @MainActor (String) async throws -> ProjectOpen
        public var decideTrust: @MainActor (String, TrustDecision, [String]) async throws -> Void
        public var workers: @MainActor (String) async throws -> [ProjectWorker]

        public init(
            open: @escaping @MainActor (String) async throws -> ProjectOpen,
            decideTrust: @escaping @MainActor (String, TrustDecision, [String]) async throws -> Void,
            workers: @escaping @MainActor (String) async throws -> [ProjectWorker]
        ) {
            self.open = open
            self.decideTrust = decideTrust
            self.workers = workers
        }

        public static func of(_ store: Store) -> Host {
            Host(
                open: { project in
                    guard let opened = await store.openProject(project) else {
                        throw Connection.RequestError.refused(store.lastError ?? "can't open \(project)")
                    }
                    return opened
                },
                decideTrust: { project, decision, grants in
                    guard await store.decideTrust(workspace: project, decision, grants: grants) else {
                        throw Connection.RequestError.refused(store.lastError ?? "can't record the decision")
                    }
                },
                workers: { project in try await store.projectWorkers(project) })
        }
    }

    public private(set) var step = Step.project
    /// The project selected in the picker.
    public var selected: String?
    public private(set) var opening = false
    public private(set) var error: String?
    private var pendingGoal = Goal.next
    private let host: Host
    /// Opens the chosen prompt, while the flow is open (`closed` drops it).
    private let opener: (ChosenPrompt) -> Void
    /// The flow closed (Esc, ⌘W, a click outside): what's still in flight (an opening's reply) opens nothing.
    public private(set) var closed = false

    public init(host: Host, selected: String?, open: @escaping (ChosenPrompt) -> Void) {
        self.host = host
        self.selected = selected
        self.opener = open
    }

    /// The flow is closing: no prompt opens after this, whatever finishes late.
    public func close() { closed = true }

    private func open(_ prompt: ChosenPrompt) {
        guard !closed else { return }
        opener(prompt)
    }

    /// Opens the selected project (its trust question first, when it needs one), then goes where `goal` says.
    public func go(_ goal: Goal) async {
        guard let project = selected, !opening else { return }
        opening = true
        defer { opening = false }
        error = nil
        do {
            let opened = try await host.open(project)
            // Closed while the host answered: nothing to ask or open.
            guard !closed else { return }
            switch opened {
            case .trustNeeded(let needed):
                pendingGoal = goal
                step = .trust(project: project, needed: needed)
            case .ready(let opened):
                try await proceed(opened, goal)
            }
        } catch {
            self.error = String(describing: error)
        }
    }

    /// The trust question's answer: decided, the flow goes on where it was going; cancelled, back to the projects.
    public func answered(_ decision: TrustDecision?) async {
        guard case .trust(let project, let needed) = step else { return }
        step = .project
        guard let decision else { return }
        do {
            try await host.decideTrust(project, decision, needed.grants)
        } catch {
            self.error = String(describing: error)
            return
        }
        await go(pendingGoal)
    }

    private func proceed(_ opened: OpenedProject, _ goal: Goal) async throws {
        let resolved: Goal =
            switch (goal, opened.next) {
            case (.next, .tracker): .tracker
            case (.next, .prompt(let checkout)): .prompt(checkout)
            case (.emptyPrompt, _): .prompt(Self.emptyPromptCheckout(opened))
            case (.tracker, _), (.prompt, _), (.existingWorker, _): goal
            }
        switch resolved {
        case .tracker:
            step = .tracker(opened)
        case .prompt(let checkout):
            open(.empty(NewSession(project: opened.path, checkout: checkout)))
        case .existingWorker:
            step = .workers(project: opened.path, try await host.workers(opened.path))
        case .next, .emptyPrompt:
            break
        }
    }

    /// A tracker item chosen: its prompt, in a new worker, sent at once (Start) or after editing (Edit Prompt). (An
    /// empty prompt is New Empty Session's, or a project row's ⌘↩.)
    public func chose(item: TrackerItem, sending: ChosenPrompt.Sending) {
        guard case .tracker(let opened) = step else { return }
        open(
            ChosenPrompt(
                session: NewSession(project: opened.path, checkout: .newWorker, item: item.sessionItem),
                text: item.prompt, sending: sending))
    }

    /// On the tracker step, an empty session for the project instead of an item, where New Empty Session puts it.
    public func emptyPrompt() {
        guard case .tracker(let opened) = step else { return }
        open(.empty(NewSession(project: opened.path, checkout: Self.emptyPromptCheckout(opened))))
    }

    /// Where an empty prompt opens: the checkout Continue would prompt in, or a new worker when Continue lists the
    /// tracker.
    private static func emptyPromptCheckout(_ opened: OpenedProject) -> CheckoutChoice {
        switch opened.next {
        case .prompt(let checkout): checkout
        case .tracker: .newWorker
        }
    }

    /// On the tracker step, a new session in the worker an item already has (named by its folder): an empty prompt
    /// there, as one more session for that work.
    public func newSession(inWorker worker: String) {
        guard case .tracker(let opened) = step else { return }
        open(.empty(NewSession(project: opened.path, checkout: .worker(worker))))
    }

    /// An existing worker chosen; nil goes back to the projects.
    public func chose(worker: ProjectWorker?) {
        guard case .workers(let project, _) = step else { return }
        step = .project
        if let worker { open(.empty(NewSession(project: project, checkout: .worker(worker.name)))) }
    }

    /// Back a step (the tracker or the workers to the projects); false on the projects (Esc then closes the flow).
    @discardableResult
    public func back() -> Bool {
        switch step {
        case .tracker, .workers:
            step = .project
            return true
        case .project, .trust:
            return false
        }
    }
}
