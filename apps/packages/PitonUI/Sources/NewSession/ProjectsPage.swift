import PitonKit
import SwiftUI

/// The new-session flow's projects page, for its root and for Change Project: favorites and recent projects (the one
/// `shown` listed first when it isn't among them), then every project under the roots as a folder tree under On Disk (→
/// and ← open and close a folder; a search finds any project by name, then by path). A project row (kind `project`)
/// has the actions its page gives it (`page(actions:)`), then Toggle Favorite and the Copy group; a folder (kind `folder`) has Open or
/// Close and Copy. Every one is a keymap action in the `projects` context.
@MainActor
@Observable
final class ProjectsPage {
    let store: Store
    /// Called whenever what the page shows changed: its owner redraws it where it is.
    var changed: () -> Void = {}
    /// The projects offered: favorites, then recent (only those sessions can start in).
    private var favorites: [ProjectEntry] = []
    private var recent: [ProjectEntry] = []
    /// The project the picker opened on, when it isn't among them: listed first.
    private var shown: ProjectEntry?
    private var loadError: String?
    /// Every project under the roots, as it loads; the folders open in it.
    private var tree: TreeLoad = .loading
    private var openFolders: Set<String> = []
    /// Which projects-list reply may land: a favorite change after the first load has the newer list.
    private let projectLoads = Generation()

    /// The roots' tree, as it loads.
    enum TreeLoad {
        case loading
        case loaded(WorkspaceTree)
        case failed(String)
    }

    init(store: Store, shown: String?) {
        self.store = store
        if let shown {
            self.shown = ProjectEntry(path: shown, name: URL(fileURLWithPath: shown).lastPathComponent)
        }
    }

    /// The listed projects and the tree, together.
    func load() async {
        async let projects: Void = loadProjects()
        async let tree: Void = loadTree()
        _ = await (projects, tree)
    }

    /// Replies in flight land nowhere.
    func end() { projectLoads.end() }

    private func loadProjects() async {
        let ticket = projectLoads.begin()
        let result: Result<Projects, Error>
        do {
            result = .success(try await store.projectsList())
        } catch {
            result = .failure(error)
        }
        guard projectLoads.isCurrent(ticket) else { return }
        switch result {
        case .success(let all): apply(all)
        case .failure(let error): loadError = String(describing: error)
        }
        changed()
    }

    private func apply(_ all: Projects) {
        favorites = all.favorites.filter { $0.unavailable == nil }
        recent = all.recent.filter { $0.unavailable == nil }
        if let project = shown, (favorites + recent).contains(where: { $0.path == project.path }) { shown = nil }
    }

