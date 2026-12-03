import Foundation

/// One row of the roots' tree as the new-session flow lists it: a folder (open or closed) or a project, with its depth
/// and the folder it's in.
public struct ProjectTreeRow: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case folder(open: Bool)
        case project
    }

    public let name: String
    public let path: String
    public let depth: Int
    /// The folder it's in; nil at the top.
    public let parent: String?
    public let kind: Kind
    /// False for a project under a closed folder: only a search lists it.
    public let shown: Bool
}

/// The roots' tree (`WorkspaceTree`) flattened into rows, folders opened as `open` says. With one root, its children
/// stand at the top (the root itself is where everything is). Folders under a closed folder aren't rows; the projects
/// under it are, not shown, so a search still finds every project.
public enum ProjectTree {
    public static func rows(_ tree: WorkspaceTree, open: Set<String>) -> [ProjectTreeRow] {
        var rows: [ProjectTreeRow] = []
        let top: [WorkspaceNode]
        switch tree.roots.count {
        case 1:
            switch tree.roots[0] {
            case .group(_, _, let children): top = children
            case .workspace: top = tree.roots
            }
        default:
            top = tree.roots
        }
        for node in top { add(node, depth: 0, parent: nil, shown: true, open: open, into: &rows) }
        return rows
    }

    private static func add(
        _ node: WorkspaceNode, depth: Int, parent: String?, shown: Bool, open: Set<String>,
        into rows: inout [ProjectTreeRow]
    ) {
        switch node {
        case .workspace(let name, let path):
            rows.append(
                ProjectTreeRow(name: name, path: path, depth: depth, parent: parent, kind: .project, shown: shown))
        case .group(let name, let path, let children):
            let isOpen = shown && open.contains(path)
            if shown {
                rows.append(
                    ProjectTreeRow(
                        name: name, path: path, depth: depth, parent: parent, kind: .folder(open: isOpen), shown: true))
            }
            for child in children {
                add(child, depth: depth + 1, parent: path, shown: isOpen, open: open, into: &rows)
            }
        }
    }
}
