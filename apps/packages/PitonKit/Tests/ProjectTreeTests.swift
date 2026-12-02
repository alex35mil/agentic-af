import Foundation
import Testing

@testable import PitonKit

private let tree = WorkspaceTree(
    roots: [
        .group(
            name: "Projects", path: "/p",
            children: [
                .group(
                    name: "apps", path: "/p/apps",
                    children: [
                        .workspace(name: "Draftist", path: "/p/apps/Draftist"),
                        .group(
                            name: "deep", path: "/p/apps/deep",
                            children: [.workspace(name: "X", path: "/p/apps/deep/X")]),
                    ]),
                .workspace(name: "Piton", path: "/p/Piton"),
            ])
    ], truncated: false)

/// One root stands for everything: its children are the top. Closed folders hide their folders but keep their projects,
/// not shown, for a search.
@Test func flattensWithFoldersClosed() {
    let rows = ProjectTree.rows(tree, open: [])
    #expect(rows.map(\.path) == ["/p/apps", "/p/apps/Draftist", "/p/apps/deep/X", "/p/Piton"])
    #expect(rows.map(\.shown) == [true, false, false, true])
    #expect(rows[0].kind == .folder(open: false) && rows[0].depth == 0 && rows[0].parent == nil)
    #expect(rows[2].parent == "/p/apps/deep" && rows[2].depth == 2)
}

@Test func openFoldersShowWhatsInThem() {
    let rows = ProjectTree.rows(tree, open: ["/p/apps"])
    #expect(rows.map(\.path) == ["/p/apps", "/p/apps/Draftist", "/p/apps/deep", "/p/apps/deep/X", "/p/Piton"])
    #expect(rows.map(\.shown) == [true, true, true, false, true])
    #expect(rows[0].kind == .folder(open: true))
    // A folder opened under a closed one stays closed until its parent opens.
    let nested = ProjectTree.rows(tree, open: ["/p/apps/deep"])
    #expect(!nested.contains { $0.path == "/p/apps/deep" })
}

/// Several roots are each a top folder.
@Test func severalRootsStayFolders() {
    let two = WorkspaceTree(
        roots: tree.roots + [.group(name: "Work", path: "/w", children: [.workspace(name: "Y", path: "/w/Y")])],
        truncated: false)
    #expect(ProjectTree.rows(two, open: []).filter(\.shown).map(\.path) == ["/p", "/w"])
}
