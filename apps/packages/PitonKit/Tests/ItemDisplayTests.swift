import Foundation
import Testing

@testable import PitonKit

private let decoder = JSONDecoder()

private func snapshot() throws -> Snapshot {
    let url = try #require(
        Bundle.module.url(forResource: "snapshot.json", withExtension: nil, subdirectory: "Fixtures"))
    return try decoder.decode(Snapshot.self, from: Data(contentsOf: url))
}

private func line(_ seq: UInt64, _ change: Change) -> ChangeLine {
    ChangeLine(session: 7, seq: seq, change: change)
}

/// What each item shows comes from the item: the text without image notes, the Markdown, the tool's summary and preview.
@Test func displayDerivesWhatAnItemShows() throws {
    let snapshot = try snapshot()
    var model = SessionModel(session: 7)
    try model.apply(snapshot)
    #expect(model.items == snapshot.items)
    #expect(model.displays.map(\.id) == snapshot.items.map(\.id))
    guard case .user(_, let text, let images) = model.displays[0],
        case .assistant(_, let activity, let markdown) = model.displays[1],
        case .tool(_, let summary, let preview) = model.displays[2]
    else {
        Issue.record("unexpected items: \(model.displays)")
        return
    }
    #expect(text == "run it" && images.isEmpty)
    #expect(activity == .finished)
    #expect(markdown?.blocks == [.paragraph(AttributedString("Running"))])
    #expect(summary == "ls" && preview == "a\nb")
}

/// Each change recomputes the item it touches: an append, a replace, a delta, older items prepended; a reset drops them.
@Test func displayFollowsEachChange() throws {
    let snapshot = try snapshot()
    var model = SessionModel(session: 7)
    try model.apply(snapshot)
    let note =
        "[Image: original 3604x2440, displayed at 2000x1354. Multiply coordinates by 1.80 to map to original image.]"
    let user = try JSON.object([
        "type": .string("user"), "id": .integer(9), "timestamp": .null,
        "content": .string("look\n\(note)"),
    ]).decode(Item.self)
    try model.apply(line(snapshot.seq + 1, .append(user)))
    guard case .user(_, let text, _) = model.displays.last else { throw Unexpected() }
    #expect(text == "look", "the note isn't shown")

    let streaming = try JSON.object([
        "type": .string("assistant"), "id": .integer(10), "timestamp": .null, "content": .array([]),
        "streaming": .bool(true), "stop_reason": .null, "error": .null, "model": .null,
    ]).decode(Item.self)
    try model.apply(line(snapshot.seq + 2, .append(streaming)))
    try model.apply(line(snapshot.seq + 3, .delta(item: 10, index: 0, field: .text, text: "**bold**")))
    guard case .assistant(_, let activity, let markdown) = model.displays.last else { throw Unexpected() }
    #expect(activity == .responding)
    guard case .paragraph(let text)? = markdown?.blocks.first else { throw Unexpected() }
    #expect(String(text.characters) == "bold", "a delta reparses the message's Markdown")

    let tool = try JSON.object([
        "type": .string("tool"), "id": .integer(3), "call_id": .string("c1"), "message": .integer(2),
        "name": .string("bash"), "args": .object(["command": .string("pwd")]), "status": .string("running"),
        "preview": .string("/tmp\n\(note)"), "truncated": .bool(false),
    ]).decode(Item.self)
    try model.apply(line(snapshot.seq + 4, .replace(tool)))
    guard case .tool(_, let summary, let preview) = model.displays[2] else { throw Unexpected() }
    #expect(summary == "pwd" && preview == "/tmp")
    #expect(model.tools(of: 2).map(\.status) == [.running])

    model.prepend(ConversationHistory(items: [user], hasMore: true))
    #expect(model.displays.count == snapshot.items.count + 2, "known items aren't prepended again")

    try model.apply(line(snapshot.seq + 5, .reset))
    #expect(model.displays.isEmpty && model.items.isEmpty)
}

/// Only lines that start like pi's notes are matched; stripping is unchanged.
@Test func imageNotesMatchOnlyNoteLines() {
    #expect(ImageNotes.isNote("[Image converted from image/heic to image/png.]"))
    #expect(
        ImageNotes.isNote(
            "[Image: original 10x20, displayed at 5x10. Multiply coordinates by 2 to map to original image.]"))
    #expect(!ImageNotes.isNote("[Image converted from a to b.] trailing"))
    #expect(!ImageNotes.isNote(" [Image converted from image/heic to image/png.]"), "a note is a whole line")
    #expect(!ImageNotes.isNote("let x = 1"))
}

private struct Unexpected: Error {}
