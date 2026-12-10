import PitonKit
import SwiftUI

/// One conversation entry: a user message, an agent message, a block of tool calls, a summary, a notice, or a run's end.
/// It draws what the model already worked out (`ConversationEntry`): nothing here parses text or groups items on a
/// redraw.
struct EntryView: View {
    let entry: ConversationEntry
    /// The turn's copy this entry shows (`SessionModel.turnCopies`): on the run's line after the turn's last agent
    /// message, else on that message. Every input is a value or a reference, never a closure, so an entry that didn't
    /// change isn't drawn again while another streams.
    var turnCopy: TurnCopy?
    let store: Store
    let session: SessionKey
    let images: ImageLibrary

    var body: some View {
        switch entry {
        case .user(let user):
            UserView(
                markdown: user.markdown, text: user.text, refs: user.images, timestamp: user.item.timestamp,
                delivery: user.item.delivery, session: session, images: images, highlighter: CodeHighlighter(store))
        case .assistant(let message):
            AssistantView(
                timestamp: message.item.timestamp, markdown: message.markdown,
                copy: turnCopy.map { copy in TurnCopyButton(copy: copy) { message.item.text } },
                error: message.item.error, highlighter: CodeHighlighter(store))
        case .tools(let run):
            ToolRunView(run: run, store: store, session: session, images: images)
        case .summary(let summary):
            SummaryView(summary: summary)
        case .notice(let notice):
            PitonBanner(notice.text, role: Role(notice.level), style: .row)
        case .run(let run):
            RunLineView(
                run: run,
                copy: turnCopy.map { copy in
                    // The message's text when copied, from the model: the line doesn't hold it.
                    TurnCopyButton(copy: copy) { [store, session] in
                        store.models[session]?.displays.last { $0.id == copy.message }.map { display in
                            switch display {
                            case .assistant(let message): message.item.text
                            case .user, .tool, .summary, .notice, .run, .other: ""
                            }
                        } ?? ""
                    }
                })
        case .other(let other):
            SectionLabel(other.role)
        }
    }
}

/// A settled turn's copy of its last agent message, always shown. Its hit room reaches past its leading edge and the
/// side facing the run's verb, so the symbol sits at the column's edge and one space from the verb.
struct TurnCopyButton: View {
    let copy: TurnCopy
    let text: () -> String

    var body: some View {
        PitonCopyButton("Copy response", look: .faint, edges: [.leading, .trailing, .vertical], text: text)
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
    /// Its text as typed: what its copy button copies.
    let text: String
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
                if !text.isEmpty {
                    // In the card's top-right corner, revealed by the pointer over the card.
                    Spacer(minLength: theme.space.s)
                    PitonCopyButton("Copy message", look: .faint, edges: [.trailing, .vertical], reveal: .onHover) {
                        text
                    }
                }
            }
            .cardHeading()
            if let markdown {
                PitonMarkdown(document: markdown, highlighter: highlighter)
            }
            if !refs.isEmpty {
                ImageStrip(session: session, refs: refs, library: images)
            }
        }
        // Tinted with the accent and marked at its edge, so it's told from the agent's unboxed messages at a glance.
        .pitonCard(
            border: theme.accent.fg.opacity(0.45), fill: theme.accent.fill.opacity(0.08), marker: theme.accent.fg
        )
        .copyHoverArea()
    }
}

/// A run's end: "Cooked in 1m 3s", "Aborted", "Failed". The end of a turn whose last agent message has text is its
/// footer: the copy of that message leads it.
struct RunLineView: View {
    @Environment(\.theme) private var theme
    let run: RunItem
    var copy: TurnCopyButton?

    var body: some View {
        HStack(spacing: theme.space.s) {
            if let copy { copy }
            Text(run.text)
                .font(theme.typography.data(.caption))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // It closes the turn above it: as far below its message as a paragraph is from the one before (the paragraph gap
        // and the line spacing TextKit puts above a line), and further from what comes next. Both from the
        // conversation's gap between entries.
        .padding(.top, theme.space.s + theme.lineSpacing - ConversationView.entrySpacing)
        .padding(.bottom, theme.space.xl - ConversationView.entrySpacing)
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
                    // Beside the `COMPACTED` label: a little smaller.
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: typography.points(.label) * 0.9))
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
/// shows at the conversation's end (`ActiveRunView`). The message that ends a turn offers a copy of its text: on the
/// run's line after it (the turn's footer), else under it, when no line follows (a run the core has no line for).
struct AssistantView: View {
    @Environment(\.theme) private var theme
    let timestamp: Int64?
    /// The message's text, nil when it has none.
    let markdown: MarkdownDocument?
    /// The turn's copy, when it shows on this message (no run line follows it).
    let copy: TurnCopyButton?
    let error: String?
    let highlighter: CodeHighlighter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MessageHeader(label: "Agent", timestamp: timestamp) {
                // Muted, as the header's label: the user's messages carry the accent. A little larger than the label.
                RobotMark(size: theme.typography.points(.label) * 1.2).foregroundStyle(theme.dim)
            } trailing: {
                EmptyView()
            }
            if let markdown {
                PitonMarkdown(document: markdown, highlighter: highlighter)
            }
            if let copy {
                // Under its text, at its start: the end of what it says.
                copy
            }
            if let error {
                PitonBanner(error, role: .danger, style: .row)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
