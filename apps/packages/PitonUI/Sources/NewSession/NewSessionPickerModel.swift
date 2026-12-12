import PitonKit
import SwiftUI

/// The new-session flow as a picker: its pages built from the flow's steps (`NewSessionFlow`, which decides where
/// things go) and what the host lists. Where the flow goes is its trigger's (`PickerStart.goal`: an empty prompt in a new
/// worker, or the tracker step). The projects page (`ProjectsPage`) is the root when it starts there (the project on
/// screen preselected); the "in current project" triggers open the project on screen instead, and its first step is the
/// root. A project row's ↩ is Choose Project (`project_choose`), titled with where it goes: the trigger's goal, or on a
/// Change Project page the step it was opened over. The other ways to start keep their keys (⌘↩ new worker, ⌥↩ source,
/// ⌃↩ tracker, ⌥⌘↩ existing worker), all but the one ↩ already is. The tracker step lists the project's items, new or
/// started (a worker is for them), Priority or Recent from the tabs, and searches the host as it's typed. The existing workers are a step too. Esc goes back one
/// step the user took; on the root it closes. Change Project (⌘O, or the menu) shows the projects over any step. The
/// trust question is a dialog over the picker (`trust`).
@MainActor
@Observable
final class NewSessionPickerModel {
    let store: Store
    let steps: NewSessionFlow
    let model: PickerModel
    /// Where the trigger goes once there's a project.
    let goal: NewSessionFlow.Goal
    /// The projects page, for the root or a Change Project step.
    private let projects: ProjectsPage
    /// The project on screen the flow opens without the projects (the "in current project" triggers), when it does.
    private let skippedTo: ProjectEntry?
    /// The tracker step's lists, fetched together; the tab shown; the host search's results.
    private var lists: [TrackerList: TrackerLoad] = [:]
    private var list = TrackerList.priority
    private var found: TrackerLoad?
    /// The tracker step's query, as the host search was last asked.
    private var trackerQuery = ""
    /// The last search's results: shown while the next search runs.
    private var lastResults: [TrackerItem] = []
    private var search: Task<Void, Never>?
    /// Which reply may land: a search's, the tracker step's lists' (a step left and opened again starts anew), and an
    /// opening's (a second pick, or Esc, while one is in flight). A late reply to an older request is dropped, never
    /// shown.
    private let searches = Generation()
    private let trackerLoads = Generation()
    private let openings = Generation()
    /// Shows a session that exists already (an item's worker's), closing the flow.
    private let showSession: (SessionKey) -> Void
    /// Closes the flow: its root step left (a trust question cancelled on the project it skipped to).
    private let close: () -> Void

    /// A tracker list or search, as it loads.
    enum TrackerLoad: Equatable {
        case loading
        case loaded(items: [TrackerItem], problems: [String])
        case failed(String)
    }

    init(
        store: Store, start: PickerStart, open: @escaping (ChosenPrompt) -> Void,
        showSession: @escaping (SessionKey) -> Void, close: @escaping () -> Void
    ) {
        self.store = store
        self.showSession = showSession
        self.close = close
        goal = start.goal
        let startsOnProjects: Bool
        switch start.start {
        case .projects:
            skippedTo = nil
            startsOnProjects = true
        case .currentProject(let project):
            skippedTo = Self.entry(project)
            startsOnProjects = false
        }
        let steps = NewSessionFlow(
            host: .of(store), selected: start.project, startsOnProjects: startsOnProjects, open: open)
        self.steps = steps
        projects = ProjectsPage(store: store, shown: start.project)
        model = PickerModel(
            PickerPage(context: .projects, title: "New Session", sections: [], status: .loading), keymap: store.keymap)
        projects.changed = { [weak self] in self?.refreshProjects() }
        if startsOnProjects {
            model.update(projectsPage(depth: 0))
            if let project = start.project { model.select(project) }
        }
    }

    private static func entry(_ path: String) -> ProjectEntry {
        ProjectEntry(path: path, name: URL(fileURLWithPath: path).lastPathComponent)
    }

    /// What the flow does first: an "in current project" trigger opens the project on screen straight where it goes (the
    /// picker shows once there's a step to show: the tracker, the workers, the trust question); otherwise the
    /// projects load.
    func start() async {
        async let loading: Void = projects.load()
        if let skippedTo { await open(skippedTo, goal) }
        _ = await loading
    }

