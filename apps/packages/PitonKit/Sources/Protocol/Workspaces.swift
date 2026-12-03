import Foundation

// The roots' tree of projects the new-session flow lists.
// Mirrored from the daemon: see `Protocol.swift`.

/// A node of the daemon's roots' tree: a folder holding projects somewhere below it, or a project.
public enum WorkspaceNode: Sendable, Hashable, Identifiable, Decodable {
    /// A folder with the projects below it (never empty).
    case group(name: String, path: String, children: [WorkspaceNode])
    /// A project to start sessions in (workers aren't listed).
    case workspace(name: String, path: String)

    public var id: String { path }

    public var path: String {
        switch self {
        case .group(_, let path, _), .workspace(_, let path): path
        }
    }

    public var name: String {
        switch self {
        case .group(let name, _, _), .workspace(let name, _): name
        }
    }

    private enum Keys: String, CodingKey { case kind, name, path, children }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        let name = try c.decode(String.self, forKey: .name)
        let path = try c.decode(String.self, forKey: .path)
        switch kind {
        case "group":
            self = .group(name: name, path: path, children: try c.decode([WorkspaceNode].self, forKey: .children))
        case "workspace": self = .workspace(name: name, path: path)
        default: throw UnknownVariant(kind: "workspace node", value: kind)
        }
    }
}

/// Every project under the daemon's roots, in their folders. `truncated`: the walk stopped early (a root as wide as the
/// home folder); what it found by then is listed.
public struct WorkspaceTree: Sendable, Hashable, Decodable {
    public let roots: [WorkspaceNode]
    public let truncated: Bool

    public init(roots: [WorkspaceNode], truncated: Bool) {
        self.roots = roots
        self.truncated = truncated
    }
}
