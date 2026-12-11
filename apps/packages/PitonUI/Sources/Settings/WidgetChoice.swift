import PitonKit
import SwiftUI

/// The session widgets part of Settings > Appearance: which widgets the session's view shows, in what order, and which
/// start extended. The host's (`config.client.toml`, `[session] widgets`): each change writes the whole list to the
/// device section in effect here (every device when none is yet), as the layout's choices are.
struct WidgetChoice: View {
    let store: Store
    @Environment(\.theme) private var theme

    var body: some View {
        Section {
            ForEach(SessionWidget.allCases) { widget in
                let shown = list.widgets.firstIndex(of: widget)
                LabeledContent {
                    HStack(spacing: theme.space.s) {
                        if let shown {
                            Button("Move up", systemImage: "chevron.up") { write(list.moving(widget, by: -1)) }
                                .buttonStyle(PitonButton(.glyph, role: .quiet))
                                .disabled(shown == 0)
                                .help("Move up")
                            Button("Move down", systemImage: "chevron.down") { write(list.moving(widget, by: 1)) }
                                .buttonStyle(PitonButton(.glyph, role: .quiet))
                                .disabled(shown == list.entries.count - 1)
                                .help("Move down")
                        }
                        if widget.extends {
                            PitonSegmented(
                                selection: extended(widget), options: [(false, "Default"), (true, "Extended")]
                            )
                            .fixedSize()
                            .disabled(shown == nil)
                        }
                        Toggle(widget.title, isOn: shownBinding(widget))
                            .labelsHidden()
                            .toggleStyle(PitonToggle())
                    }
                } label: {
                    Text(widget.title)
                    Text(widget.detail)
                }
            }
        } header: {
            Text("Session Widgets")
        }
        .disabled(store.daemon == nil)
    }

    private var list: SessionWidgetList { SessionWidgetPreferences().widgets(store.daemon) }

    private func shownBinding(_ widget: SessionWidget) -> Binding<Bool> {
        Binding(
            get: { list.widgets.contains(widget) },
            set: { write(list.showing(widget, $0)) })
    }

    private func extended(_ widget: SessionWidget) -> Binding<Bool> {
        Binding(
            get: { list.extended.contains(widget) },
            set: { write(list.extending(widget, $0)) })
    }

    private func write(_ list: SessionWidgetList) {
        Task { await store.setClientSetting(SessionWidgetPreferences.key, to: list.json) }
    }
}

extension SessionWidget {
    var title: String {
        switch self {
        case .work: "Work"
        case .diff: "Diff"
        case .context: "Context"
        case .limits: "Limits"
        case .environment: "Environment"
        }
    }

    var detail: String {
        switch self {
        case .work: "The tracker item, its plan, and its pull requests."
        case .diff: "What the checkout changes against its base."
        case .context: "How full the context window is."
        case .limits: "The account's 5-hour and weekly limits."
        case .environment: "Sandbox or host, clients, and fnox."
        }
    }
}
