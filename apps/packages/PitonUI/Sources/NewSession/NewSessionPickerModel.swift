import PitonKit
import SwiftUI

/// The new-session flow as a selector: its pages built from the flow's steps (`NewSessionFlow`, which decides where
/// things go) and what the host lists. Projects are the root page: favorites, recent projects, and every project under
/// the roots as a folder tree (→ and ← open and close a folder; a search finds any project by name, then by path). A
/// project row's actions: its entry's first (↩: Continue, or an empty prompt, or its tracker), New Worker (⌘↩), Source
/// (⌥↩), a tracker issue, and an existing worker (⌥⌘↩). The tracker step lists the project's items, Priority or
/// Recent from the menu, and searches the host as it's typed. The existing workers are a step too; Esc goes back one.
/// The trust question stays a sheet (`trust`).
@MainActor
@Observable
final class NewSessionPickerModel {
    let store: Store
    let steps: NewSessionFlow
    let model: SelectorModel
    let entry: NewSessionEntry
    /// The projects offered: favorites, then recent (only those sessions can start in).
    private var favorites: [ProjectEntry] = []
    private var recent: [ProjectEntry] = []
    /// The project on screen when the flow opened, when it isn't among them: listed first.
    private var shown: ProjectEntry?
    private var loadError: String?
    /// Every project under the roots, as it loads; the folders open in it.
    private var tree: TreeLoad = .loading
    private var openFolders: Set<String> = []

    /// The roots' tree, as it loads.
    enum TreeLoad {
        case loading
        case loaded(WorkspaceTree)
        case failed(String)
    }
    /// The tracker step's lists, fetched together; the tab shown; the host search's results.
    private var lists: [TrackerList: TrackerLoad] = [:]
    private var list = TrackerList.priority
    private var found: TrackerLoad?
    /// The tracker step's query, as the host search was last asked.
    private var trackerQuery = ""
    /// The last search's results: shown while the next search runs.
    private var lastResults: [TrackerItem] = []
    private var search: Task<Void, Never>?
    /// Which reply may land: a search's, the tracker step's lists' (a step left and opened again starts anew), the
    /// projects list's (a favorite change after the first load), and an opening's (a second pick, or Esc, while one is in
    /// flight). A late reply to an older request is dropped, never shown.
    private let searches = Generation()
    private let trackerLoads = Generation()
    private let projectLoads = Generation()
    private let openings = Generation()
    /// Shows a session that exists already (an item's worker's), closing the flow.
    private let showSession: (SessionKey) -> Void

    /// A tracker list or search, as it loads.
    enum TrackerLoad: Equatable {
        case loading
        case loaded(items: [TrackerItem], problems: [String])
        case failed(String)
    }

    init(
        store: Store, start: PickerStart, open: @escaping (ChosenPrompt) -> Void,
        showSession: @escaping (SessionKey) -> Void
    ) {
        self.store = store
        self.showSession = showSession
        entry = start.entry
        let steps = NewSessionFlow(host: .of(store), selected: start.project, open: open)
        self.steps = steps
        model = SelectorModel(SelectorPage(title: "New Session", sections: [], status: .loading))
        if let project = start.project {
            shown = ProjectEntry(path: project, name: URL(fileURLWithPath: project).lastPathComponent)
        }
        model.update(projectsPage)
        if let project = start.project { model.select(project) }
        switch (start.entry, start.project) {
        case (.emptySession, .some), (.tracker, .some): skipping = true
        case (.steps, _), (.emptySession, nil), (.tracker, nil): skipping = false
        }
    }

    /// What the flow does first: on a project on screen, an empty session or the tracker goes straight there (the
    /// selector shows only if the project needs its trust question or fails to open); otherwise the projects load.
    func start() async {
        async let projects: Void = loadProjects()
        async let tree: Void = loadTree()
        switch (entry, shown) {
        case (.emptySession, let project?):
            await open(project, .emptyPrompt)
        case (.tracker, let project?):
            await open(project, .tracker)
        case (.steps, _), (.emptySession, nil), (.tracker, nil):
            break
        }
        skipping = false
        _ = await (projects, tree)
    }

