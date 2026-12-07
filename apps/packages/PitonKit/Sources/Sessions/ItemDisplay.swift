import Foundation

/// One conversation item with what the conversation shows of it, worked out once when the item changes (`SessionModel` keeps them
/// current, on the connection's actor) rather than in a view's `body` on every redraw: a message's text without pi's
/// image notes, an agent message's Markdown, a tool call's most telling argument and output preview.
public enum ItemDisplay: Sendable, Hashable, Identifiable {
    /// A user message: its text without image notes (empty when it has none), and its images.
    case user(UserItem, text: String, images: [ImageRef])
    /// An agent message: what it's doing, and its text as Markdown (nil when it has none).
    case assistant(AssistantItem, activity: AssistantItem.Activity, markdown: MarkdownDocument?)
    /// A tool call: its most telling argument (a command, a path, a query), and its output preview without image notes.
    case tool(ToolItem, summary: String?, preview: String?)
    case summary(SummaryItem)
    case notice(NoticeItem)
    case other(OtherItem)

    public init(_ item: Item) {
        self.init(item, previous: nil)
    }

    /// `previous` is the same item's display before it changed: an agent message parses only the Markdown that changed.
    public init(_ item: Item, previous: ItemDisplay?) {
        switch item {
        case .user(let user):
            let blocks = user.blocks
            self = .user(user, text: blocks.text(), images: blocks.images)
        case .assistant(let message):
            let text = message.text
            let before: MarkdownDocument? =
                switch previous {
                case .assistant(_, _, let markdown)?: markdown
                case .user?, .tool?, .summary?, .notice?, .other?, nil: nil
                }
            self = .assistant(
                message, activity: message.activity,
                markdown: text.isEmpty
                    ? nil : MarkdownDocument(text, streaming: message.streaming, reusing: before))
        case .tool(let tool):
            self = .tool(tool, summary: Self.summary(of: tool.args), preview: tool.preview.map(ImageNotes.strip))
        case .summary(let summary): self = .summary(summary)
        case .notice(let notice): self = .notice(notice)
        case .other(let other): self = .other(other)
        }
    }

    /// The item it shows.
    public var item: Item {
        switch self {
        case .user(let item, _, _): .user(item)
        case .assistant(let item, _, _): .assistant(item)
        case .tool(let item, _, _): .tool(item)
        case .summary(let item): .summary(item)
        case .notice(let item): .notice(item)
        case .other(let item): .other(item)
        }
    }

    public var id: ItemID {
        switch self {
        case .user(let item, _, _): item.id
        case .assistant(let item, _, _): item.id
        case .tool(let item, _, _): item.id
        case .summary(let item): item.id
        case .notice(let item): item.id
        case .other(let item): item.id
        }
    }

    /// The most telling argument: a command, a path, or a query.
    private static func summary(of args: JSON) -> String? {
        for key in ["command", "path", "file_path", "pattern", "query", "url"] {
            if let value = args[key]?.string { return value }
        }
        return nil
    }
}
