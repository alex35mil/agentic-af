import PitonKit
import SwiftUI

/// A project's history: every stopped conversation, newest first, recorded by Piton or found in pi's session files
/// (older sessions, ones run outside Piton), and the archived ones whose worker was deleted. Resuming one starts pi on
/// it and opens it; `done` gets its key, or nil. Each can be deleted for good.
struct ProjectHistoryView: View {
    @Environment(\.theme) private var theme
    let store: Store
    let project: String
    let name: String
    let done: (SessionKey?) -> Void
    @State private var sessions: [ProjectHistoryEntry] = []
    @State private var hasMore = false
    @State private var failed: String?
    @State private var busy = false
    /// Whether the first page came (or failed).
    @State private var loaded = false
    /// The entry the delete confirmation asks about.
    @State private var deleting: ProjectHistoryEntry?
    @Environment(\.typography) private var typography

    var body: some View {
        NavigationStack {
            PitonList {
                if let failed {
                    Label(failed, systemImage: "exclamationmark.triangle").foregroundStyle(theme.secondary)
                } else if !loaded {
                    PitonSpinner(.header, label: "Loading")
                } else if sessions.isEmpty {
                    Text("No stopped sessions").foregroundStyle(theme.secondary)
                }
                if let error = store.lastError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
                ForEach(sessions) { session in
                    HStack {
                        row(session)
                        Spacer()
                        switch session {
                        case .session, .file:
                            Button("Resume") { Task { await resume(session) } }
                                .disabled(busy)
                        case .archived:
                            EmptyView()
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = session }
                            .labelStyle(.iconOnly)
                            .disabled(busy)
                    }
                }
                if hasMore {
                    Button("Load more") { Task { await load(more: true) } }
                        .disabled(busy)
                }
            }
            .navigationTitle("\(name) history")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { done(nil) }
                }
            }
            .task { await load(more: false) }
            .alert(
                "Delete this session?",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                presenting: deleting
            ) { session in
                Button("Delete", role: .destructive) { Task { await delete(session) } }
                Button("Cancel", role: .cancel) {}
            } message: { session in
                Text(
                    "\(session.title.map { "“\($0)”" } ?? "It") and its conversation are deleted for good. "
                        + "This can't be undone.")
            }
        }
        // A sheet sizes to its content on the Mac, and a List has none of its own: without a size it shows empty.
        #if os(macOS)
            .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 520)
        #endif
    }

    private func row(_ session: ProjectHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.title ?? "Untitled").lineLimit(1)
            HStack(spacing: 8) {
                switch session {
                case .session(_, _, let checkout, _):
                    Text(checkout.label)
                case .archived(_, _, let worker, _):
                    Text("archived · \(worker)")
                case .file(_, _, let checkout, _):
                    Text(checkout.label)
                    Text("pi session")
                }
            }
            .font(typography.data(.caption))
            .foregroundStyle(theme.secondary)
        }
    }

    private func load(more: Bool) async {
        busy = true
        defer {
            busy = false
            loaded = true
        }
        do {
            let page = try await store.projectHistory(project, before: more ? sessions.last?.updatedAt : nil)
            sessions = (more ? sessions : []) + page.sessions
            hasMore = page.hasMore
            failed = nil
        } catch {
            failed = String(describing: error)
        }
    }

    private func resume(_ session: ProjectHistoryEntry) async {
        busy = true
        defer { busy = false }
        switch session {
        case .session(let key, _, _, _):
            if await store.resume(key) { done(key) }
        case .file(let file, _, _, _):
            if let key = await store.resume(project: project, file: file) { done(key) }
        case .archived:
            break
        }
    }

    private func delete(_ session: ProjectHistoryEntry) async {
        busy = true
        defer { busy = false }
        let deleted =
            switch session {
            case .session(let key, _, _, _), .archived(let key, _, _, _): await store.deleteSession(key)
            case .file(let file, _, _, _): await store.deleteSessionFile(project: project, file: file)
            }
        if deleted { sessions.removeAll { $0.id == session.id } }
    }
}
