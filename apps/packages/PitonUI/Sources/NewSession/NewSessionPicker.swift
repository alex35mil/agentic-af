import PitonKit
import SwiftUI

/// The new-session flow before the prompt: a project (favorites, recent projects, or a folder from the roots), the
/// project's trust question when it needs one, and its tracker items when it has a tracker. ↩ continues where the host
/// says; ⌘↩ and ⌥↩ open an empty prompt in a new worker or the source; ⌘K lists every action (the picker's keymap
/// context, configurable). `open` gets the chosen prompt.
struct NewSessionPicker: View {
    @Environment(\.theme) private var theme
    @State private var flow: NewSessionFlow
    @Environment(ActionHandler.self) private var actions
    @Environment(\.typography) private var typography
    let close: () -> Void

    init(store: Store, start: PickerStart, open: @escaping (NewSession, String) -> Void, close: @escaping () -> Void) {
        _flow = State(initialValue: NewSessionFlow(store: store, start: start, open: open))
        self.close = close
    }

    var body: some View {
        NavigationStack {
            Group {
                switch flow.steps.step {
                case .project, .trust, .workers:
                    projectStep
                case .tracker(let opened):
                    TrackerStep(store: flow.store, project: opened) { item in
                        flow.steps.chose(item: item)
                    } back: {
                        flow.steps.back()
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 520, idealWidth: 600, minHeight: 420, idealHeight: 520)
        #else
            // A sheet's keys reach only its own shortcuts on iPadOS: its keymap context's, through the handler.
            .background { PickerKeys(handler: actions) }
        #endif
        .task { await flow.load() }
        .onAppear { actions.pickerActions = flow }
        .onDisappear { if actions.pickerActions === flow { actions.pickerActions = nil } }
        .sheet(item: trustBinding) { pending in
            TrustQuestion(needed: pending.needed) { decision in
                Task { await flow.steps.answered(decision) }
            }
            .modalKeys()
        }
        .modalDismissal(isPresented: trustBinding.wrappedValue != nil) { Task { await flow.steps.answered(nil) } }
        .sheet(item: workersBinding) { choice in
            WorkerChoice(workers: choice.workers) { worker in flow.steps.chose(worker: worker) }
                .modalKeys()
        }
        .modalDismissal(isPresented: workersBinding.wrappedValue != nil) { flow.steps.chose(worker: nil) }
        .sheet(isPresented: $flow.browsing) {
            FolderTree(store: flow.store) { flow.chose($0) }
                .modalKeys()
        }
        .modalDismissal(isPresented: flow.browsing) { flow.browsing = false }
    }

    private var trustBinding: Binding<PendingTrust?> {
        Binding(
            get: {
                if case .trust(_, let needed) = flow.steps.step { PendingTrust(needed: needed) } else { nil }
            },
            set: { _ in })
    }

    private var workersBinding: Binding<PendingWorkers?> {
        Binding(
            get: {
                if case .workers(let project, let workers) = flow.steps.step {
                    PendingWorkers(project: project, workers: workers)
                } else {
                    nil
                }
            },
            set: { _ in })
    }

    private var selection: Binding<String?> {
        Binding(get: { flow.steps.selected }, set: { flow.steps.selected = $0 })
    }

    @ViewBuilder private var projectStep: some View {
        PitonList(selection: selection) {
            Section {
                ForEach(flow.rows) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name).font(typography.content())
                        Text(entry.path).font(typography.data(.caption)).foregroundStyle(theme.dim).lineLimit(1)
                    }
                    .tag(entry.path)
                    .contextMenu { menu }
                }
                Button {
                    flow.browsing = true
                } label: {
                    Label("Choose a folder\u{2026}", systemImage: "folder")
                }
            }
            if let error = flow.error {
                Text(error).font(.caption).foregroundStyle(theme.danger.fg)
            }
        }
        // ↩, ⌘↩, ⌥↩, ⌘K while focus is in the list.
        .keymapContext(.newSessionPicker)
        .navigationTitle("New session")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    menu
                } label: {
                    Label("Actions", systemImage: "command")
                }
                .disabled(flow.steps.selected == nil || flow.steps.opening)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Continue") { flow.perform(.newSessionContinue) }
                    .disabled(!flow.canRun(.newSessionContinue))
            }
        }
        .overlay {
            if flow.steps.opening { ProgressView() }
        }
        .confirmationDialog(
            "Start a session", isPresented: $flow.showingActions, titleVisibility: .hidden
        ) {
            menu
        }
    }

    /// The selected project's actions, each with its shortcut where the keymap gives one.
    @ViewBuilder private var menu: some View {
        Button("Continue") { flow.perform(.newSessionContinue) }
        Button("Tracker Issue\u{2026}") { Task { await flow.steps.go(.tracker) } }
        Button("Empty Prompt in a New Worker") { flow.perform(.newSessionNewWorker) }
        Button("Empty Prompt in the Source") { flow.perform(.newSessionSource) }
        Divider()
        Button("In an Existing Worker\u{2026}") { flow.perform(.newSessionExistingWorker) }
    }
}

#if os(iOS)
    /// Hidden shortcuts for the picker's bindings and Esc (back a step, else close), on a hardware keyboard.
    private struct PickerKeys: View {
        let handler: ActionHandler

        var body: some View {
            ZStack {
                ForEach(chords, id: \.self) { chord in
                    Button("") {
                        if !handler.pressInPicker(chord), ModalStack.closes(chord) { handler.modals.closeTop() }
                    }
                    .keyboardShortcut(KeyEquivalents.shortcut(chord))
                }
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }

        private var chords: [KeyChord] {
            let bound = handler.keymap.active(on: KeymapContext.newSessionPicker.path)
                .filter { $0.context == .newSessionPicker }.map(\.sequence.first)
            return Array(Set(bound + [KeyChord(.escape)]))
        }
    }
#endif

/// The existing workers the flow offers, as a sheet item.
private struct PendingWorkers: Identifiable {
    let project: String
    let workers: [ProjectWorker]
    var id: String { project }
}

/// The trust question the flow is asking, as a sheet item.
private struct PendingTrust: Identifiable {
    let needed: TrustNeeded
    var id: String { needed.id }
}

/// The project's existing workers, to start a session in one.
private struct WorkerChoice: View {
    @Environment(\.theme) private var theme
    let workers: [ProjectWorker]
    let pick: (ProjectWorker?) -> Void

    var body: some View {
        NavigationStack {
            PitonList {
                if workers.isEmpty {
                    Text("No workers").foregroundStyle(theme.secondary)
                }
                ForEach(workers) { worker in
                    Button {
                        pick(worker)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(worker.label.isEmpty ? worker.name : worker.label)
                            Text(worker.name).font(.caption).foregroundStyle(theme.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Existing worker")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pick(nil) }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 360, minHeight: 300)
        #endif
    }
}
