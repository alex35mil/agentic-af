import PitonKit
import SwiftUI

extension TrustNeeded: Identifiable {
    public var id: String { source + grants.joined(separator: "\n") }
}

/// Asks whether to trust a repository before its first session, as a dialog over everything: its committed grants (new
/// ones marked) and what pi would load from it. Trust is the primary action. `answer` gets the decision, or nil to
/// cancel.
struct TrustQuestion: View {
    let needed: TrustNeeded
    let answer: (TrustDecision?) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        PitonDialog(
            title: "Trust \(URL(fileURLWithPath: needed.source).lastPathComponent)?",
            message:
                "Trusting it applies its committed grants and lets pi load its project files. Its restrictions apply either way.",
            actions: [
                DialogAction(title: "Don't Trust", role: .danger) { answer(.declined) },
                DialogAction(title: "Trust", primary: true) { answer(.trusted) },
            ],
            content: details
        ) { answer(nil) }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: theme.space.m) {
            if !needed.grants.isEmpty {
                group("Committed grants") {
                    ForEach(needed.grants, id: \.self) { grant in
                        HStack(spacing: theme.space.s) {
                            Text(grant).font(theme.typography.data(.caption)).foregroundStyle(theme.text)
                            if needed.isNew(grant) { PitonBadge("new", role: .warning) }
                        }
                    }
                }
            }
            if !needed.resources.pi.isEmpty {
                group("pi's project files", note: "Extensions run code in pi's process.") {
                    ForEach(needed.resources.pi, id: \.self) { file in
                        Text(file).font(theme.typography.data(.caption)).foregroundStyle(theme.text)
                    }
                }
            }
            if !needed.resources.mcpServers.isEmpty {
                group("MCP servers") {
                    ForEach(needed.resources.mcpServers, id: \.self) { server in
                        Text(server).font(theme.typography.data(.caption)).foregroundStyle(theme.text)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func group<Rows: View>(_ title: String, note: String? = nil, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            SectionLabel(title)
            rows()
            if let note {
                Text(note).font(theme.typography.content(.footnote)).foregroundStyle(theme.dim)
            }
        }
    }
}

extension WindowDialog {
    /// The trust question as the window's dialog: `answer` gets the decision, or nil when it's canceled (the button,
    /// Esc, ⌘W, a click outside).
    static func trust(_ needed: TrustNeeded, answer: @escaping (TrustDecision?) -> Void) -> WindowDialog {
        WindowDialog(TrustQuestion(needed: needed, answer: answer)) { answer(nil) }
    }
}