    /// The flow has no page to show yet: it's opening the project on screen, or asking its trust question first (a
    /// dialog of its own). The picker stays hidden meanwhile, so it doesn't flash before the prompt.
    var skipping: Bool {
        !steps.steps.contains { step in
            switch step {
            case .project, .tracker, .workers: true
            case .trust: false
            }
        }
    }

    /// The trust question the flow is asking, for its dialog.
    var trust: TrustNeeded? {
        if case .trust(_, let needed)? = steps.step { needed } else { nil }
    }

    // MARK: Projects

    /// Where the projects page sits in the picker's pages: the root, or a Change Project step over another step. The
    /// pages are the steps (trust isn't a page: it's a dialog over the step below, and always the top step).
    private var projectsDepth: Int? {
        steps.steps.lastIndex(of: .project)
    }

    /// Redraws the projects where they are, keeping the selection.
    private func refreshProjects() {
        guard let depth = projectsDepth else { return }
        let selected = model.selectedID
        model.update(projectsPage(depth: depth), depth: depth)
        if let selected, model.pages.count == depth + 1 { model.select(selected) }
    }

    /// The projects page; over another step (Change Project), leaving it goes back to that step.
    private func projectsPage(depth: Int) -> PickerPage {
        let left: (@MainActor () -> Void)?
        if depth == 0 {
            left = nil
        } else {
            left = { [weak self] in _ = self?.steps.back() }
        }
        let choose = chooseGoal(depth: depth)
        return projects.page(
            title: depth == 0 ? Self.title(goal) : "Change Project",
            actions: { [weak self] project in self?.projectActions(project, choose: choose) ?? [] },
            failure: steps.error, left: left)
    }

    /// Where Choose Project goes on the projects page at `depth`: the trigger's goal on the root; on a Change Project
    /// page, on with the step it was opened over.
    private func chooseGoal(depth: Int) -> NewSessionFlow.Goal {
        guard depth > 0, steps.steps.indices.contains(depth - 1) else { return goal }
        switch steps.steps[depth - 1] {
        case .tracker: return .tracker
        case .workers: return .existingWorker
        case .project, .trust: return goal
        }
    }

    private static func title(_ goal: NewSessionFlow.Goal) -> String {
        switch goal {
        case .tracker: "New Session from Tracker"
        case .prompt, .existingWorker: "New Session"
        }
    }

    /// The ways to start in a project: each concrete action, where it goes, and its symbol.
    private static let ways: [(action: AppAction, goal: NewSessionFlow.Goal, symbol: String)] = [
        (.projectPromptInNewWorker, .prompt(.newWorker), "plus.square.on.square"),
        (.projectPromptInSource, .prompt(.source), "folder"),
        (.projectPickTrackerIssue, .tracker, "checklist"),
        (.projectPromptInExistingWorker, .existingWorker, "arrow.triangle.branch"),
    ]

    /// A project row's own actions: Choose Project (↩), titled with where `choose` goes, then the other ways to start
    /// there, leaving out the one it already is.
    func projectActions(_ project: ProjectEntry, choose: NewSessionFlow.Goal) -> [PickerAction] {
        let same = Self.ways.first { $0.goal == choose }
        let first = PickerAction(
            .projectChoose, title: same?.action.title ?? AppAction.projectChoose.title,
            systemImage: same?.symbol ?? "arrow.right"
        ) { [weak self] in self?.go(project, choose) }
        return [first]
            + Self.ways.filter { $0.goal != choose }.map { way in
                PickerAction(way.action, systemImage: way.symbol) { [weak self] in self?.go(project, way.goal) }
            }
    }

    /// The flow's own menu entry on a step past the projects: the projects over it (⌘O by default).
    private var changeProject: PickerAction {
        PickerAction(.changeProject, systemImage: "shippingbox") { [weak self] in self?.showProjects() }
    }

    /// Change Project: the projects pushed over the current step.
    func showProjects() {
        guard steps.step != .project else { return }
        steps.changeProject()
        model.push(projectsPage(depth: model.pages.count))
        if let selected = steps.selected { model.select(selected) }
    }

    /// Opens `project` (its trust question first, when it needs one) and goes where `goal` says.
    private func go(_ project: ProjectEntry, _ goal: NewSessionFlow.Goal) {
        Task { await open(project, goal) }
    }