    /// Adds a project to the host's favorites or removes it, then lists the projects as the host has them.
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
            changed()
        }
    }

    private func loadTree() async {
        do {
            tree = .loaded(try await store.workspaceTree())
        } catch {
            tree = .failed(String(describing: error))
        }
        changed()
    }

    /// The page: `actions` are a project row's own, first in it (the root's and Change Project's differ); `failure` (the
    /// owner's, an opening that failed) shows over the page's own; `left` runs when a step pushed over another page is
    /// left.
    func page(
        title: String, actions: (ProjectEntry) -> [PickerAction], failure owner: String? = nil,
        left: (@MainActor () -> Void)? = nil
    ) -> PickerPage {
        let listed = [shown].compactMap { $0 } + favorites + recent
        var sections = [
            PickerSection(nil, items: [shown].compactMap { $0 }.map { projectItem($0, actions: actions) }),
            PickerSection("Favorites", items: favorites.map { projectItem($0, actions: actions) }),
            PickerSection("Recent", items: recent.map { projectItem($0, actions: actions) }),
        ]
        let listedPaths = Set(listed.map(\.path))
        var failure = owner ?? loadError
        var loading = false
        switch tree {
        case .loading:
            loading = listed.isEmpty && loadError == nil
        case .failed(let message):
            failure = failure ?? message
        case .loaded(let tree):
            let rows = ProjectTree.rows(tree, open: openFolders).compactMap {
                treeItem($0, listed: listedPaths, actions: actions)
            }
            sections.append(PickerSection(tree.truncated ? "On Disk (partly read)" : "On Disk", items: rows))
        }
        return PickerPage(
            context: .projects, title: title, placeholder: "Search projects", sections: sections,
            status: failure.map(PickerStatus.failed) ?? (loading ? .loading : .ready),
            empty: "No projects under the roots",
            left: left,
            toggle: { [weak self] id, open in
                guard let self, let path = Self.treePath(id) else { return }
                if open { openFolders.insert(path) } else { openFolders.remove(path) }
                changed()
            })
    }

    /// A folder or project of the tree. A project listed above (a favorite, a recent one) is in the tree too, for
    /// browsing, but a search lists it once, above.
    private func treeItem(
        _ row: ProjectTreeRow, listed: Set<String>, actions: (ProjectEntry) -> [PickerAction]
    ) -> PickerItem? {
        let place = PickerTreePlace(
            depth: row.depth, parent: row.parent.map(Self.treeID),
            kind: {
                switch row.kind {
                case .folder(let open): .branch(open: open)
                case .project: .leaf
                }
            }())
        switch row.kind {
        case .folder(let open):
            return PickerItem(
                id: Self.treeID(row.path), title: row.name, systemImage: open ? "folder.fill" : "folder",
                kind: .folder,
                actions: [
                    PickerAction(.folderToggle, title: open ? "Close" : "Open") { [weak self] in
                        guard let self else { return }
                        if open { openFolders.remove(row.path) } else { openFolders.insert(row.path) }
                        changed()
                    }
                ] + Self.copyActions(row.path),
                tree: place, visibility: .browsing)
        case .project:
            let project = ProjectEntry(path: row.path, name: row.name)
            // In an open folder it's browsed; under a closed one only a search finds it, and a project listed above is
            // found there instead.
            let visibility: PickerVisibility
            switch (row.shown, listed.contains(row.path)) {
            case (true, true): visibility = .browsing
            case (true, false): visibility = .always
            case (false, false): visibility = .searching
            case (false, true): return nil
            }
            return projectItem(
                project, actions: actions, id: Self.treeID(row.path), tree: place, visibility: visibility)
        }
    }

    /// A tree row's id: apart from the same project's row above it, so selecting one doesn't select the other.
    static func treeID(_ path: String) -> String { treePrefix + path }

    /// The path a tree row's id stands for; nil for another row.
    private static func treePath(_ id: String) -> String? {
        id.hasPrefix(treePrefix) ? String(id.dropFirst(treePrefix.count)) : nil
    }

    private static let treePrefix = "tree:"

    private func projectItem(
        _ project: ProjectEntry, actions: (ProjectEntry) -> [PickerAction], id: String? = nil,
        tree: PickerTreePlace? = nil,
        visibility: PickerVisibility = .always
    ) -> PickerItem {
        var all = actions(project)
        let favorite = favorites.contains { $0.path == project.path }
        all.append(
            PickerAction(
                .projectToggleFavorite, title: favorite ? "Remove from Favorites" : "Add to Favorites",
                systemImage: favorite ? "star.slash" : "star", group: "Project"
            ) { [weak self] in self?.setFavorite(project, !favorite) })
        all += Self.copyActions(project.path)
        return PickerItem(
            id: id ?? project.path, title: project.name, subtitle: Self.abbreviated(project.path),
            systemImage: "shippingbox", keywords: [Self.relative(project.path)], kind: .project, actions: all,
            tree: tree, visibility: visibility)
    }

    /// A path's Copy actions, grouped in ⌘K: the absolute path, the path from the home folder (`~/…`), the folder's
    /// name.
    private static func copyActions(_ path: String) -> [PickerAction] {
        [
            PickerAction(.copyAbsolutePath, systemImage: "doc.on.doc", group: "Copy") {
                Pasteboard.copy(path)
            },
            PickerAction(.copyHomeRelativePath, systemImage: "house", group: "Copy") {
                Pasteboard.copy(abbreviated(path))
            },
            PickerAction(.copyFolderName, systemImage: "textformat", group: "Copy") {
                Pasteboard.copy(URL(fileURLWithPath: path).lastPathComponent)
            },
        ]
    }

    /// `~/…` for a path in the home folder.
    static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// The path a search matches after the name: under the home folder, without it (every project shares it).
    private static func relative(_ path: String) -> String {
        let home = NSHomeDirectory() + "/"
        return path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path
    }
}
