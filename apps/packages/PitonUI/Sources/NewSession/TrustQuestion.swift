import PitonKit
import SwiftUI

extension TrustNeeded: Identifiable {
    public var id: String { source + grants.joined(separator: "\n") }
}

/// Asks whether to trust a repository before its first session: its committed grants (new ones marked) and what pi
/// would load from it. `answer` gets the decision, or nil to cancel.
struct TrustQuestion: View {
    let needed: TrustNeeded
    let answer: (TrustDecision?) -> Void

    var body: some View {
        NavigationStack {
            PitonList {
                Section {
                    Text(
                        "Trusting it applies its committed grants and lets pi load its project files. Its restrictions apply either way."
                    )
                    .font(.callout)
                }
                if !needed.grants.isEmpty {
                    Section("Committed grants") {
                        ForEach(needed.grants, id: \.self) { grant in
                            HStack {
                                Text(grant).font(.caption.monospaced())
                                if needed.isNew(grant) {
                                    Spacer()
                                    Text("new").font(.caption2).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
                if !needed.resources.pi.isEmpty {
                    Section {
                        ForEach(needed.resources.pi, id: \.self) { Text($0).font(.caption.monospaced()) }
                    } header: {
                        Text("pi's project files")
                    } footer: {
                        Text("Extensions run code in pi's process.")
                    }
                }
                if !needed.resources.mcpServers.isEmpty {
                    Section("MCP servers") {
                        ForEach(needed.resources.mcpServers, id: \.self) { Text($0) }
                    }
                }
            }
            .navigationTitle("Trust \(URL(fileURLWithPath: needed.source).lastPathComponent)?")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { answer(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Trust") { answer(.trusted) }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Don't Trust") { answer(.declined) }
                }
            }
        }
    }
}
