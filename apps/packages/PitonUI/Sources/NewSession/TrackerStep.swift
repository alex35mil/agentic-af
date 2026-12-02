import PitonKit
import SwiftUI

/// The new-session flow's tracker step: the project's items by Priority, Recent prefetched beside it (with the forge's
/// incoming pull requests), and a search. ↑↓ move; ←→ switch lists while the field is empty; typing searches after a
/// pause (the list shows the results). A first row starts with no item; Esc goes back to the projects (the picker's
/// key handling, `ActionHandler.pressInPicker`). These keys are the list's own, not keymap actions: they depend on the
/// field.
struct TrackerStep: View {
    let store: Store
    let project: OpenedProject
    let pick: (TrackerItem?) -> Void
    let back: () -> Void
    @State private var list = TrackerList.priority
    @State private var lists: [TrackerList: Load] = [:]
    @State private var query = ""
    @State private var found: Load?
    @State private var selected: String?
    @FocusState private var fieldFocused: Bool
    @Environment(\.typography) private var typography
    @Environment(\.theme) private var theme

    enum Load: Equatable {
        case loading
        case loaded(items: [TrackerItem], problems: [String])
        case failed(String)
    }

    /// The row id of "No issue".
    private static let none = "none"

    private var shown: Load {
        if query.trimmingCharacters(in: .whitespaces).isEmpty { return lists[list] ?? .loading }
        return found ?? .loading
    }

    private var items: [TrackerItem] {
        if case .loaded(let items, _) = shown { items } else { [] }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Picker("List", selection: $list) {
                    Text("Priority").tag(TrackerList.priority)
                    Text("Recent").tag(TrackerList.recent)
                }
                .pickerStyle(.segmented)
                TextField("Search, or #12", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { choose() }
                    .onKeyPress(.upArrow) { move(-1) }
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.leftArrow) { switchList(-1) }
                    .onKeyPress(.rightArrow) { switchList(1) }
            }
            .padding()
            PitonList(selection: $selected) {
                Text("No issue: empty prompt").tag(Self.none)
                switch shown {
                case .loading:
                    ProgressView()
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(theme.secondary)
                case .loaded(let items, let problems):
                    ForEach(problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(typography.data(.caption)).foregroundStyle(theme.secondary)
                    }
                    if items.isEmpty {
                        Text("No open items").foregroundStyle(theme.secondary)
                    }
                    ForEach(items) { item in row(item).tag(item.id) }
                }
            }
        }
        .navigationTitle(project.name)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Projects", systemImage: "chevron.left") { back() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Continue") { choose() }
            }
        }
        .onAppear { fieldFocused = true }
        .task {
            // Both lists at once: switching is instant.
            async let priority: Void = load(.priority)
            async let recent: Void = load(.recent)
            _ = await (priority, recent)
        }
        .task(id: query) { await search() }
        .onChange(of: shown) { _, _ in
            if selected == nil || (selected != Self.none && !items.contains { $0.id == selected }) {
                selected = items.first?.id ?? Self.none
            }
        }
    }

    private func row(_ item: TrackerItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title).lineLimit(2)
            HStack(spacing: 8) {
                if let reference = item.reference { Text(reference) }
                switch item.kind {
                case .epic: Text("Epic")
                case .pullRequest: Text("Pull request")
                case .task, .unclassified: EmptyView()
                }
                switch item.status {
                case .set(let name, _): Text(name)
                case .unset: EmptyView()
                }
                if let priority = item.priority { Text(priority) }
            }
            .font(typography.data(.caption))
            .foregroundStyle(theme.secondary)
        }
    }

    private func load(_ which: TrackerList) async {
        lists[which] = .loading
        do {
            lists[which] = Self.loaded(try await store.trackerIssues(project.path, list: which))
        } catch {
            lists[which] = .failed(String(describing: error))
        }
    }

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            found = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        found = .loading
        do {
            found = Self.loaded(try await store.searchTracker(project.path, query: trimmed))
        } catch {
            found = .failed(String(describing: error))
        }
    }

    private static func loaded(_ listing: TrackerListing) -> Load {
        switch listing {
        case .ready(_, let items, let problems): .loaded(items: items, problems: problems)
        case .workflowsOff, .noTracker: .loaded(items: [], problems: [])
        }
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        let ids = [Self.none] + items.map(\.id)
        let index = selected.flatMap { ids.firstIndex(of: $0) } ?? 0
        selected = ids[min(max(index + offset, 0), ids.count - 1)]
        return .handled
    }

    private func switchList(_ offset: Int) -> KeyPress.Result {
        guard query.isEmpty else { return .ignored }
        list = offset < 0 ? .priority : .recent
        return .handled
    }

    private func choose() {
        pick(items.first { $0.id == selected })
    }
}
