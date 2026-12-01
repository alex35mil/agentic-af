import Foundation
import Testing

@testable import PitonKit

/// A fake host: keeps one draft per key the way the daemon does (empty deletes it, an older save loses), and lets a
/// test hold a save until it says so, to type while it's in flight.
@MainActor
private final class FakeHost {
    var drafts: [String: Draft] = [:]
    var saves: [(key: String, text: String)] = []
    /// While set, saves wait here until released.
    var gate: CheckedContinuation<Void, Never>?
    var holding = false

    func save(_ key: String, _ target: DraftTarget, _ text: String, _ at: UInt64) async throws -> Draft? {
        saves.append((key, text))
        if holding { await withCheckedContinuation { gate = $0 } }
        if let kept = drafts[key], kept.updatedAt > at { return kept }
        if text.isEmpty {
            drafts[key] = nil
            return nil
        }
        let draft = try JSON.object([
            "key": .string(key), "text": .string(text), "updated_at": .integer(Int64(at)),
            "target": .object(["kind": .string("session"), "session": .integer(1)]),
        ]).decode(Draft.self)
        drafts[key] = draft
        return draft
    }

    func release() {
        holding = false
        gate?.resume()
        gate = nil
    }
}

@MainActor
private func box(_ host: FakeHost, clock: @escaping @MainActor () -> UInt64) -> PromptDraft {
    PromptDraft(target: .session(1), key: "k", save: host.save, now: clock)
}

@Test @MainActor func typingDuringTheFirstSaveMergesIntoOne() async throws {
    let host = FakeHost()
    var now: UInt64 = 1
    let draft = box(host) {
        now += 1
        return now
    }
    host.holding = true
    draft.edit("f")
    let first = Task { await draft.commit() }
    while host.gate == nil { await Task.yield() }
    // Typed while the first save is in flight: held, not a second create.
    draft.edit("fix")
    await draft.commit()
    #expect(draft.state == .saving(pending: "fix"))
    host.release()
    await first.value
    #expect(host.saves.map(\.text) == ["f", "fix"], "one key, the pending text sent once the first returns")
    #expect(host.drafts.count == 1)
    #expect(host.drafts["k"]?.text == "fix")
    #expect(draft.state == .saved)
}

@Test @MainActor func emptyingBeforeTheReplyDeletesAfterIt() async throws {
    let host = FakeHost()
    var now: UInt64 = 1
    let draft = box(host) {
        now += 1
        return now
    }
    host.holding = true
    draft.edit("oops")
    let first = Task { await draft.commit() }
    while host.gate == nil { await Task.yield() }
    draft.edit("")
    await draft.commit()
    host.release()
    await first.value
    #expect(host.drafts.isEmpty, "emptied: no draft left")
    #expect(draft.state == .unsaved)
    // Nothing typed and nothing saved: nothing to send.
    await draft.commit()
    #expect(host.saves.count == 2)
}

@Test @MainActor func aNewerSaveElsewhereWins() async throws {
    let host = FakeHost()
    let draft = box(host) { 5 }
    // Another device saved later text.
    host.drafts["k"] = try JSON.object([
        "key": .string("k"), "text": .string("from the phone"), "updated_at": .integer(9),
        "target": .object(["kind": .string("session"), "session": .integer(1)]),
    ]).decode(Draft.self)
    draft.edit("from the mac")
    await draft.commit()
    #expect(draft.text == "from the phone")
    #expect(draft.replaced)
    // The host's copy changing while nothing's typed here: the box follows; deleted elsewhere, it empties.
    draft.follow("edited again")
    #expect(draft.text == "edited again")
    draft.follow(nil)
    #expect(draft.text.isEmpty && draft.state == .unsaved)
}
