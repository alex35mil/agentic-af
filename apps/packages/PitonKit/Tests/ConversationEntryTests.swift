import Foundation
import Testing

@testable import PitonKit

// Items built directly as the daemon sends them, applied to a `SessionModel` through its public changes.

private let session: SessionKey = 7
private let view: ViewID = 1

private func user(_ id: ItemID) throws -> Item {
    try JSON.object(["type": .string("user"), "id": .integer(Int64(id)), "timestamp": .null, "content": .string("hi")])
        .decode(Item.self)
}

private func agent(_ id: ItemID, text: String? = nil, error: String? = nil, streaming: Bool = false) throws -> Item {
    let content: [JSON] = text.map { [.object(["type": .string("text"), "text": .string($0)])] } ?? []
    return try JSON.object([
        "type": .string("assistant"), "id": .integer(Int64(id)), "timestamp": .null, "content": .array(content),
        "streaming": .bool(streaming), "stop_reason": .null, "error": error.map(JSON.string) ?? .null,
        "model": .null,
    ]).decode(Item.self)
}

private func thinking(_ id: ItemID) throws -> Item {
    try JSON.object([
        "type": .string("assistant"), "id": .integer(Int64(id)), "timestamp": .null,
        "content": .array([.object(["type": .string("thinking"), "thinking": .string("hmm")])]),
        "streaming": .bool(true), "stop_reason": .null, "error": .null, "model": .null,
    ]).decode(Item.self)
}

private func tool(_ id: ItemID, _ status: ToolStatus = .done, message: ItemID? = nil) throws -> Item {
    try JSON.object([
        "type": .string("tool"), "id": .integer(Int64(id)), "call_id": .string("c\(id)"),
        "message": message.map { .integer(Int64($0)) } ?? .null, "name": .string("bash"),
        "args": .object(["command": .string("ls")]), "status": .string(status.rawValue), "preview": .null,
        "truncated": .bool(false),
    ]).decode(Item.self)
}

private func notice(_ id: ItemID) throws -> Item {
    try JSON.object([
        "type": .string("notice"), "id": .integer(Int64(id)), "level": .string("info"), "text": .string("n"),
    ])
    .decode(Item.self)
}

private func conversation(_ items: [Item], hasMore: Bool = false) throws -> SessionModel {
    var model = SessionModel(session: session)
    try model.apply(Snapshot(session: session, view: view, seq: 0, items: items, hasMore: hasMore, state: nil))
    return model
}

extension SessionModel {
    fileprivate mutating func apply(_ change: Change) throws {
        try apply(ChangeLine(session: session, seq: seq + 1, change: change))
    }
}

/// What the entries are, by kind and id: `u`ser, `a`gent, `n`otice, `t`ools (with its calls and messages).
private func shape(_ model: SessionModel) -> [String] {
    model.entries.map { entry in
        switch entry {
        case .user(let display): "u\(display.id)"
        case .assistant(let display): "a\(display.id)"
        case .tools(let run):
            "t\(run.id)[\(run.calls.map { "\($0.id)" }.joined(separator: ","))|\(run.messages.map { "\($0)" }.joined(separator: ","))]"
        case .summary(let item): "s\(item.id)"
        case .notice(let item): "n\(item.id)"
        case .other(let item): "o\(item.id)"
        }
    }
}

private func run(_ model: SessionModel, _ index: Int) throws -> ToolRun {
    guard case .tools(let run) = model.entries[index] else { throw Unexpected() }
    return run
}

/// Consecutive calls form one block; agent text, an error, a user message, and a notice each end it. An agent message
/// with only calls joins the block around it.
@Test func runsFormAndBreak() throws {
    let model = try conversation([
        try user(1),
        try agent(2),  // silent: its calls follow
        try tool(3), try tool(4),
        try agent(5),  // silent, between calls
        try tool(6),
        try agent(7, text: "Now this"),
        try tool(8),
        try agent(9, error: "boom"),
        try tool(10),
        try notice(11),
        try tool(12),
        try user(13),
    ])
    #expect(shape(model) == ["u1", "t3[3,4,6|2,5]", "a7", "t8[8|]", "a9", "t10[10|]", "n11", "t12[12|]", "u13"])
}

/// A silent agent message with no call after it stands alone: a run that just started, before it writes or calls.
@Test func silentMessageAloneStandsAlone() throws {
    var model = try conversation([try user(1), try thinking(2)])
    #expect(shape(model) == ["u1", "a2"])
    try model.apply(.append(try tool(3, .pending, message: 2)))
    #expect(shape(model) == ["u1", "t3[3|2]"])
    #expect(try run(model, 1).activity == .thinking)
}

