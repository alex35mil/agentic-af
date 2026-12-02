import PitonKit
import SwiftUI

/// The new-session flow as a selector: its pages built from the flow's steps (`NewSessionSteps`, which decides where
/// things go) and what the host lists. Projects are the root page: favorites, recent projects, and every project under
/// the roots as a folder tree (→ and ← open and close a folder; a search finds any project by name, then by path). A
/// project row's actions: its entry's first (↩: Continue, or an empty prompt, or its tracker), New Worker (⌘↩), Source
/// (⌥↩), a tracker issue, and an existing worker (⌥⌘↩). The tracker step lists the project's items, Priority or
/// Recent from the menu, and searches the host as it's typed. The existing workers are a step too; Esc goes back one.
/// The trust question stays a sheet (`trust`).
@MainActor
@Observable
final class NewSessionFlow {
    let store: Store
    let steps: NewSessionSteps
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
    /// The tracker step's lists, fetched together; the one shown; the host search's results.
    private var lists: [TrackerList: TrackerLoad] = [:]
    private var list = TrackerList.priority
    private var found: TrackerLoad?
    /// The tracker step's query, as the host search was last asked.
    private var trackerQuery = ""
    private var search: Task<Void, Never>?

    /// A tracker list or search, as it loads.
    enum TrackerLoad: Equatable {
        case loading
        case loaded(items: [TrackerItem], problems: [String])
        case failed(String)
    }

    init(store: Store, start: PickerStart, open: @escaping (NewSession, String) -> Void) {
        self.store = store
        entry = start.entry
        let steps = NewSessionSteps(host: .of(store), selected: start.project, open: open)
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
        do {
            apply(try await store.projectsList())
        } catch {
            loadError = String(describing: error)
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
        Task {
            do {
                apply(try await store.setFavorite(project.path, favorite))
                loadError = nil
            } catch {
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
            },
            height: .window)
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
            case .tracker:
                SelectorAction("Tracker Issue\u{2026}", systemImage: "checklist") { [weak self] in
                    self?.go(project, .tracker)
                }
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
    private func go(_ project: ProjectEntry, _ goal: NewSessionSteps.Goal) {
        Task { await open(project, goal) }
    }

    private func open(_ project: ProjectEntry, _ goal: NewSessionSteps.Goal) async {
        steps.selected = project.path
        await steps.go(goal)
        show()
    }

    /// The flow's step as the selector's page: the tracker or the workers pushed over the projects; back on the
    /// projects (a failure shown there) otherwise.
    private func show() {
        switch steps.step {
        case .tracker(let opened):
            lists = [:]
            found = nil
            trackerQuery = ""
            list = .priority
            model.push(trackerPage(opened))
            Task { await loadTracker(opened) }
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

    private func trackerPage(_ opened: OpenedProject) -> SelectorPage {
        let searching = !trackerQuery.trimmingCharacters(in: .whitespaces).isEmpty
        let load = searching ? (found ?? .loading) : (lists[list] ?? .loading)
        let none = SelectorItem(
            id: "none", title: "No Issue", subtitle: "An empty prompt in a new worker", systemImage: "square.dashed",
            actions: [SelectorAction("Start") { [weak self] in self?.steps.chose(item: nil) }])
        var sections = [SelectorSection(nil, items: [none])]
        var status = SelectorStatus.ready
        switch load {
        case .loading:
            status = .loading
        case .failed(let message):
            status = .failed(message)
        case .loaded(let items, let problems):
            if let problem = problems.first {
                status = .failed(problems.count > 1 ? problems.joined(separator: "; ") : problem)
            }
            sections.append(SelectorSection(searching ? "Results" : listTitle, items: items.map(trackerItem)))
        }
        return SelectorPage(
            title: opened.name, placeholder: "Search issues, or #12", sections: sections,
            search: .remote { [weak self] query in self?.searchTracker(opened, query) },
            status: status,
            menu: [TrackerList.priority, .recent].map { which in
                SelectorAction(
                    which == .priority ? "By Priority" : "Recent", id: which.rawValue,
                    systemImage: which == list ? "checkmark" : nil
                ) { [weak self] in
                    guard let self else { return }
                    list = which
                    model.update(trackerPage(opened))
                }
            },
            empty: "No open items",
            left: { [weak self] in
                self?.search?.cancel()
                _ = self?.steps.back()
            })
    }

    private var listTitle: String { list == .priority ? "By Priority" : "Recent" }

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
        return SelectorItem(
            id: item.id, title: item.title,
            subtitle: ([item.reference].compactMap { $0 } + details).joined(separator: " \u{00b7} "),
            systemImage: item.kind == .pullRequest ? "arrow.triangle.pull" : "circle.dotted",
            accessories: accessories, keywords: [item.reference].compactMap { $0 },
            actions: [SelectorAction("Start") { [weak self] in self?.steps.chose(item: item) }])
    }

    /// Both lists at once, so switching is instant.
    private func loadTracker(_ opened: OpenedProject) async {
        async let priority = fetch(opened, .priority)
        async let recent = fetch(opened, .recent)
        let (p, r) = await (priority, recent)
        lists[.priority] = p
        lists[.recent] = r
        refreshTracker(opened)
    }

    private func fetch(_ opened: OpenedProject, _ which: TrackerList) async -> TrackerLoad {
        do {
            return Self.loaded(try await store.trackerIssues(opened.path, list: which))
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// A query typed: the host searches it after a pause; an empty one shows the list again.
    private func searchTracker(_ opened: OpenedProject, _ query: String) {
        search?.cancel()
        trackerQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            found = nil
            refreshTracker(opened)
            return
        }
        found = .loading
        refreshTracker(opened)
        search = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            let result: TrackerLoad
            do {
                result = Self.loaded(try await store.searchTracker(opened.path, query: trimmed))
            } catch {
                result = .failed(String(describing: error))
            }
            guard !Task.isCancelled else { return }
            found = result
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