    private func open(_ project: ProjectEntry, _ goal: NewSessionFlow.Goal) async {
        // One opening at a time (the steps refuse a second while one runs): a pick while one is in flight waits for
        // nothing and changes nothing.
        guard !steps.opening else { return }
        let ticket = openings.begin()
        steps.selected = project.path
        let before = steps.steps.count
        // Opening asks the host (trust, workflows, the tracker): the picker shows it's working meanwhile.
        model.working = true
        await steps.go(goal)
        // Esc closed the flow meanwhile: nothing to show.
        guard openings.isCurrent(ticket) else { return }
        model.working = false
        show(from: before)
    }

    /// The flow is closing: replies in flight land nowhere.
    func closing() {
        search?.cancel()
        for generation in [searches, trackerLoads, openings] { generation.end() }
        projects.end()
        // An opening still in flight opens no prompt (its reply reaches the steps, not the picker).
        steps.close()
        closed = true
    }

    /// The flow closed: an action that would switch to a session does nothing.
    private var closed = false

    /// The flow's steps as the picker's pages, after an opening that started with `before` steps: a new step is
    /// pushed (the tracker, the workers); the trust question is a dialog over the step below; a failure shows on the
    /// projects.
    private func show(from before: Int) {
        let now = steps.steps
        if now.count == before {
            // No new step: an opening failed (on the projects), or a prompt opened (the flow closes).
            refreshProjects()
            return
        }
        // A flow that skipped the projects and failed: the projects are its root now.
        if before == 0, now == [.project] {
            model.update(projectsPage(depth: 0))
            return
        }
        guard let step = now.last else { return }
        switch step {
        case .tracker(let opened):
            lists = [:]
            found = nil
            lastResults = []
            trackerQuery = ""
            // Priority first; Recent is a tab away.
            list = .priority
            searches.end()
            let ticket = trackerLoads.begin()
            place(trackerPage(opened))
            Task { await loadTracker(opened, ticket) }
        case .workers(_, let workers):
            place(workersPage(workers))
        case .trust, .project:
            break
        }
    }

    /// A step's page: the flow's first step replaces the empty placeholder it opened with; any other is pushed over the
    /// page below.
    private func place(_ page: PickerPage) {
        if steps.steps.count == 1 {
            model.update(page)
        } else {
            model.push(page)
        }
    }

    /// The trust question's answer: decided, the flow goes on where it was going; cancelled, back to the step before it,
    /// or closed when the question was the flow's first step (on the project it skipped to).
    func answered(_ decision: TrustDecision?) async {
        let before = steps.steps.count - 1
        await steps.answered(decision)
        if steps.steps.isEmpty {
            close()
            return
        }
        show(from: before)
    }

    // MARK: Tracker

    /// The tracker step: the tab's list (Priority or Recent), both fetched at once. A query filters both lists' items
    /// at once (an item in both shows once); the host's search, after a pause, adds what they don't have, below. A
    /// reference or a pasted link finds its item even when a worker is for it.
    private func trackerPage(_ opened: OpenedProject) -> PickerPage {
        let searching = !trackerQuery.trimmingCharacters(in: .whitespaces).isEmpty
        var problems: [String] = []
        var loading = false
        func items(_ load: TrackerLoad?) -> [TrackerItem] {
            switch load {
            case nil, .loading?:
                loading = true
                return []
            case .failed(let message)?:
                problems.append(message)
                return []
            case .loaded(let items, let found)?:
                problems += found
                return items
            }
        }
        let shown = items(lists[list])
        // The other tab's items: searched too, not shown without a query.
        let other = items(lists[list == .priority ? .recent : .priority])
        var sections = [PickerSection(nil, items: shown.map(trackerItem))]
        if searching {
            sections.append(
                PickerSection(
                    nil,
                    items: other.map(trackerItem).map { row in
                        var row = row
                        row.visibility = .searching
                        return row
                    }))
        }
        var more: [TrackerItem] = []
        if searching {
            switch found {
            case nil, .loading?:
                loading = true
                more = lastResults
            case .failed(let message)?:
                problems.append(message)
            case .loaded(let items, let found)?:
                problems += found
                more = items
            }
        }
        var seen = Set<String>()
        let unique = problems.filter { seen.insert($0).inserted }
        let status: PickerStatus =
            if let first = unique.first {
                .failed(unique.count > 1 ? unique.joined(separator: "; ") : first)
            } else if loading {
                .loading
            } else { .ready }
        return PickerPage(
            context: .tracker, title: opened.name, placeholder: "Filter, search, #12, or paste a link",
            sections: sections,
            search: .combined(found: PickerSection("From the tracker", items: more.map(trackerItem))) {
                [weak self] query in self?.searchTracker(opened, query)
            },
            status: status,
            // What the step offers besides an item: an empty session for the project, another project (the tabs switch
            // with ← →).
            menu: [
                PickerAction(.trackerPromptInNewWorker, systemImage: "square.and.pencil") { [weak self] in
                    self?.steps.emptyPrompt()
                },
                changeProject,
            ],
            empty: "No open items",
            left: { [weak self] in
                guard let self else { return }
                // Left: its lists and searches in flight land nowhere.
                search?.cancel()
                searches.end()
                trackerLoads.end()
                _ = steps.back()
            },
            tabs: PickerTabs(
                [TrackerList.priority, .recent].map { PickerTab(id: $0.rawValue, title: Self.title($0)) },
                current: list.rawValue,
                switched: { [weak self] id in
                    guard let which = TrackerList(rawValue: id) else { return }
                    self?.showList(which, opened)
                }))
    }

