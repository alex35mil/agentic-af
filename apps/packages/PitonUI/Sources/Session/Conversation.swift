import PitonKit
import SwiftUI

/// One conversation entry: a user message, an agent message, a block of tool calls, a summary, a notice, or a run's end.
/// It draws what the model already worked out (`ConversationEntry`): nothing here parses text or groups items on a
/// redraw.
struct EntryView: View {
    let entry: ConversationEntry
    /// An agent message ends its turn (`SessionModel.turnEnds`): it offers a copy of its text.
    var endsTurn = false
    let store: Store
    let session: SessionKey
    let images: ImageLibrary

    var body: some View {
        switch entry {
        case .user(let user):
            UserView(
                markdown: user.markdown, refs: user.images, timestamp: user.item.timestamp,
                delivery: user.item.delivery, session: session, images: images, highlighter: CodeHighlighter(store))
        case .assistant(let message):
            AssistantView(
                timestamp: message.item.timestamp, markdown: message.markdown,
                copy: endsTurn ? { message.item.text } : nil, error: message.item.error,
                highlighter: CodeHighlighter(store))
        case .tools(let run):
            ToolRunView(run: run, store: store, session: session, images: images)
        case .summary(let summary):
            SummaryView(summary: summary)
        case .notice(let notice):
            PitonBanner(notice.text, role: Role(notice.level), style: .row)
        case .run(let run):
            RunLineView(run: run)
        case .other(let other):
            SectionLabel(other.role)
        }
    }
}

/// A message's header: who sent it (the agent with its robot), when, and a tag (how a queued message was sent).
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
    /// The message's text as Markdown, each newline a line break; nil when it has none.
    let markdown: MarkdownDocument?
    let refs: [ImageRef]
    let timestamp: Int64?
    let delivery: Delivery?
    let session: SessionKey
    let images: ImageLibrary
    let highlighter: CodeHighlighter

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
            if let markdown {
                PitonMarkdown(document: markdown, highlighter: highlighter)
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

/// The run pi is working on, after the conversation's last entry: the spinner, the active verb the core picked
/// ("Cooking spaghetti…"), and "· thinking", muted, while the model thinks: the conversation's one live indicator. It
/// redraws only when what the run does changes.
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
            if let doing {
                Text("· \(doing)")
                    .font(theme.typography.data(.caption))
                    .foregroundStyle(theme.dim)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What it's doing, in a word: only thinking, which nothing else shows. Text being written and a tool running show
    /// right above the line.
    private var doing: String? {
        switch run.doing {
        case .thinking?: "thinking"
        case .writing?, .tool?, nil: nil
        }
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

/// An assistant message's header and text. Thinking is never shown, and nothing in it animates: what the run is doing
/// shows at the conversation's end (`ActiveRunView`). The message that ends a turn offers a copy of its text under it.
struct AssistantView: View {
    @Environment(\.theme) private var theme
    let timestamp: Int64?
    /// The message's text, nil when it has none.
    let markdown: MarkdownDocument?
    /// Its Markdown source, read only when copied; nil when it offers no copy (it doesn't end its turn).
    let copy: (() -> String)?
    let error: String?
    let highlighter: CodeHighlighter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MessageHeader(label: "Agent", timestamp: timestamp) {
                RobotMark(size: theme.length("font.caption.size")).foregroundStyle(theme.accent.fg)
            } trailing: {
                EmptyView()
            }
            if let markdown {
                PitonMarkdown(document: markdown, highlighter: highlighter)
            }
            if markdown != nil, let copy {
                // Under its text, at its start: the end of what it says.
                PitonCopyButton("Copy message", edges: [.leading, .vertical], text: copy)
            }
            if let error {
                PitonBanner(error, role: .danger, style: .row)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
