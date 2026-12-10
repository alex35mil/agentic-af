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

private func tool(
    _ id: ItemID, _ status: ToolStatus = .done, message: ItemID? = nil,
    kind: JSON = .object(["type": .string("bash"), "command": .string("ls")]), view: JSON = .null,
    started: Int64? = nil, duration: Int64? = nil, actions: [JSON]? = nil
) throws -> Item {
    // The core's action for the kind, unless given.
    let defaultAction: JSON =
        switch kind["type"]?.string {
        case "read": .object(["type": .string("read")])
        case "bash": .object(["type": .string("ran")])
        case "edit", "write": .object(["type": .string("edited"), "file": kind["path"] ?? .string("f")])
        default: .object(["type": .string("used"), "tool": kind["type"] ?? .string("tool")])
        }
    var fields: [String: JSON] = [
        "type": .string("tool"), "id": .integer(Int64(id)), "call_id": .string("c\(id)"),
        "message": message.map { .integer(Int64($0)) } ?? .null, "name": kind["type"] ?? .string("bash"),
        "kind": kind, "view": view, "status": .string(status.rawValue), "preview": .null,
        "truncated": .bool(false), "actions": .array(actions ?? [defaultAction]),
    ]
    if let started { fields["started_at"] = .integer(started) }
    if let duration { fields["duration_ms"] = .integer(duration) }
    return try JSON.object(fields).decode(Item.self)
}