    /// The flow is opening the project on screen before showing anything (an entry that skips the projects): the
    /// selector stays hidden meanwhile, so it doesn't flash before the prompt.
    private(set) var skipping = false

    /// The trust question the flow is asking, for its sheet.
    var trust: TrustNeeded? {
        if case .trust(_, let needed) = steps.step { needed } else { nil }
    }

    // MARK: Projects

    private func loadProjects() async {
        let ticket = projectLoads.begin()
        let result: Result<Projects, Error>
        do {
            result = .success(try await store.projectsList())
        } catch {
            result = .failure(error)
        }
        // A favorite change since asked has the newer list.
        guard projectLoads.isCurrent(ticket) else { return }
        switch result {
        case .success(let all): apply(all)
        case .failure(let error): loadError = String(describing: error)
        }
        refreshProjects()
    }

    private func apply(_ all: Projects) {
        favorites = all.favorites.filter { $0.unavailable == nil }
        recent = all.recent.filter { $0.unavailable == nil }
        if let project = shown, (favorites + recent).contains(where: { $0.path == project.path }) { shown = nil }
    }

    /// Adds a project to the host's favorites or removes it, then lists the projects as the host has them. The
    /// selection stays on the row it was on.
    private func setFavorite(_ project: ProjectEntry, _ favorite: Bool) {
        let ticket = projectLoads.begin()
        Task {
            let result: Result<Projects, Error>
            do {
                result = .success(try await store.setFavorite(project.path, favorite))
            } catch {
                result = .failure(error)
            }
            // Changes made one after another: only the last one's list shows.
            guard projectLoads.isCurrent(ticket) else { return }
            switch result {
            case .success(let all):
                apply(all)
                loadError = nil
            case .failure(let error):
                loadError = String(describing: error)
            }
            refreshProjects()
        }
    }

    private func loadTree() async {
        do {
            tree = .loaded(try await store.workspaceTree())
        } catch {
            tree = .failed(String(describing: error))
        }
        refreshProjects()
    }

    /// Redraws the projects, keeping the selection.
    private func refreshProjects() {
        let selected = model.selectedID
        model.update(projectsPage, depth: 0)
        if let selected, model.pages.count == 1 { model.select(selected) }
    }

    private var projectsPage: SelectorPage {
        let listed = [shown].compactMap { $0 } + favorites + recent
        let listedPaths = Set(listed.map(\.path))
        var sections = [
            SelectorSection(nil, items: [shown].compactMap { $0 }.map { projectItem($0) }),
            SelectorSection("Favorites", items: favorites.map { projectItem($0) }),
            SelectorSection("Recent", items: recent.map { projectItem($0) }),
        ]
        var failure = steps.error ?? loadError
        var loading = false
        switch tree {
        case .loading:
            loading = listed.isEmpty && loadError == nil
        case .failed(let message):
            failure = failure ?? message
        case .loaded(let tree):
            let rows = ProjectTree.rows(tree, open: openFolders).compactMap { treeItem($0, listed: listedPaths) }
            sections.append(SelectorSection(tree.truncated ? "On Disk (partly read)" : "On Disk", items: rows))
        }
        return SelectorPage(
            title: "New Session", placeholder: "Search projects", sections: sections,
            status: failure.map(SelectorStatus.failed) ?? (loading ? .loading : .ready),
            empty: "No projects under the roots",
            toggle: { [weak self] id, open in
                guard let self, let path = Self.treePath(id) else { return }
                if open { openFolders.insert(path) } else { openFolders.remove(path) }
                refreshProjects()
            })
    }