/// A silent message after a block joins it, and the block shows what it's doing.
@Test func silentMessageAfterARunJoinsIt() throws {
    var model = try conversation([try user(1), try tool(2)])
    try model.apply(.append(try thinking(3)))
    #expect(shape(model) == ["u1", "t2[2|3]"])
    #expect(try run(model, 1).activity == .thinking)
    // It writes text: it's its own entry, after the block.
    try model.apply(.delta(item: 3, index: 1, field: .text, text: "Done"))
    #expect(shape(model) == ["u1", "t2[2|]", "a3"])
    #expect(try run(model, 1).activity == .finished)
}

/// The failure count, and the call a collapsed block shows: the newest running one, else the last.
@Test func failedAndCurrent() throws {
    var model = try conversation([try tool(1, .error), try tool(2, .running), try tool(3, .done)])
    var block = try run(model, 0)
    #expect(block.failed == 1)
    #expect(block.current.id == 2)
    try model.apply(.replace(try tool(2, .error)))
    block = try run(model, 0)
    #expect(block.failed == 2)
    #expect(block.current.id == 3)
}

/// A block keeps its id as calls join it, as an earlier page adds calls before it, and when two blocks merge.
@Test func runIdentityIsKept() throws {
    var model = try conversation([try tool(5), try tool(6)], hasMore: true)
    #expect(shape(model) == ["t5[5,6|]"])

    try model.apply(.append(try tool(7)))
    #expect(shape(model) == ["t5[5,6,7|]"], "appending keeps the id")

    model.prepend(ConversationHistory(items: [try user(1), try tool(3), try tool(4)], hasMore: false))
    #expect(shape(model) == ["u1", "t5[3,4,5,6,7|]"], "an earlier page continuing the block keeps its id")

    var merging = try conversation([try tool(1), try agent(2, text: "x", streaming: true), try tool(3)])
    #expect(shape(merging) == ["t1[1|]", "a2", "t3[3|]"])
    // The message between them turns out silent: its text was a placeholder that's now gone.
    try merging.apply(.replace(try agent(2)))
    #expect(shape(merging) == ["t1[1,3|2]"], "merged blocks keep the earlier one's id")
}

/// A block split in two keeps its id in the part that holds that call, and the other part takes its own.
@Test func splitRunsGetDistinctIds() throws {
    var model = try conversation([try tool(3), try tool(4)], hasMore: true)
    model.prepend(ConversationHistory(items: [try tool(1), try agent(2)], hasMore: false))
    #expect(shape(model) == ["t3[1,3,4|2]"])
    try model.apply(.replace(try agent(2, text: "between")))
    #expect(shape(model) == ["t1[1|]", "a2", "t3[3,4|]"])
}

/// Updating an entry in place gives the same entries as grouping everything again.
@Test func inPlaceUpdatesMatchARegroup() throws {
    var model = try conversation([
        try user(1), try thinking(2), try tool(3, .running, message: 2), try agent(4, streaming: true),
    ])
    try model.apply(.replace(try tool(3, .done, message: 2)))
    try model.apply(.delta(item: 4, index: 0, field: .thinking, text: "hm"))
    try model.apply(.append(try tool(5, .running, message: 4)))
    try model.apply(.replace(try tool(5, .error, message: 4)))
    #expect(model.entries == ConversationEntry.group(model.displays, keeping: model.entries))
    #expect(shape(model) == ["u1", "t3[3,5|2,4]"])
    try model.apply(.delta(item: 4, index: 1, field: .text, text: "Answer"))
    #expect(model.entries == ConversationEntry.group(model.displays, keeping: model.entries))
    #expect(shape(model) == ["u1", "t3[3|2]", "a4", "t5[5|]"])
}

/// A catch-up regroups with the ids kept; a reset drops everything.
@Test func catchUpAndReset() throws {
    var model = try conversation([try user(1), try tool(2, .running)])
    try model.apply(
        CatchUp(
            session: session, view: view, seq: 5, items: [try tool(2, .done), try tool(3), try agent(4, text: "ok")],
            state: nil))
    #expect(shape(model) == ["u1", "t2[2,3|]", "a4"])
    try model.apply(.reset)
    #expect(model.entries.isEmpty)
}

/// The latest turn's responses are its agent messages with something of their own, after the last user message: a
/// silent one is part of a tool block. Before any, there are none; a conversation without a user message has its all.
@Test func latestResponses() throws {
    let model = try conversation([
        try user(1), try agent(2, text: "old"), try user(3), try agent(4, text: "first"), try agent(5), try tool(6),
        try notice(7), try agent(8, text: "last"),
    ])
    #expect(model.entries.latestResponses == [4, 8])
    #expect(try conversation([try user(1), try agent(2), try tool(3)]).entries.latestResponses.isEmpty)
    #expect(try conversation([try agent(1, text: "a"), try user(2)]).entries.latestResponses.isEmpty)
    #expect(try conversation([try agent(1, text: "a")]).entries.latestResponses == [1])
}

private struct Unexpected: Error {}
