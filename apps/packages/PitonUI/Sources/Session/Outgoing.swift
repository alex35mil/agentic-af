import PitonKit
import SwiftUI

/// A message the daemon hasn't confirmed: sending (or waiting for the connection), or refused.
struct OutgoingView: View {
    @Environment(\.theme) private var theme
    let message: Store.Outgoing
    let store: Store
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch message.state {
            case .sending:
                SectionLabel(store.link == .connected ? "User · sending" : "User · waiting for connection")
            case .failed:
                SectionLabel("User · not sent", color: theme.danger.fg)
            }
            if !message.text.isEmpty {
                Text(message.text).font(typography.content(.message(.text))).foregroundStyle(theme.secondary)
            }
            if message.images > 0 {
                Label(message.images == 1 ? "1 image" : "\(message.images) images", systemImage: "photo")
                    .font(typography.data(.caption)).foregroundStyle(theme.dim)
            }
            switch message.state {
            case .sending:
                EmptyView()
            case .failed(let error):
                Text(error).font(typography.data(.caption)).foregroundStyle(theme.danger.fg).lineLimit(2)
                HStack(spacing: 8) {
                    Button("Retry") { store.retry(message.id) }.buttonStyle(PitonButton(.outline))
                    Button("Discard") { store.discard(message.id) }
                        .buttonStyle(PitonButton(.outline, role: .danger))
                }
            }
        }
        .pitonCard(border: theme.hairline.opacity(0.6), fill: theme.raised.opacity(0.6))
    }
}
