import PitonKit
import SwiftUI

/// One conversation item: a user message, an agent message, a tool call, a summary, or a notice. It draws what the model
/// already worked out (`ItemDisplay`): nothing here parses text on a redraw.
struct ItemView: View {
    @Environment(\.theme) private var theme
    let item: ItemDisplay
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @Environment(\.typography) private var typography

    var body: some View {
        switch item {
        case .user(_, let text, let refs):
            UserView(text: text, refs: refs, session: session, images: images)
        case .assistant(let message, let activity, let markdown):
            AssistantView(model: message.model, activity: activity, markdown: markdown, error: message.error)
        case .tool(let tool, let summary, let preview):
            ToolView(tool: tool, summary: summary, preview: preview, store: store, session: session, images: images)
        case .summary(let summary):
            SummaryView(summary: summary)
        case .notice(let notice):
            HStack(spacing: 8) {
                Rectangle().fill(theme.notice(notice.level)).frame(width: theme.markerWidth, height: theme.space.m)
                Text(notice.text)
                    .font(typography.data(.caption))
                    .foregroundStyle(theme.notice(notice.level))
            }
        case .other(let other):
            SectionLabel(other.role)
        }
    }
}

struct UserView: View {
    @Environment(\.theme) private var theme
    /// The message's text, without pi's image notes.
    let text: String
    let refs: [ImageRef]
    let session: SessionKey
    let images: ImageLibrary
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel("User", color: theme.accent.fg)
            if !text.isEmpty {
                Text(text)
                    .font(typography.content())
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
            }
            if !refs.isEmpty {
                ImageStrip(session: session, refs: refs, library: images)
            }
        }
        .pitonCard(border: theme.accent.fg.opacity(0.45), fill: theme.overlay)
    }
}

struct SummaryView: View {
    @Environment(\.theme) private var theme
    let summary: SummaryItem
    @State private var expanded = false
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9))
                    SectionLabel(title)
                }
                .foregroundStyle(theme.dim)
            }
            .buttonStyle(.plain)
            if expanded {
                Text(summary.text)
                    .font(typography.content(.callout))
                    .foregroundStyle(theme.secondary)
                    .textSelection(.enabled)
            }
        }
        .pitonCard(fill: theme.raised.opacity(0.6))
    }

    private var title: String {
        switch summary.kind {
        case .compaction: "Compacted"
        case .branch: "Branch summary"
        }
    }
}

/// An assistant message's header and text. Thinking is never shown: while the model thinks, the header carries an
/// indicator, and it leaves no trace once the message moves on.
struct AssistantView: View {
    @Environment(\.theme) private var theme
    let model: String?
    let activity: AssistantItem.Activity
    /// The message's text, nil when it has none.
    let markdown: AttributedString?
    let error: String?
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "diamond").font(.system(size: 9, weight: .bold)).foregroundStyle(theme.accent.fg)
                SectionLabel(model.map { "Agent · \($0)" } ?? "Agent")
                switch activity {
                case .thinking:
                    ThinkingIndicator()
                case .responding:
                    ProgressView().controlSize(.mini).tint(theme.accent.fg)
                case .finished:
                    EmptyView()
                }
            }
            if let markdown {
                Text(markdown)
                    .font(typography.content())
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
            }
            if let error {
                Text(error).font(typography.data(.caption)).foregroundStyle(theme.danger.fg)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The header's indicator while the model thinks: a repeating symbol effect, in a fixed frame and its own geometry group,
/// so its frames can't change the header's size. It costs about 11% of the main thread while it runs (`piton-bench`'s
/// `thinking` phase, as before the frame and group); the effect alone in an empty window costs about half that.
private struct ThinkingIndicator: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: "ellipsis.bubble")
            .font(.system(size: 11))
            .foregroundStyle(theme.dim)
            .symbolEffect(.variableColor.iterative, options: .repeating)
            .frame(width: 16, height: 14)
            .geometryGroup()
            .accessibilityLabel("Thinking")
    }
}

/// A tool call: its status, name, and most telling argument; expanded, the output's preview, and the full output (with
/// its images) on request.
struct ToolView: View {
    @Environment(\.theme) private var theme
    let tool: ToolItem
    /// Its most telling argument: a command, a path, or a query.
    let summary: String?
    /// Its output's preview, without image notes.
    let preview: String?
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @State private var expanded = false
    /// The full output, once fetched (the preview is a bounded, text-only tail).
    @State private var full: [ContentBlock]?
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            SectionLabel(statusLabel, color: statusColor)
                            if case .running = tool.status {
                                ProgressView().controlSize(.mini).tint(theme.accent.fg)
                            }
                        }
                        Text(tool.name).font(typography.data(.callout)).foregroundStyle(theme.text)
                        if let summary {
                            Text(summary)
                                .font(typography.data(.caption))
                                .foregroundStyle(theme.secondary)
                                .lineLimit(expanded ? nil : 1)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10))
                        .foregroundStyle(theme.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                if let output = full?.text() ?? preview, !output.isEmpty {
                    ScrollView(.horizontal) {
                        Text(output)
                            .font(typography.data(.caption))
                            .foregroundStyle(theme.secondary)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                    .background(theme.base)
                    .overlay(Rectangle().stroke(theme.hairline, lineWidth: theme.borderWidth))
                }
                if let refs = full?.images, !refs.isEmpty {
                    ImageStrip(session: session, refs: refs, library: images)
                }
                if tool.truncated && full == nil {
                    Button("Show full output") {
                        Task {
                            if let result = await store.toolOutput(session, callID: tool.callID) {
                                full = ContentBlock.blocks(of: result["content"] ?? result)
                            }
                        }
                    }
                    .buttonStyle(PitonButton(.outline))
                }
            }
        }
        .pitonCard(border: statusColor.opacity(0.4), marker: statusColor)
    }

    private var statusLabel: String {
        switch tool.status {
        case .pending: "Tool call · pending"
        case .running: "Tool call · running"
        case .done: "Tool result"
        case .error: "Tool error"
        }
    }

    private var statusColor: Color {
        switch tool.status {
        case .pending: theme.dim
        case .running: theme.accent.fg
        case .done: theme.success.fg
        case .error: theme.danger.fg
        }
    }
}
