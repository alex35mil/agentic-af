import PitonKit
import SwiftUI

/// The new-session picker's view state around its steps (`NewSessionSteps`, which decides where things go): the
/// projects it offers, the folder tree and action menu being open, and the actions its keymap context runs.
@MainActor
@Observable
final class NewSessionFlow: PickerActions {
    let store: Store
    let steps: NewSessionSteps
    /// The projects offered: favorites, then recent (only those sessions can start in).
    private(set) var projects: [ProjectEntry] = []
    /// A project chosen from the folder tree, or shown on screen, that isn't among them: listed first.
    private(set) var chosen: ProjectEntry?
    private(set) var loadError: String?
    /// The action menu is open.
    var showingActions = false
    /// The folder tree is open.
    var browsing = false

    init(store: Store, start: PickerStart, open: @escaping (NewSession, String) -> Void) {
        self.store = store
        self.steps = NewSessionSteps(host: .of(store), selected: start.project, open: open)
    }

    /// The rows: a folder-tree pick first, then favorites and recent projects, each once.
    var rows: [ProjectEntry] {
        var seen = Set<String>()
        return ([chosen].compactMap { $0 } + projects).filter { seen.insert($0.path).inserted }
    }

    var error: String? { steps.error ?? loadError }

    func load() async {
        do {
            let all = try await store.projectsList()
            projects = (all.favorites + all.recent).filter { $0.unavailable == nil }
            if let selected = steps.selected, !rows.contains(where: { $0.path == selected }) {
                // The project on screen, not among these (a new one): offered too.
                chosen = ProjectEntry(path: selected, name: URL(fileURLWithPath: selected).lastPathComponent)
            } else if steps.selected == nil {
                steps.selected = rows.first?.path
            }
        } catch {
            loadError = String(describing: error)
        }
    }

    /// A project chosen in the folder tree: back in the picker, selected.
    func chose(_ path: String) {
        chosen = ProjectEntry(path: path, name: URL(fileURLWithPath: path).lastPathComponent)
        steps.selected = path
        browsing = false
    }

    // MARK: PickerActions

    func canRun(_ action: AppAction) -> Bool {
        // The tracker step's keys are its list's own (↩ picks an item there).
        guard case .project = steps.step, steps.selected != nil, !steps.opening else { return false }
        switch action {
        case .newSessionContinue, .newSessionNewWorker, .newSessionSource, .newSessionExistingWorker,
            .newSessionActions:
            return true
        case .newSession, .renameSession, .stopSession, .refreshCredentials, .commandPalette, .nextSession,
            .previousSession, .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu:
            return false
        }
    }

    func perform(_ action: AppAction) {
        switch action {
        case .newSessionContinue: Task { await steps.go(.next) }
        case .newSessionNewWorker: Task { await steps.go(.prompt(.newWorker)) }
        case .newSessionSource: Task { await steps.go(.prompt(.source)) }
        case .newSessionExistingWorker: Task { await steps.go(.existingWorker) }
        case .newSessionActions: showingActions = true
        case .newSession, .renameSession, .stopSession, .refreshCredentials, .commandPalette, .nextSession,
            .previousSession, .selectorSecondary, .selectorTertiary, .selectorActions, .selectorMenu:
            break
        }
    }

    func back() -> Bool { steps.back() }

    /// None of the picker's own sheets (trust, folders, workers, the action menu) is open over it.
    var isTopmost: Bool {
        switch steps.step {
        case .trust, .workers: false
        case .project, .tracker: !browsing && !showingActions
        }
    }
}