    /// A folder or project of the tree. A project listed above (a favorite, a recent one) is in the tree too, for
    /// browsing, but a search lists it once, above.
    private func treeItem(_ row: ProjectTreeRow, listed: Set<String>) -> SelectorItem? {
        let place = SelectorTreePlace(
            depth: row.depth, parent: row.parent.map(Self.treeID),
            kind: {
                switch row.kind {
                case .folder(let open): .branch(open: open)
                case .project: .leaf
                }
            }())
        switch row.kind {
        case .folder(let open):
            return SelectorItem(
                id: Self.treeID(row.path), title: row.name, systemImage: open ? "folder.fill" : "folder",
                actions: [
                    SelectorAction(open ? "Close" : "Open") { [weak self] in
                        guard let self else { return }
                        if open { openFolders.remove(row.path) } else { openFolders.insert(row.path) }
                        refreshProjects()
                    }
                ] + Self.copyActions(row.path),
                tree: place, visibility: .browsing)
        case .project:
            let project = ProjectEntry(path: row.path, name: row.name)
            // In an open folder it's browsed; under a closed one only a search finds it, and a project listed above is
            // found there instead.
            let visibility: SelectorVisibility
            switch (row.shown, listed.contains(row.path)) {
            case (true, true): visibility = .browsing
            case (true, false): visibility = .always
            case (false, false): visibility = .searching
            case (false, true): return nil
            }
            return projectItem(project, id: Self.treeID(row.path), tree: place, visibility: visibility)
        }
    }

    /// A tree row's id: apart from the same project's row above it, so selecting one doesn't select the other.
    private static func treeID(_ path: String) -> String { treePrefix + path }

    /// The path a tree row's id stands for; nil for another row.
    private static func treePath(_ id: String) -> String? {
        id.hasPrefix(treePrefix) ? String(id.dropFirst(treePrefix.count)) : nil
    }

    private static let treePrefix = "tree:"

    private func projectItem(
        _ project: ProjectEntry, id: String? = nil, tree: SelectorTreePlace? = nil,
        visibility: SelectorVisibility = .always
    ) -> SelectorItem {
        // ↩ is the entry's: Continue, or straight to what the entry was for.
        let first: SelectorAction =
            switch entry {
            case .steps:
                SelectorAction("Continue", systemImage: "arrow.right") { [weak self] in self?.go(project, .next) }
            case .emptySession:
                SelectorAction("Empty Prompt", systemImage: "square.and.pencil") { [weak self] in
                    self?.go(project, .emptyPrompt)
                }
            case .tracker(let list):
                SelectorAction(
                    list == .recent ? "Recent Tracker Items\u{2026}" : "Tracker Issue\u{2026}", systemImage: "checklist"
                ) { [weak self] in self?.go(project, .tracker) }
            }
        var rest = [
            SelectorAction("Empty Prompt in a New Worker", systemImage: "plus.square.on.square") { [weak self] in
                self?.go(project, .prompt(.newWorker))
            },
            SelectorAction("Empty Prompt in the Source", systemImage: "folder") { [weak self] in
                self?.go(project, .prompt(.source))
            },
        ]
        switch entry {
        case .steps, .emptySession:
            rest.append(
                SelectorAction("Tracker Issue\u{2026}", systemImage: "checklist") { [weak self] in
                    self?.go(project, .tracker)
                })
        case .tracker:
            rest.append(
                SelectorAction("Continue", systemImage: "arrow.right") { [weak self] in self?.go(project, .next) })
        }
        rest.append(
            SelectorAction(
                "In an Existing Worker\u{2026}", systemImage: "arrow.triangle.branch",
                keymapAction: .newSessionExistingWorker
            ) { [weak self] in self?.go(project, .existingWorker) })
        let favorite = favorites.contains { $0.path == project.path }
        rest.append(
            SelectorAction(
                favorite ? "Remove from Favorites" : "Add to Favorites", id: "favorite",
                systemImage: favorite ? "star.slash" : "star", group: "Project"
            ) { [weak self] in self?.setFavorite(project, !favorite) })
        rest += Self.copyActions(project.path)
        return SelectorItem(
            id: id ?? project.path, title: project.name, subtitle: Self.abbreviated(project.path),
            systemImage: "shippingbox", keywords: [Self.relative(project.path)], actions: [first] + rest, tree: tree,
            visibility: visibility)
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
        // Opening asks the host (trust, workflows, the tracker): the selector shows it's working meanwhile.
        model.working = true
        await steps.go(goal)
        // Esc closed the flow meanwhile: nothing to show.
        guard openings.isCurrent(ticket) else { return }
        model.working = false
        show()
    }

