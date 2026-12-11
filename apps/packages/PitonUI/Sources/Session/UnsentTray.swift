import PitonKit
import SwiftUI

/// The session's messages the host doesn't have yet, at the top of its prompt box, inside its outline: one row each,
/// oldest first. They're not the queue ("Queued · N" at the conversation's end holds what the host has); once the host
/// has one, it leaves the tray and shows in the conversation. More than two collapse to "N more".
struct UnsentTray: View {
    let store: Store
    let messages: [Store.Outgoing]
    /// Takes a message back into the box (Edit); nil while the box has content, so it can't overwrite it.
    let edit: ((Store.Outgoing) -> Void)?
    /// Drops a message and its images (Delete).
    let delete: (Store.Outgoing) -> Void
    @State private var expanded = false
    @Environment(\.theme) private var theme

    /// Rows shown before the rest collapse.
    private static let collapsedRows = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, message in
                if index > 0 { Divider().overlay(theme.hairline) }
                UnsentRow(store: store, message: message, edit: edit, delete: delete)
            }
            if hidden > 0 {
                Divider().overlay(theme.hairline)
                Button("\(hidden) more") { withAnimation(.easeOut(duration: 0.15)) { expanded = true } }
                    .buttonStyle(PitonButton(.ghost, role: .quiet, size: .s))
                    .padding(.vertical, theme.space.xs)
            }
        }
    }

    private var shown: [Store.Outgoing] {
        expanded ? messages : Array(messages.prefix(Self.collapsedRows))
    }

    private var hidden: Int { messages.count - shown.count }
}

/// One unsent message: its text on one line, the images with it, where it stands, and its menu.
private struct UnsentRow: View {
    let store: Store
    let message: Store.Outgoing
    let edit: ((Store.Outgoing) -> Void)?
    let delete: (Store.Outgoing) -> Void
    @State private var frame: CGRect = .zero
    @Environment(\.theme) private var theme
    @Environment(ActionHandler.self) private var actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: theme.space.s) {
                    if !message.images.isEmpty {
                        Label("\(message.images.count)", systemImage: "photo")
                            .font(theme.typography.data(.caption)).foregroundStyle(theme.dim)
                            .accessibilityLabel(
                                message.images.count == 1 ? "1 image" : "\(message.images.count) images")
                    }
                    Text(message.text.isEmpty ? " " : message.text)
                        .font(theme.typography.content(.body)).foregroundStyle(theme.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                if case .failed(let reason) = message.state {
                    Text(reason).font(theme.typography.content(.footnote)).foregroundStyle(theme.danger.fg)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            status
            Button("Actions", systemImage: "ellipsis") { openMenu() }
                .buttonStyle(PitonButton(.glyph, role: .quiet))
                .help(help)
                .fixedSize()
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    frame = $0
                }
                .glyphEdge([.trailing, .vertical])
        }
        .padding(.vertical, theme.space.xs)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var status: some View {
        switch message.state {
        case .failed:
            Text("Refused").font(theme.typography.content(.footnote)).foregroundStyle(theme.danger.fg)
        case .sending:
            // A send that went out may be with pi already: it isn't "not sent", whatever the link says now.
            if store.link.isConnected || message.written {
                HStack(spacing: theme.space.xs) {
                    PitonStatusDot(color: theme.accent.fg, label: "Sending")
                    Text("Sending").font(theme.typography.content(.footnote)).foregroundStyle(theme.dim)
                }
            } else {
                Text("Not sent").font(theme.typography.content(.footnote)).foregroundStyle(theme.dim)
            }
        }
    }

    private var help: String {
        message.withdrawable ? "Edit or delete" : "It may have reached the agent: it's sent again after reconnecting"
    }

    private var entries: [MenuEntry] {
        guard message.withdrawable else {
            // Its send went out and the reply was lost: it may be with pi, and goes again (once) after reconnecting.
            return [
                MenuEntry(
                    id: "sent", title: "May have reached the agent", subtitle: "Sent again after reconnecting",
                    systemImage: "arrow.triangle.2.circlepath"
                ) {}
            ]
        }
        var entries: [MenuEntry] = []
        if case .failed = message.state {
            entries.append(
                MenuEntry(id: "retry", title: "Retry", systemImage: "arrow.clockwise") { store.retry(message.id) })
        }
        if let edit {
            entries.append(
                MenuEntry(id: "edit", title: "Edit", systemImage: "pencil") { edit(message) })
        }
        entries.append(
            MenuEntry(id: "delete", title: "Delete", systemImage: "trash", role: .danger) { delete(message) })
        return entries
    }

    private func openMenu() {
        let list = PitonMenuList(
            entries: entries.map { entry in
                MenuEntry(
                    id: entry.id, title: entry.title, subtitle: entry.subtitle, systemImage: entry.systemImage,
                    role: entry.role
                ) {
                    actions.menu = nil
                    entry.run()
                }
            }, close: { actions.menu = nil })
        actions.menu = WindowMenu(anchor: frame, side: .above, content: AnyView(list))
    }
}
