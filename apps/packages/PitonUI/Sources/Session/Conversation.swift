import PitonKit
import SwiftUI

/// One conversation entry: a user message, an agent message, a block of tool calls, a summary, or a notice. It draws what
/// the model already worked out (`ConversationEntry`): nothing here parses text or groups items on a redraw.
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
            UserView(text: user.text, refs: user.images, session: session, images: images)
        case .assistant(let message):
            AssistantView(
                model: message.item.model, activity: message.activity, markdown: message.markdown,
                error: message.item.error, highlighter: CodeHighlighter(store))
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
    let markdown: MarkdownDocument?
    let error: String?
    let highlighter: CodeHighlighter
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
                    PitonSpinner(.header, label: "Responding")
                case .finished:
                    EmptyView()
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