private func read(_ id: ItemID, lines: Int64 = 3) throws -> Item {
    try tool(id, kind: .object(["type": .string("read"), "path": .string("a"), "lines": .integer(lines)]))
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

/// What the entries are, by kind and id: `u`ser, `a`gent, `n`otice, `r`un, `t`ools (with its calls and messages).
private func shape(_ model: SessionModel) -> [String] {
    model.entries.map { entry in
        switch entry {
        case .user(let display): "u\(display.id)"
        case .assistant(let display): "a\(display.id)"
        case .tools(let run):
            "t\(run.id)[\(run.calls.map { "\($0.id)" }.joined(separator: ","))|\(run.messages.map { "\($0)" }.joined(separator: ","))]"
        case .summary(let item): "s\(item.id)"
        case .notice(let item): "n\(item.id)"
        case .run(let item): "r\(item.id)"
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

/// A saved spot is found by its item: an entry's own id, or a call of a run (whose id can change), older than what's
/// loaded, or missing (another view's, or a gap in this one).
@Test func locatingASavedSpot() throws {
    let model = try conversation([try user(10), try agent(11), try tool(12), try tool(13), try agent(14, text: "ok")])
    let spot = { (item: ItemID, view: ViewID) in SavedSpot(view: view, spot: ReadingSpot(entry: item, offset: 0)) }
    #expect(model.locate(spot(10, view)) == .found(10))
    #expect(model.locate(spot(13, view)) == .found(12), "a call: the run that holds it")
    #expect(model.locate(spot(11, view)) == .found(12), "a silent message in the run")
    #expect(model.locate(spot(4, view)) == .older)
    #expect(model.locate(spot(10, view + 1)) == .missing)
    #expect(model.locate(spot(99, view)) == .missing)
    // An empty snapshot (the conversation was replaced since): nothing to look in, so the spot opens at the end.
    #expect(try conversation([]).locate(spot(10, view)) == .missing)
}

/// A silent agent message with no call after it stands alone: a run that just started, before it writes or calls.
@Test func silentMessageAloneStandsAlone() throws {
    var model = try conversation([try user(1), try thinking(2)])
    #expect(shape(model) == ["u1", "a2"])
    try model.apply(.append(try tool(3, .pending, message: 2)))
    #expect(shape(model) == ["u1", "t3[3|2]"])
}

/// A silent message after a block joins it.
@Test func silentMessageAfterARunJoinsIt() throws {
    var model = try conversation([try user(1), try tool(2)])
    try model.apply(.append(try thinking(3)))
    #expect(shape(model) == ["u1", "t2[2|3]"])
    // It writes text: it's its own entry, after the block.
    try model.apply(.delta(item: 3, index: 1, field: .text, text: "Done"))
    #expect(shape(model) == ["u1", "t2[2|]", "a3"])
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

/// A turn ends with its last agent message with something of its own: before the next user message, or at the end. A turn
/// with only tool calls has none. Its copy shows on the run's line right after it (the turn's footer), else on the
/// message. While a run is on, the latest turn isn't settled and offers none.
@Test func turnCopiesSitOnEachSettledTurnsFooter() throws {
    let entries = try conversation([
        try user(1), try agent(2, text: "looking"), try tool(3), try agent(4, text: "done"), try runLine(5),
        try user(6), try tool(7), try user(8), try agent(9, text: "a"), try notice(10),
    ]).entries
    #expect(entries.turnCopies(running: false) == [5: TurnCopy(message: 4), 9: TurnCopy(message: 9)])
    #expect(entries.turnCopies(running: true) == [5: TurnCopy(message: 4)])
}

private func runLine(_ id: ItemID) throws -> Item {
    try JSON.object([
        "type": .string("run"), "id": .integer(Int64(id)), "outcome": .string("done"),
        "text": .string("Cooked in 4s"),
    ])
    .decode(Item.self)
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

/// Only errors count as failed: a rejected or aborted call is its own status.
@Test func onlyErrorsCountAsFailed() throws {
    let model = try conversation([try tool(1, .error), try tool(2, .rejected), try tool(3, .aborted)])
    guard case .tools(let run) = model.entries.first else { throw Unexpected() }
    #expect(run.failed == 1)
    #expect(run.current.id == 3)
}

/// Each kind and the new statuses decode as the core sends them (`cli/src/session/tool_call.rs`).
@Test func toolKindsDecode() throws {
    let codemode = try tool(
        1, .rejected,
        kind: .object([
            "type": .string("codemode"), "code": .string("return 1"),
            "calls": .array([
                .object([
                    "name": .string("bash"), "args": .string("{}"), "status": .string("done"),
                    "duration_ms": .integer(12),
                ]),
                .object([
                    "name": .string("edit"), "args": .string("{}"), "status": .string("rejected"),
                    "error": .string("No."),
                ]),
                .object([
                    "name": .string("review_task"), "args": .string("{}"), "status": .string("done"),
                    "view": .object([
                        "type": .string("review"), "findings": .array([]), "signoff": .string("approved"),
                    ]),
                ]),
            ]),
        ]))
    guard case .tool(let item) = codemode else { throw Unexpected() }
    #expect(item.status == .rejected)
    #expect(
        item.kind
            == .codemode(
                code: "return 1",
                calls: [
                    NestedCall(name: "bash", args: "{}", status: .done, durationMS: 12, error: nil, view: nil),
                    NestedCall(name: "edit", args: "{}", status: .rejected, durationMS: nil, error: "No.", view: nil),
                    NestedCall(
                        name: "review_task", args: "{}", status: .done, durationMS: nil, error: nil,
                        view: .review(findings: [], signoff: .approved)),
                ]))
    let kinds: [(JSON, ToolKind)] = [
        (.object(["type": .string("read"), "path": .string("a")]), .read(path: "a", lines: nil)),
        (.object(["type": .string("edit"), "path": .string("a")]), .edit(path: "a")),
        (.object(["type": .string("write"), "path": .string("a")]), .write(path: "a")),
        (.object(["type": .string("other")]), .other(input: nil)),
        (.object(["type": .string("other"), "input": .string("q")]), .other(input: "q")),
    ]
    for (json, kind) in kinds {
        guard case .tool(let item) = try tool(2, .aborted, kind: json) else { throw Unexpected() }
        #expect(item.kind == kind)
        #expect(item.status == .aborted)
    }
}

/// A view a tool declared decodes as the core sends it, and its call takes a block even when its kind is one line.
@Test func declaredViewsDecodeAndTakeABlock() throws {
    let finding = JSON.object([
        "id": .string("F1"), "title": .string("T"), "severity": .string("blocking"), "problem": .string("P"),
        "use_case": .string("U"), "impact": .string("I"), "resolution": .string("R"),
    ])
    let item = try tool(
        2, kind: .object(["type": .string("read"), "path": .string("a")]),
        view: .object(["type": .string("review"), "findings": .array([finding]), "signoff": .string("blocked")]))
    guard case .tool(let reviewed) = item, case .review(let findings, let signoff)? = reviewed.view else {
        throw Unexpected()
    }
    #expect(signoff == .blocked)
    #expect(findings.first?.useCase == "U" && findings.first?.userDecision == nil)
    let model = try conversation([try read(1), item, try read(3)])
    guard case .tools(let run) = model.entries.first else { throw Unexpected() }
    #expect(run.calls.map(\.id) == [1, 2, 3])
}

/// A block runs while its current call runs, from that call's start; once every call ended it's finished (or stopped,
/// when the last was aborted), saying what its calls did.
@Test func aToolRunsProgressFollowsItsCalls() throws {
    let running = try conversation([
        tool(1, started: 1_000, duration: 500), tool(2, .running, started: 2_000),
    ])
    #expect(try run(running, 0).progress == .running(started: 2_000))
    let finished = try conversation([try tool(1), try tool(2, .error)])
    guard case .finished(let summary) = try run(finished, 0).progress else { throw Unexpected() }
    #expect(summary.text == "Ran 2 commands")
    let stopped = try conversation([try tool(1), try tool(2, .aborted)])
    guard case .stopped = try run(stopped, 0).progress else { throw Unexpected() }
}

/// An ended block's time is its calls' times added up; without any, it has none.
@Test func aToolRunsDurationAddsItsCalls() throws {
    let timed = try conversation([
        try tool(1, started: 1_000, duration: 500), try tool(2, started: 2_000, duration: 1_250), try tool(3),
    ])
    guard case .finished(let summary) = try run(timed, 0).progress else { throw Unexpected() }
    #expect(summary.duration == 1_750)
    let untimed = try conversation([try tool(1)])
    guard case .finished(let none) = try run(untimed, 0).progress else { throw Unexpected() }
    #expect(none.duration == nil)
}

/// A block's line: a clause per action in the order each first shows, edits by their files (three, then how many more),
/// other tools by name.
@Test func aToolRunsSummaryNamesWhatItDid() throws {
    let edit = { (id: ItemID, path: String) in
        try tool(id, kind: .object(["type": .string("edit"), "path": .string(path)]))
    }
    let action = { (fields: [String: JSON]) in JSON.object(fields) }
    // A codemode call: the calls its script made, never "codemode".
    let script = try tool(
        9, kind: .object(["type": .string("codemode"), "code": .string("x"), "calls": .array([])]),
        actions: [
            action(["type": .string("called"), "server": .string("GitHub")]),
            action(["type": .string("called"), "server": .string("GitHub")]),
            action(["type": .string("used"), "tool": .string("publish_plan")]),
            action(["type": .string("fetched")]),
        ])
    let search = try tool(
        10, kind: .object(["type": .string("other")]), actions: [action(["type": .string("searched")])])
    let review = try tool(
        11, kind: .object(["type": .string("other")]),
        actions: [action(["type": .string("reviewed"), "signoff": .string("approved")])])
    let model = try conversation([
        try read(1), try tool(2), try read(3), try edit(4, "a.rs"), try edit(5, "b.rs"), try edit(6, "a.rs"), script,
        search, review,
    ])
    guard case .finished(let summary) = try run(model, 0).progress else { throw Unexpected() }
    #expect(
        summary.text
            == "Read 2 files · Ran 1 command · Edited a.rs, b.rs · Called GitHub 2 times · Used publish_plan · "
            + "Fetched 1 page · Searched the web · Review: approved")
    let many = try conversation((1...5).map { try edit(ItemID($0), "f\($0).rs") })
    guard case .finished(let edits) = try run(many, 0).progress else { throw Unexpected() }
    #expect(edits.text == "Edited f1.rs, f2.rs, f3.rs +2 more")
}

/// A call's time reads finer under 10 seconds, so short calls add up to their block's total.
@Test func preciseDurationsReadShortCalls() {
    #expect(Durations.precise(milliseconds: 52) == "52ms")
    #expect(Durations.precise(milliseconds: 1_000) == "1s")
    #expect(Durations.precise(milliseconds: 1_349) == "1.3s")
    #expect(Durations.precise(milliseconds: 9_960) == "10s")
    #expect(Durations.precise(milliseconds: 63_900) == "1m 3s")
}

private struct Unexpected: Error {}
