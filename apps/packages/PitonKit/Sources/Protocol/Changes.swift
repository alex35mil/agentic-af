import Foundation

// Changes to a session view, applied in order after its snapshot.
// Mirrored from the daemon: see `Protocol.swift`.

public enum DeltaField: String, Codable, Sendable {
    case text
    case thinking
}

public enum Change: Sendable, Hashable {
    case append(Item)
    case replace(Item)
    /// Append `text` to `content[index][field]` of assistant item `item`.
    case delta(item: ItemID, index: Int, field: DeltaField, text: String)
    case state(ViewState)
    /// The conversation was replaced; a new snapshot follows.
    case reset
}

extension Change: Codable {
    private enum Keys: String, CodingKey { case op, item, index, field, text, state }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let op = try c.decode(String.self, forKey: .op)
        switch op {
        case "append": self = .append(try c.decode(Item.self, forKey: .item))
        case "replace": self = .replace(try c.decode(Item.self, forKey: .item))
        case "delta":
            self = .delta(
                item: try c.decode(ItemID.self, forKey: .item),
                index: try c.decode(Int.self, forKey: .index),
                field: try c.decode(DeltaField.self, forKey: .field),
                text: try c.decode(String.self, forKey: .text))
        case "state": self = .state(try c.decode(ViewState.self, forKey: .state))
        case "reset": self = .reset
        default: throw UnknownVariant(kind: "change", value: op)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .append(let item):
            try c.encode("append", forKey: .op)
            try c.encode(item, forKey: .item)
        case .replace(let item):
            try c.encode("replace", forKey: .op)
            try c.encode(item, forKey: .item)
        case .delta(let item, let index, let field, let text):
            try c.encode("delta", forKey: .op)
            try c.encode(item, forKey: .item)
            try c.encode(index, forKey: .index)
            try c.encode(field, forKey: .field)
            try c.encode(text, forKey: .text)
        case .state(let state):
            try c.encode("state", forKey: .op)
            try c.encode(state, forKey: .state)
        case .reset:
            try c.encode("reset", forKey: .op)
        }
    }
}
