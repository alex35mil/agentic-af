import PitonKit
import SwiftUI

/// One conversation entry: a user message, an agent message, a block of tool calls, a summary, a notice, or a run's end.
/// It draws what the model already worked out (`ConversationEntry`): nothing here parses text or groups items on a
/// redraw.
struct EntryView: View {
    @Environment(\.theme) private var theme
    let entry: ConversationEntry
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @Environment(\.typography) private var typography

    var body: some View {
        switch entry {
        case .user(let user):
            UserView(
                text: user.text, refs: user.images, timestamp: user.item.timestamp, delivery: user.item.delivery,
                session: session, images: images)
        case .assistant(let message):
            AssistantView(
                model: message.item.model, timestamp: message.item.timestamp, activity: message.activity,
                markdown: message.markdown, text: { message.item.text }, error: message.item.error,
                highlighter: CodeHighlighter(store))
        case .tools(let run):
            ToolRunView(run: run, store: store, session: session, images: images)
        case .summary(let summary):
            SummaryView(summary: summary)
        case .notice(let notice):
            HStack(spacing: 8) {
                Rectangle().fill(theme.notice(notice.level)).frame(width: theme.markerWidth, height: theme.space.m)
                Text(notice.text)
                    .font(typography.data(.caption))
                    .foregroundStyle(theme.notice(notice.level))
            }
        case .run(let run):
            RunLineView(run: run)
        case .other(let other):
            SectionLabel(other.role)
        }
    }
}

/// A message's header: who sent it, a detail (the agent's model), when, and a tag (how a queued message was sent).
struct MessageHeader<Leading: View, Trailing: View>: View {
    @Environment(\.theme) private var theme
    let label: String
    var color: Color?
    let timestamp: Int64?
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: theme.space.s) {
            leading
            SectionLabel(label, color: color)
            if let timestamp {
                Text(MessageTime.header(timestamp, now: .now))
                    .font(theme.typography.data(.label))
                    .foregroundStyle(theme.dim)
                    .lineLimit(1)
            }
            trailing
        }
    }
}

struct UserView: View {
    @Environment(\.theme) private var theme
    /// The message's text, without pi's image notes.
    let text: String
    let refs: [ImageRef]
    let timestamp: Int64?
    let delivery: Delivery?
    let session: SessionKey
    let images: ImageLibrary
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MessageHeader(label: "You", color: theme.accent.fg, timestamp: timestamp) {
                EmptyView()
            } trailing: {
                switch delivery {
                case .steer?: PitonBadge("Steered", role: .accent)
                case .followUp?: PitonBadge("Follow-up", role: .info)
                case nil: EmptyView()
                }
            }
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
        // Tinted with the accent and marked at its edge, so it's told from the agent's unboxed messages at a glance.
        .pitonCard(
            border: theme.accent.fg.opacity(0.45), fill: theme.accent.fill.opacity(0.08), marker: theme.accent.fg)
    }
}

/// A run's end: "Cooked in 1m 3s", "Aborted", "Failed".
struct RunLineView: View {
    @Environment(\.theme) private var theme
    let run: RunItem

    var body: some View {
        Text(run.text)
            .font(theme.typography.data(.caption))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var color: Color {
        switch run.outcome {
        case .done: theme.dim
        case .aborted: theme.warning.fg
        case .failed: theme.danger.fg
        }
    }
}

/// The run pi is working on, after the conversation's last entry: the spinner and the active verb the core picked
/// ("Cooking spaghetti…"). Nothing in it changes while the run works, so it costs no redraws.
struct ActiveRunView: View {
    @Environment(\.theme) private var theme
    let run: ActiveRun

    var body: some View {
        HStack(spacing: theme.space.s) {
            PitonSpinner(.inline, label: run.verb)
            Text("\(run.verb)…")
                .font(theme.typography.data(.caption))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The compaction pi is running, after the conversation's last entry: the spinner, "Compacting…", and why. While it
/// runs, pi refuses a manual compaction's prompts; this says what it's waiting for. Nothing in it changes while it runs.
struct ActiveCompactionView: View {
    @Environment(\.theme) private var theme
    let compaction: ActiveCompaction

    var body: some View {
        HStack(spacing: theme.space.s) {
            PitonSpinner(.inline, label: "Compacting")
            Text("Compacting…")
                .font(theme.typography.data(.caption))
                .foregroundStyle(theme.secondary)
            Text(reason)
                .font(theme.typography.data(.caption))
                .foregroundStyle(theme.dim)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reason: String {
        switch compaction.reason {
        case .manual: "manual"
        case .threshold: "context near its limit"
        case .overflow: "context overflow"
        }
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
                    if let tokens {
                        Text(tokens)
                            .font(theme.typography.data(.label))
                            .lineLimit(1)
                    }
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

    /// A compaction's tokens: "150k → 32k tokens", or "from 150k tokens" without pi's estimate after.
    private var tokens: String? {
        switch summary.kind {
        case .compaction(let tokens?):
            switch tokens.after {
            case let after?: "\(TokenCount.text(tokens.before)) → \(TokenCount.text(after)) tokens"
            case nil: "from \(TokenCount.text(tokens.before)) tokens"
            }
        case .compaction(nil), .branch: nil
        }
    }
}

/// An assistant message's header and text. Thinking is never shown: while the model thinks, the header carries an
/// indicator, and it leaves no trace once the message moves on.
struct AssistantView: View {
    @Environment(\.theme) private var theme
    let model: String?
    let timestamp: Int64?
    let activity: AssistantItem.Activity
    /// The message's text, nil when it has none.
    let markdown: MarkdownDocument?
    /// Its Markdown source, as the copy button copies it: read only when copied.
    let text: () -> String
    let error: String?
    let highlighter: CodeHighlighter
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MessageHeader(label: model.map { "Agent · \($0)" } ?? "Agent", timestamp: timestamp) {
                Image(systemName: "diamond").font(.system(size: 9, weight: .bold)).foregroundStyle(theme.accent.fg)
            } trailing: {
                switch activity {
                case .thinking:
                    ThinkingIndicator()
                case .responding:
                    PitonSpinner(.header, label: "Responding")
                case .finished:
                    EmptyView()
                }
                if markdown != nil {
                    PitonCopyButton("Copy message", text: text)
                        .glyphEdge(.vertical)
                }
            }
            if let markdown {
                PitonMarkdown(document: markdown, highlighter: highlighter)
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
struct ThinkingIndicator: View {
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
