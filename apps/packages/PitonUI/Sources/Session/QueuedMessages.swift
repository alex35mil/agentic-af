import PitonKit
import SwiftUI

/// The messages waiting for the agent, at the end of the conversation: each as the user's message it'll be, tagged Steer
/// or Follow-up, until it's delivered. A message open in the prompt box says so; one kept after an abort says it waits
/// for the user. Each has its actions in a menu: Edit, Send Now, Switch, Remove.
struct QueuedMessagesView: View {
    let queue: Queue
    let session: SessionKey
    let images: ImageLibrary
    /// Runs a change; its outcome (a refusal) is the caller's to show.
    let change: (QueueChange) -> Void
    /// Opens a message in the prompt box.
    let edit: (QueuedMessage) -> Void

    var body: some View {
        ForEach(queue.messages) { message in
            QueuedMessageView(message: message, session: session, images: images, change: change, edit: edit)
        }
    }
}

private struct QueuedMessageView: View {
    let message: QueuedMessage
    let session: SessionKey
    let images: ImageLibrary
    let change: (QueueChange) -> Void
    let edit: (QueuedMessage) -> Void
    @State private var frame: CGRect = .zero
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography
    @Environment(ActionHandler.self) private var actions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: theme.space.s) {
                SectionLabel("You", color: theme.accent.fg)
                switch message.lane {
                case .steer: PitonBadge("Steer", role: .accent)
                case .followUp: PitonBadge("Follow-up", role: .info)
                }
                Text(status).font(theme.typography.data(.label)).foregroundStyle(theme.dim).lineLimit(1)
                Spacer(minLength: theme.space.s)
                if message.changeable {
                    Button("Actions", systemImage: "ellipsis") { openMenu() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(PitonButton(.ghost, role: .quiet, size: .s))
                        .help("Edit, send now, switch, or remove")
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .global)
                        } action: {
                            frame = $0
                        }
                }
            }
            if !message.text.isEmpty {
                Text(message.text)
                    .font(typography.content())
                    .foregroundStyle(theme.secondary)
                    .textSelection(.enabled)
            }
            if !message.images.isEmpty {
                ImageStrip(
                    session: session, refs: message.images.map { ImageRef(id: $0.image, mimeType: $0.mimeType) },
                    library: images)
            }
        }
        // The user's message it'll be, quieter than a delivered one, with a dim marker at its edge.
        .pitonCard(border: theme.accent.fg.opacity(0.3), fill: theme.accent.fill.opacity(0.04), marker: theme.dim)
        .opacity(message.state == .sending ? 0.6 : 1)
        #if os(macOS)
            .contextMenu {
                if message.changeable {
                    ForEach(entries) { entry in
                        Button(entry.title, systemImage: entry.systemImage ?? "", action: entry.run)
                    }
                }
            }
        #endif
    }

    private var status: String {
        switch message.state {
        case .waiting:
            message.lane == .steer ? "queued for the next turn" : "queued for after this run"
        case .paused: "kept after the abort: send it when you're ready"
        case .editing: "being edited"
        case .sending: "sending"
        }
    }

    private var entries: [MenuEntry] {
        let other = message.lane == .steer ? "Switch to Follow-up" : "Switch to Steer"
        return [
            MenuEntry(id: "edit", title: "Edit", systemImage: "pencil") { edit(message) },
            MenuEntry(id: "send", title: "Send Now", systemImage: "arrow.up") { change(.sendNow(message.id)) },
            MenuEntry(id: "switch", title: other, systemImage: "arrow.left.arrow.right") {
                change(.switchLane(message.id))
            },
            MenuEntry(id: "remove", title: "Remove", systemImage: "trash", role: .danger) {
                change(.remove(message.id))
            },
        ]
    }

    private func openMenu() {
        let list = PitonMenuList(
            entries: entries.map { entry in
                MenuEntry(
                    id: entry.id, title: entry.title, systemImage: entry.systemImage, role: entry.role
                ) {
                    actions.menu = nil
                    entry.run()
                }
            }, close: { actions.menu = nil })
        actions.menu = WindowMenu(anchor: frame, side: .below, content: AnyView(list))
    }
}