    private static func title(_ list: TrackerList) -> String {
        switch list {
        case .priority: "Priority"
        case .recent: "Recent"
        }
    }

    private func showList(_ which: TrackerList, _ opened: OpenedProject) {
        list = which
        model.update(trackerPage(opened))
    }

    private func trackerItem(_ item: TrackerItem) -> PickerItem {
        var details: [String] = []
        switch item.kind {
        case .epic: details.append("Epic")
        case .pullRequest: details.append("Pull request")
        case .task, .unclassified: break
        }
        switch item.status {
        case .set(let name, _): details.append(name)
        case .unset: break
        }
        var accessories: [PickerAccessory] = []
        if let priority = item.priority { accessories.append(.badge(priority, .quiet)) }
        let actions: [PickerAction]
        let kind: PickerRowKind
        if let worker = item.worker {
            // Started: a worker is for it already. Its session, else a new one there.
            accessories.insert(.badge("In a worker", .info), at: 0)
            actions = workerActions(worker) + Self.linkActions(item)
            kind = .started
        } else {
            actions =
                [
                    // ↩ starts at once with the item's prompt; ⌘↩ opens it to edit first.
                    PickerAction(.itemStartSession, systemImage: "play") { [weak self] in
                        self?.steps.chose(item: item, sending: .now)
                    },
                    PickerAction(.itemEditPrompt, systemImage: "square.and.pencil") { [weak self] in
                        self?.steps.chose(item: item, sending: .afterEditing)
                    },
                ] + Self.linkActions(item)
            kind = .new
        }
        return PickerItem(
            id: item.id, title: item.title,
            subtitle: ([item.reference].compactMap { $0 } + details).joined(separator: " \u{00b7} "),
            systemImage: item.kind == .pullRequest ? "arrow.triangle.pull" : "circle.dotted",
            accessories: accessories, keywords: [item.reference].compactMap { $0 }, kind: kind, actions: actions)
    }

    /// An item's pages, grouped in ⌘K: its own (the issue's or pull request's, the Linear item's) and, when it's on the
    /// GitHub Project board, its board pane. Each opens in the browser or copies; all read with the item, no request.
    private static func linkActions(_ item: TrackerItem) -> [PickerAction] {
        let page: String =
            switch item.kind {
            case .pullRequest: "Pull Request"
            case .epic, .task, .unclassified: item.id.hasPrefix("linear:") ? "Linear" : "Issue"
            }
        var actions = [
            PickerAction(.itemOpenPage, title: "Open \(page) Page", systemImage: "safari", group: "Links") {
                Browser.open(item.url)
            },
            PickerAction(.itemCopyLink, title: "Copy \(page) Link", systemImage: "link", group: "Links") {
                Pasteboard.copy(item.url)
            },
        ]
        if let board = item.boardURL {
            actions += [
                PickerAction(.itemOpenBoardPage, systemImage: "rectangle.split.3x1", group: "Links") {
                    Browser.open(board)
                },
                PickerAction(.itemCopyBoardLink, systemImage: "link", group: "Links") { Pasteboard.copy(board) },
            ]
        }
        return actions
    }

