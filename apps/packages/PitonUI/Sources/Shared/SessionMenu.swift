import PitonKit
import SwiftUI

/// What can be done to a session, in a menu: the session view's toolbar and the list's context menu show the same
/// items. Each acts through the window's actions (confirmations included) or the store.
struct SessionMenuItems: View {
    let store: Store
    let session: SessionEntry
    @Environment(ActionHandler.self) private var actions

    var body: some View {
        // A bare pi (`piton attach`) has no record: only stopping it applies.
        if session.kept {
            Button("Rename…", systemImage: "pencil") { actions.rename(session) }
        }
        switch session.state {
        case .live:
            Button("Stop Session…", systemImage: "stop") { actions.confirmStop(session) }
        case .stopped:
            Button("Resume", systemImage: "play") { Task { _ = await store.resume(session.key) } }
        case .failed(.first, _, _, _):
            Button("Discard", systemImage: "xmark") { Task { _ = await store.discardSession(session.key) } }
        case .failed(.resume, _, _, _):
            Button("Cancel Resume", systemImage: "xmark") { Task { _ = await store.discardSession(session.key) } }
        case .creating:
            EmptyView()
        }
        if session.kept {
            switch session.state {
            case .failed, .stopped:
                Divider()
                Button("Delete Session…", systemImage: "trash", role: .destructive) { actions.confirmDelete(session) }
            case .creating, .live:
                EmptyView()
            }
        }
        switch session.checkout {
        case .worker(let name) where session.workspace != nil:
            Divider()
            Button("New Session in This Worker", systemImage: "plus") {
                actions.newPrompt(NewSession(project: session.project, checkout: .worker(name), mode: session.mode))
            }
            Button("Delete Worker \(name)…", systemImage: "trash.square", role: .destructive) {
                actions.confirmDeleteWorker(of: session)
            }
        case .source, .newWorker, .worker:
            EmptyView()
        }
    }
}

extension View {
    /// Asks before deleting `session` for good (set it to show the dialog): its record and pi's conversation file.
    func deleteSessionConfirmation(store: Store, session: Binding<SessionEntry?>) -> some View {
        alert(
            "Delete this session?",
            isPresented: Binding(
                get: { session.wrappedValue != nil },
                set: { if !$0 { session.wrappedValue = nil } }),
            presenting: session.wrappedValue
        ) { info in
            Button("Delete Session", role: .destructive) {
                Task { _ = await store.deleteSession(info.key) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { info in
            Text(
                "\(info.title.map { "“\($0)”" } ?? "It") and its conversation are deleted for good. This can't be undone."
            )
        }
    }
}

/// The worker deletion's confirmation: what the deletion stops, archives, and loses, from the host's check. Plain when
/// nothing else is affected; otherwise each affected thing is named and the confirm button warns. Deleting with a
/// stale check is refused by the host, and the sheet checks again.
struct DeleteWorkerSheet: View {
    let store: Store
    let worker: WorkerToDelete
    /// The session asking: it isn't "another" session in the summary.
    let current: SessionKey?
    let done: () -> Void
    @State private var check: WorkerDeleteCheck?
    @State private var failed: String?
    @State private var deleteSessions = false
    @State private var busy = false
    @Environment(\.typography) private var typography

    var body: some View {
        NavigationStack {
            Form {
                if let check {
                    content(check)
                } else if let failed {
                    Label(failed, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.alert)
                } else {
                    ProgressView()
                }
                if let failed, check != nil {
                    Text(failed).foregroundStyle(Theme.alert).font(.caption)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Delete worker")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { done() }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button(affected ? "Delete Anyway" : "Delete", role: .destructive) { Task { await delete() } }
                        .disabled(check == nil || busy)
                }
            }
            .task { await load() }
        }
        #if os(macOS)
            .frame(minWidth: 460, idealWidth: 520, minHeight: 320, idealHeight: 460)
        #endif
    }

    /// Whether the deletion touches anything besides the asking session: other sessions, or unsaved work.
    private var affected: Bool {
        guard let check else { return false }
        return !check.leftovers.isEmpty || check.sessions.contains { $0.key != current }
    }

    @ViewBuilder private func content(_ check: WorkerDeleteCheck) -> some View {
        Section {
            Text(check.worker.label ?? check.worker.name).font(typography.content())
            Text(check.worker.path).font(typography.data(.caption)).foregroundStyle(Theme.dim)
        }
        let others = check.sessions.filter { $0.key != current }
        let stopping = others.filter { $0.fate == .stops }
        if !stopping.isEmpty {
            Section {
                ForEach(stopping) { Text($0.title ?? "Session \($0.key)") }
            } header: {
                Label("These sessions are running and will stop", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warning)
            }
        }
        let kept = others.filter { $0.fate != .stops }
        if !kept.isEmpty {
            Section(deleteSessions ? "These sessions are deleted" : "These sessions move to the project's History") {
                ForEach(kept) { session in
                    HStack {
                        Text(session.title ?? "Session \(session.key)")
                        Spacer()
                        if session.fate == .removed {
                            Text("no conversation").font(typography.data(.caption)).foregroundStyle(Theme.dim)
                        }
                    }
                }
            }
        }
        if !check.leftovers.isEmpty {
            Section {
                ForEach(Array(check.leftovers.enumerated()), id: \.offset) { _, line in
                    Text(line).font(typography.data(.caption))
                }
            } header: {
                Label("Work that will be lost", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.alert)
            }
        }
        if !check.sessions.isEmpty {
            Section {
                Toggle("Delete all worker sessions", isOn: $deleteSessions)
            } footer: {
                Text(
                    deleteSessions
                        ? "Their conversations are deleted for good."
                        : "Their conversations stay in the project's History, archived.")
            }
        }
    }

    private func load() async {
        do {
            check = try await store.workerDeleteCheck(worker.path)
            failed = nil
        } catch {
            failed = String(describing: error)
        }
    }

    private func delete() async {
        guard let check else { return }
        busy = true
        defer { busy = false }
        switch await store.deleteWorker(check, deleteSessions: deleteSessions) {
        case .deleted?: done()
        case .changed?:
            failed = "The worker changed since this was shown. Check what's listed now and confirm again."
            await load()
        case .refused(let message)?: failed = message
        case nil: failed = store.lastError
        }
    }
}
