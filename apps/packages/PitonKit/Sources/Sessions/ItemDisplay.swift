import Foundation

/// One conversation item with what the conversation shows of it, worked out once when the item changes (`SessionModel` keeps them
/// current, on the connection's actor) rather than in a view's `body` on every redraw: a message's text without pi's
/// image notes, an agent message's Markdown, a tool call's output preview.
public enum ItemDisplay: Sendable, Hashable, Identifiable {
    case user(UserDisplay)
    case assistant(AssistantDisplay)
    case tool(ToolDisplay)
    case summary(SummaryItem)
    case notice(NoticeItem)
    case run(RunItem)
    case other(OtherItem)

    public init(_ item: Item) {
        self.init(item, previous: nil)
    }

    /// `previous` is the same item's display before it changed: an agent message parses only the Markdown that changed.
    public init(_ item: Item, previous: ItemDisplay?) {
        switch item {
        case .user(let user): self = .user(UserDisplay(user))
        case .assistant(let message):
            let before: AssistantDisplay? =
                switch previous {
                case .assistant(let display)?: display
                case .user?, .tool?, .summary?, .notice?, .run?, .other?, nil: nil
                }
            self = .assistant(AssistantDisplay(message, previous: before))
        case .tool(let tool): self = .tool(ToolDisplay(tool))
        case .summary(let summary): self = .summary(summary)
        case .notice(let notice): self = .notice(notice)
        case .run(let run): self = .run(run)
        case .other(let other): self = .other(other)
        }
    }

    /// The item it shows.
    public var item: Item {
        switch self {
        case .user(let display): .user(display.item)
        case .assistant(let display): .assistant(display.item)
        case .tool(let display): .tool(display.item)
        case .summary(let item): .summary(item)
        case .notice(let item): .notice(item)
        case .run(let item): .run(item)
        case .other(let item): .other(item)
        }
    }

    public var id: ItemID {
        switch self {
        case .user(let display): display.item.id
        case .assistant(let display): display.item.id
        case .tool(let display): display.item.id
        case .summary(let item): item.id
        case .notice(let item): item.id
        case .run(let item): item.id
        case .other(let item): item.id
        }
    }
}

/// A user message: its text without image notes (empty when it has none) and as Markdown, each newline a line break (nil
/// when it has no text), and its images.
public struct UserDisplay: Sendable, Hashable, Identifiable {
    public let item: UserItem
    public let text: String
    public let markdown: MarkdownDocument?
    public let images: [ImageRef]

    public init(_ item: UserItem) {
        let blocks = item.blocks
        self.item = item
        text = blocks.text()
        markdown = text.isEmpty ? nil : MarkdownDocument(text, streaming: false, breaks: .hard)
        images = blocks.images
    }

    public var id: ItemID { item.id }
}

/// An agent message: what it's doing, and its text as Markdown (nil when it has none).
public struct AssistantDisplay: Sendable, Hashable, Identifiable {
    public let item: AssistantItem
    public let activity: AssistantItem.Activity
    public let markdown: MarkdownDocument?

    /// `previous` is the same message's display before its text changed: only the Markdown that changed is parsed.
    public init(_ item: AssistantItem, previous: AssistantDisplay? = nil) {
        let text = item.text
        self.item = item
        activity = item.activity
        markdown =
            text.isEmpty
            ? nil : MarkdownDocument(text, streaming: item.streaming, reusing: previous?.markdown)
        silent =
            item.error == nil
            && !item.blocks.contains { block in
                switch block {
                case .text(let text): !text.isEmpty
                case .thinking, .toolCall, .image, .other: false
                }
            }
    }

    public var id: ItemID { item.id }

    /// It shows nothing of its own: no non-empty text block and no error (a message that only calls tools, or hasn't
    /// written yet). The core's rule (`cli/src/session/entries.rs`), so the entries drawn are the ones its windows count.
    public let silent: Bool
}

/// A tool call, and its output preview without image notes. What it shows of its input is its kind's (`ToolItem.kind`).
public struct ToolDisplay: Sendable, Hashable, Identifiable {
    public let item: ToolItem
    public let preview: String?

    public init(_ item: ToolItem) {
        self.item = item
        preview = item.preview.map(ImageNotes.strip)
    }

    public var id: ItemID { item.id }
}