    /// The flow is closing: replies in flight land nowhere.
    func closing() {
        search?.cancel()
        for generation in [searches, trackerLoads, projectLoads, openings] { generation.end() }
        // An opening still in flight opens no prompt (its reply reaches the steps, not the selector).
        steps.close()
        closed = true
    }

    /// The flow closed: an action that would switch to a session does nothing.
    private var closed = false

    /// The flow's step as the selector's page: the tracker or the workers pushed over the projects; back on the
    /// projects (a failure shown there) otherwise.
    private func show() {
        switch steps.step {
        case .tracker(let opened):
            lists = [:]
            found = nil
            lastResults = []
            trackerQuery = ""
            // The list the entry asked for (From Recent Items), else Priority.
            switch entry {
            case .tracker(let first): list = first
            case .steps, .emptySession: list = .priority
            }
            searches.end()
            let ticket = trackerLoads.begin()
            model.push(trackerPage(opened))
            Task { await loadTracker(opened, ticket) }
        case .workers(_, let workers):
            model.push(workersPage(workers))
        case .project, .trust:
            model.update(projectsPage, depth: 0)
        }
    }

    /// The trust question's answer: decided, the flow goes on where it was going; cancelled, back to the projects.
    func answered(_ decision: TrustDecision?) async {
        await steps.answered(decision)
        show()
    }

    // MARK: Tracker

