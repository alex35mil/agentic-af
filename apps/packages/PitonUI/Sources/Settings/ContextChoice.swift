import PitonKit
import SwiftUI

/// The context panel part of Settings > Appearance: which boxes it shows, in what order, and which are extended. The
/// host's (`config.client.toml`, `[context]`), written to the device section in effect here (every device when none
/// is yet), as the layout's choices are.
struct ContextChoice: View {
    let store: Store
    @Environment(\.theme) private var theme

    var body: some View {
        Section {
            ForEach(ContextBox.allCases) { box in
                let shown = panels.firstIndex(of: box)
                LabeledContent {
                    HStack(spacing: theme.space.s) {
                        if let shown {
                            Button("Move up", systemImage: "chevron.up") { move(box, by: -1) }
                                .buttonStyle(PitonButton(.glyph, role: .quiet))
                                .disabled(shown == 0)
                                .help("Move up")
                            Button("Move down", systemImage: "chevron.down") { move(box, by: 1) }
                                .buttonStyle(PitonButton(.glyph, role: .quiet))
                                .disabled(shown == panels.count - 1)
                                .help("Move down")
                        }
                        if box.extends {
                            PitonSegmented(
                                selection: extended(box), options: [(false, "Default"), (true, "Extended")]
                            )
                            .fixedSize()
                            .disabled(shown == nil)
                        }
                        Toggle(box.title, isOn: shownBinding(box))
                            .labelsHidden()
                            .toggleStyle(PitonToggle())
                    }
                } label: {
                    Text(box.title)
                    Text(box.detail)
                }
            }
        } header: {
            Text("Context Panel")
        }
        .disabled(store.daemon == nil)
    }

    private var panels: [ContextBox] { ContextPreferences().panels(store.daemon) }

    private func shownBinding(_ box: ContextBox) -> Binding<Bool> {
        Binding(
            get: { panels.contains(box) },
            set: { show in
                var next = panels.filter { $0 != box }
                if show { next.append(box) }
                write(.array(next.map { .string($0.rawValue) }), to: ContextPreferences.panelsKey)
            })
    }

    private func extended(_ box: ContextBox) -> Binding<Bool> {
        Binding(
            get: { ContextPreferences().extended(store.daemon).contains(box) },
            set: { _ in
                write(
                    ContextPreferences.toggled(box, in: ContextPreferences().extended(store.daemon)),
                    to: ContextPreferences.extendedKey)
            })
    }

    private func move(_ box: ContextBox, by offset: Int) {
        var next = panels
        guard let index = next.firstIndex(of: box), next.indices.contains(index + offset) else { return }
        next.swapAt(index, index + offset)
        write(.array(next.map { .string($0.rawValue) }), to: ContextPreferences.panelsKey)
    }

    private func write(_ value: JSON, to key: String) {
        Task { await store.setClientSetting(key, to: value) }
    }
}

extension ContextBox {
    var title: String {
        switch self {
        case .work: "Work"
        case .changes: "Changes"
        case .context: "Context"
        case .limits: "Limits"
        case .environment: "Environment"
        }
    }

    var detail: String {
        switch self {
        case .work: "The tracker item, its plan, and its pull requests."
        case .changes: "What the checkout changes against its base."
        case .context: "How full the context window is."
        case .limits: "The account's 5-hour and weekly limits."
        case .environment: "Sandbox or host, clients, and fnox."
        }
    }
}
