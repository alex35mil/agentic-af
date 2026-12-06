import PitonKit
import SwiftUI

/// The layout part of Settings > Appearance: how wide the conversation column gets, and how much a session card shows.
/// The host's (`config.client.toml`, `[layout]`), each written to the device section that's in effect here (every
/// device when none is yet), as the theme's choices are.
struct LayoutChoice: View {
    let store: Store
    @Environment(\.theme) private var theme

    var body: some View {
        Section {
            LabeledContent {
                HStack(spacing: theme.space.s) {
                    if isSet {
                        Button("Use the default width", systemImage: "arrow.counterclockwise") {
                            write(.null, to: LayoutPreferences.columnMaxWidthKey)
                        }
                        .buttonStyle(PitonButton(.icon, role: .quiet, size: .s))
                        .help("Use the default width")
                    }
                    PitonStepper(
                        "Conversation Width", value: width, in: LayoutPreferences.columnMaxWidthRange, step: 20,
                        unit: "pt")
                }
            } label: {
                Text("Conversation Width")
                Text("The widest the history and the prompt box get; the window's extra room is left around them.")
            }
            LabeledContent {
                PitonSegmented(selection: cards, options: [(.normal, "Normal"), (.compact, "Compact")])
                    .fixedSize()
            } label: {
                Text("Session Cards")
                Text("Normal shows where a session runs, its state, item, and activity; compact, one line.")
            }
        } header: {
            Text("Layout")
        }
        .disabled(store.daemon == nil)
    }

    private var isSet: Bool { store.daemon.flatMap(LayoutPreferences.columnMaxWidth(in:)) != nil }

    /// The host's cards for this device, or the default.
    private var cards: Binding<SessionCards> {
        Binding(
            get: { LayoutPreferences().sessionCards(store.daemon) },
            set: { write(.string($0.rawValue), to: LayoutPreferences.sessionCardsKey) })
    }

    /// The host's width, or the default the stepper starts from.
    private var width: Binding<Int> {
        Binding(
            get: { LayoutPreferences().columnMaxWidth(store.daemon) },
            set: { write(.integer(Int64($0)), to: LayoutPreferences.columnMaxWidthKey) })
    }

    /// The section in effect on this device for `key`, or every device when none is.
    private func section(_ key: String) -> DeviceSection {
        switch store.daemon?.setting(.client, key)?.location {
        case .devices(_, let section): section ?? .default
        case .file, nil: .default
        }
    }

    private func write(_ value: JSON, to key: String) {
        let section = section(key)
        Task { _ = await store.setSetting(.client, key, to: value, target: .section(section)) }
    }
}
