import PitonKit
import SwiftUI

/// Where a prompt box's model and thinking level come from, and where a choice goes: a session not running yet saves
/// it with its launch (a new session's draft, a failed first run), a live session tells its pi.
enum ModelSource: Equatable {
    /// A new session's draft: the list is its project's; a choice retargets the draft.
    case draft(DraftTarget)
    /// A failed first run: the list is its project's; a choice is saved for its retry.
    case firstRun(SessionKey)
    /// A live session: the list is its pi's; a choice takes effect from the next turn.
    case live(SessionKey)

    var listFor: ModelsFor {
        switch self {
        case .draft(let target): .target(target)
        case .firstRun(let key), .live(let key): .session(key)
        }
    }
}

/// The model picker and the thinking-level picker, for any prompt box. What they show: a live session's model and level
/// from its view state (`current`); otherwise the choice over the list's defaults. The list loads when a picker opens,
/// or at once when nothing's shown yet (a new session). `choose` gets a new choice (the caller saves or sends it). The
/// keys (`change_model`, `change_thinking`) open them as a click does.
struct ModelControls: View {
    let store: Store
    let source: ModelSource
    /// What's chosen: a session not running yet's. A live session passes its pi's model and level.
    let choice: ModelChoice
    /// A live session's model and level, from its view state: shown even before the list loads.
    var current: (model: ModelOption?, thinking: ThinkingLevel?)?
    let choose: (ModelChoice) -> Void
    @State private var list: Load = .idle
    /// The source `list` is for: a reply for another is dropped.
    @State private var listed: ModelSource?
    @Environment(\.theme) private var theme
    @Environment(ActionHandler.self) private var actions

    private enum Load: Equatable {
        case idle
        case loading
        case loaded(ModelList)
        case failed(String)
    }

    var body: some View {
        HStack(spacing: theme.space.xs) {
            PitonPicker(
                selection: Binding(get: { model?.ref }, set: { ref in pick(model: ref) }),
                options: modelOptions, label: model?.name ?? "Default model", systemImage: "cpu",
                title: "Model", opening: actions.promptRequests.model, open: load)
            PitonPicker(
                selection: Binding(get: { thinking }, set: { level in pick(thinking: level) }),
                options: .given(levels.map { PickerOption(value: $0, title: Self.title($0)) }),
                label: Self.title(thinking), systemImage: "ellipsis.bubble", title: "Thinking",
                opening: actions.promptRequests.thinking
            )
            .disabled(levels.count < 2)
        }
        // A session not running yet shows what it would start with, so its list loads at once; a live session's
        // state already says. Another source (a new session's mode or checkout) has its own list: load it again.
        .task(id: source) {
            list = .idle
            listed = source
            switch source {
            case .draft, .firstRun: load()
            case .live: break
            }
        }
    }

    /// The model shown: a live session's, else the chosen one, else pi's default, as the list names it.
    private var model: ModelOption? {
        if let current { return current.model }
        switch list {
        case .loaded(let list): return list.effective(choice).model
        case .idle, .loading, .failed: return nil
        }
    }

    private var thinking: ThinkingLevel {
        if let current { return current.thinking ?? .off }
        switch list {
        case .loaded(let list): return list.effective(choice).thinking
        case .idle, .loading, .failed: return choice.thinking ?? .off
        }
    }

    /// The levels the shown model supports; a model that doesn't reason has `off` alone.
    private var levels: [ThinkingLevel] { model?.thinking ?? [thinking] }

    private var modelOptions: PickerOptions<ModelRef?> {
        switch list {
        case .idle, .loading: .loading
        case .failed(let message): .failed(message)
        case .loaded(let list):
            .given(
                list.models.map { PickerOption(value: $0.ref, title: $0.name, subtitle: "\($0.provider)/\($0.id)") })
        }
    }

    private func load() {
        switch list {
        case .loading, .loaded: return
        case .idle, .failed: break
        }
        list = .loading
        let asked = source
        Task {
            let loaded: Load
            do {
                loaded = .loaded(try await store.models(for: asked.listFor))
            } catch {
                loaded = .failed(String(describing: error))
            }
            // A reply for a source the box has left behind (the mode changed meanwhile) is dropped.
            if asked == listed { list = loaded }
        }
    }

    private func pick(model ref: ModelRef?) {
        guard let ref else { return }
        var next = choice
        next.model = ref
        // The level stays when the new model supports it; else pi's clamping decides, and the picker shows it.
        choose(next)
    }

    private func pick(thinking level: ThinkingLevel) {
        var next = choice
        next.thinking = level
        choose(next)
    }

    static func title(_ level: ThinkingLevel) -> String {
        switch level {
        case .off: "Thinking off"
        case .minimal: "Minimal"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra high"
        case .max: "Max"
        }
    }
}