    /// The tracker step: the tab's list (Priority or Recent), both fetched at once. A query filters both lists' items
    /// at once (an item in both shows once); the host's search, after a pause, adds what they don't have, below. A
    /// reference or a pasted link finds its item even when a worker is for it.
    private func trackerPage(_ opened: OpenedProject) -> SelectorPage {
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
        var sections = [SelectorSection(nil, items: shown.map(trackerItem))]
        if searching {
            sections.append(
                SelectorSection(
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
        let status: SelectorStatus =
            if let first = unique.first {
                .failed(unique.count > 1 ? unique.joined(separator: "; ") : first)
            } else if loading {
                .loading
            } else { .ready }
        return SelectorPage(
            title: opened.name, placeholder: "Filter, search, #12, or paste a link", sections: sections,
            search: .combined(found: SelectorSection("From the tracker", items: more.map(trackerItem))) {
                [weak self] query in self?.searchTracker(opened, query)
            },
            status: status,
            // What the step offers besides an item: an empty session for the project (the tabs switch with ← →).
            menu: [
                SelectorAction("New Empty Session", id: "empty", systemImage: "square.and.pencil") { [weak self] in
                    self?.steps.emptyPrompt()
                }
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
            tabs: SelectorTabs(
                [TrackerList.priority, .recent].map { SelectorTab(id: $0.rawValue, title: Self.title($0)) },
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

    private func trackerItem(_ item: TrackerItem) -> SelectorItem {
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
        var accessories: [SelectorAccessory] = []
        if let priority = item.priority { accessories.append(.badge(priority, .quiet)) }
        let actions: [SelectorAction]
        if let worker = item.worker {
            // A worker is for it already: its session, else a new one there.
            accessories.insert(.badge("In a worker", .info), at: 0)
            actions = workerActions(worker) + Self.linkActions(item)
        } else {
            actions =
                [
                    // ↩ starts at once with the item's prompt; ⌘↩ opens it to edit first.
                    SelectorAction("Start", systemImage: "play") { [weak self] in
                        self?.steps.chose(item: item, sending: .now)
                    },
                    SelectorAction("Edit Prompt", systemImage: "square.and.pencil") { [weak self] in
                        self?.steps.chose(item: item, sending: .afterEditing)
                    },
                ] + Self.linkActions(item)
        }
        return SelectorItem(
            id: item.id, title: item.title,
            subtitle: ([item.reference].compactMap { $0 } + details).joined(separator: " \u{00b7} "),
            systemImage: item.kind == .pullRequest ? "arrow.triangle.pull" : "circle.dotted",
            accessories: accessories, keywords: [item.reference].compactMap { $0 }, actions: actions)
    }

    /// An item's pages, grouped in ⌘K: its own (the issue's or pull request's, the Linear item's) and, when it's on the
    /// GitHub Project board, its board pane. Each opens in the browser or copies; all read with the item, no request.
    private static func linkActions(_ item: TrackerItem) -> [SelectorAction] {
        let page: String =
            switch item.kind {
            case .pullRequest: "Pull Request"
            case .epic, .task, .unclassified: item.id.hasPrefix("linear:") ? "Linear" : "Issue"
            }
        var links = [(page, item.url, "safari")]
        if let board = item.boardURL { links.append(("Project Board", board, "rectangle.split.3x1")) }
        return links.flatMap { title, url, symbol in
            [
                SelectorAction("Open \(title) Page", id: "open.\(title)", systemImage: symbol, group: "Links") {
                    Browser.open(url)
                },
                SelectorAction("Copy \(title) Link", id: "copy.\(title)", systemImage: "link", group: "Links") {
                    Pasteboard.copy(url)
                },
            ]
        }
    }

    /// An item's worker's actions: switch to its session (the most recent one there), and a new session in it.
    private func workerActions(_ worker: String) -> [SelectorAction] {
        let name = URL(fileURLWithPath: worker).lastPathComponent
        let newSession = SelectorAction("New Session in \(name)", systemImage: "plus.square.on.square") {
            [weak self] in self?.steps.newSession(inWorker: name)
        }
        let latest = store.sessions
            .filter { $0.workspace == worker }
            .max { $0.updatedAt < $1.updatedAt }
        guard let latest else { return [newSession] }
        let show = SelectorAction("Switch to Its Session", systemImage: "arrow.right.circle") { [weak self] in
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
        guard case .tracker(let current) = steps.step, current.path == opened.path, model.pages.count == 2 else {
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

    private func workersPage(_ workers: [ProjectWorker]) -> SelectorPage {
        SelectorPage(
            title: "Existing Worker", placeholder: "Search workers",
            sections: [
                SelectorSection(
                    nil,
                    items: workers.map { worker in
                        SelectorItem(
                            id: worker.path, title: worker.label.isEmpty ? worker.name : worker.label,
                            subtitle: worker.name, systemImage: "arrow.triangle.branch", keywords: [worker.name],
                            actions: [
                                SelectorAction("Open Prompt") { [weak self] in self?.steps.chose(worker: worker) }
                            ])
                    })
            ],
            empty: "No workers",
            left: { [weak self] in _ = self?.steps.back() })
    }

    // MARK: Helpers

    /// A path's Copy actions, grouped in ⌘K: the absolute path, the path from the home folder (`~/…`), the folder's
    /// name.
    private static func copyActions(_ path: String) -> [SelectorAction] {
        [
            SelectorAction("Copy Absolute Path", id: "copy.path", systemImage: "doc.on.doc", group: "Copy") {
                Pasteboard.copy(path)
            },
            SelectorAction("Copy Home Path", id: "copy.home", systemImage: "house", group: "Copy") {
                Pasteboard.copy(abbreviated(path))
            },
            SelectorAction("Copy Name", id: "copy.name", systemImage: "textformat", group: "Copy") {
                Pasteboard.copy(URL(fileURLWithPath: path).lastPathComponent)
            },
        ]
    }

    /// `~/…` for a path in the home folder.
    private static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// The path a search matches after the name: under the home folder, without it (every project shares it).
    private static func relative(_ path: String) -> String {
        let home = NSHomeDirectory() + "/"
        return path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
    }
}