    /// A started item's worker's actions: switch to its session (the most recent one there, when it has one), and a new
    /// session in it.
    private func workerActions(_ worker: String) -> [PickerAction] {
        let name = URL(fileURLWithPath: worker).lastPathComponent
        let newSession = PickerAction(
            .itemPromptInItsWorker, title: "New Session in \(name)", systemImage: "plus.square.on.square"
        ) { [weak self] in self?.steps.newSession(inWorker: name) }
        let latest = store.sessions
            .filter { $0.workspace == worker }
            .max { $0.updatedAt < $1.updatedAt }
        guard let latest else { return [newSession] }
        let show = PickerAction(.itemSwitchToSession, systemImage: "arrow.right.circle") { [weak self] in
            guard let self, !closed else { return }
            showSession(latest.key)
        }
        return [show, newSession]
    }

    /// Both lists at once, so switching is instant; each lands as it arrives (the faster one fills its tab first).
    /// They land only for the step that asked: one left (Esc) and opened again asks anew.
    private func loadTracker(_ opened: OpenedProject, _ ticket: Generation.Ticket) async {
        await withTaskGroup(of: (TrackerList, TrackerLoad).self) { group in
            for which in [TrackerList.priority, .recent] {
                group.addTask { [weak self] in
                    guard let self else { return (which, .loading) }
                    return (which, await fetch(opened, which))
                }
            }
            for await (which, load) in group {
                guard trackerLoads.isCurrent(ticket) else { return }
                lists[which] = load
                refreshTracker(opened)
            }
        }
    }

    private func fetch(_ opened: OpenedProject, _ which: TrackerList) async -> TrackerLoad {
        do {
            return Self.loaded(try await store.trackerIssues(opened.path, list: which))
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// A query typed: the host searches it after a pause; an empty one shows the list again. Only the newest query's
    /// reply lands: cancelling a task doesn't stop a request already sent, so a slow reply to an older query is
    /// dropped by its ticket, not by the cancel.
    private func searchTracker(_ opened: OpenedProject, _ query: String) {
        search?.cancel()
        let ticket = searches.begin()
        trackerQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            found = nil
            lastResults = []
            refreshTracker(opened)
            return
        }
        found = .loading
        refreshTracker(opened)
        search = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, searches.isCurrent(ticket) else { return }
            let result: TrackerLoad
            do {
                result = Self.loaded(try await store.searchTracker(opened.path, query: trimmed))
            } catch {
                result = .failed(String(describing: error))
            }
            guard searches.isCurrent(ticket) else { return }
            found = result
            switch result {
            case .loaded(let items, _): lastResults = items
            case .loading, .failed: lastResults = []
            }
            refreshTracker(opened)
        }
    }

    /// Redraws the tracker page while it's the one shown.
    private func refreshTracker(_ opened: OpenedProject) {
        guard case .tracker(let current)? = steps.step, current.path == opened.path,
            model.pages.count == steps.steps.count
        else {
            return
        }
        model.update(trackerPage(opened))
    }

    private static func loaded(_ listing: TrackerListing) -> TrackerLoad {
        switch listing {
        case .ready(_, let items, let problems): .loaded(items: items, problems: problems)
        case .workflowsOff, .noTracker: .loaded(items: [], problems: [])
        }
    }

    // MARK: Workers

    private func workersPage(_ workers: [ProjectWorker]) -> PickerPage {
        PickerPage(
            context: .workers, title: "Existing Worker", placeholder: "Search workers",
            sections: [
                PickerSection(
                    nil,
                    items: workers.map { worker in
                        PickerItem(
                            id: worker.path, title: worker.label.isEmpty ? worker.name : worker.label,
                            subtitle: worker.name, systemImage: "arrow.triangle.branch", keywords: [worker.name],
                            actions: [
                                PickerAction(.workerPromptHere) { [weak self] in self?.steps.chose(worker: worker) }
                            ])
                    })
            ],
            menu: [changeProject],
            empty: "No workers",
            left: { [weak self] in _ = self?.steps.back() })
    }
}
