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
    /// While set, saves are lost with the connection without reaching the host.
    var failing = false
    /// While set, the host refuses saves with this message.
    var refusing: String?

    func save(_ key: String, _ target: DraftTarget, _ text: String, _ at: UInt64) async throws -> Draft? {
        saves.append((key, text))
        if holding { await withCheckedContinuation { gate = $0 } }
        if failing { throw Connection.RequestError.unconfirmed }
        if let refusing { throw Connection.RequestError.refused(refusing) }
        if let kept = drafts[key], kept.updatedAt > at { return kept }
        if text.isEmpty {
            drafts[key] = nil
            return nil
        }
        let draft = try makeDraft(key, text, at)
        drafts[key] = draft
        return draft
    }

    func release() {
        holding = false
        gate?.resume()
        gate = nil
    }
}

private func makeDraft(_ key: String, _ text: String, _ at: UInt64) throws -> Draft {
    try JSON.object([
        "key": .string(key), "text": .string(text), "updated_at": .integer(Int64(at)),
        "target": .object(["kind": .string("session"), "session": .integer(1)]),
    ]).decode(Draft.self)
}

@MainActor
private func box(_ host: FakeHost, existing: String? = nil, clock: @escaping @MainActor () -> UInt64) -> PromptDraft {
    PromptDraft(target: .session(1), key: "k", existing: existing, save: host.save, now: clock)
}

@MainActor
private func ticking() -> @MainActor () -> UInt64 {
    var now: UInt64 = 1
    return {
        now += 1
        return now
    }
}

@Test @MainActor func typingDuringTheFirstSaveMergesIntoOne() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    host.holding = true
    draft.edit("f")
    let first = Task { await draft.commit() }
    while host.gate == nil { await Task.yield() }
    // Typed while the first save is in flight: held, not a second create.
    draft.edit("fix")
    await draft.commit()
    #expect(draft.state == .saving(onHost: false, again: true))
    host.release()
    await first.value
    #expect(host.saves.map(\.text) == ["f", "fix"], "one key, the pending text sent once the first returns")
    #expect(host.drafts.count == 1)
    #expect(host.drafts["k"]?.text == "fix")
    #expect(draft.state == .synced(onHost: true))
}

@Test @MainActor func emptyingBeforeTheReplyDeletesAfterIt() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    host.holding = true
    draft.edit("oops")
    let first = Task { await draft.commit() }
    while host.gate == nil { await Task.yield() }
    draft.edit("")
    await draft.commit()
    host.release()
    await first.value
    #expect(host.drafts.isEmpty, "emptied: no draft left")
    #expect(draft.state == .synced(onHost: false))
    // Nothing typed and nothing saved: nothing to send.
    await draft.commit()
    #expect(host.saves.count == 2)
}

@Test @MainActor func aNewerSaveElsewhereWins() async throws {
    let host = FakeHost()
    let draft = box(host) { 5 }
    // Another device saved later text.
    host.drafts["k"] = try makeDraft("k", "from the phone", 9)
    draft.edit("from the mac")
    await draft.commit()
    #expect(draft.text == "from the phone")
    #expect(draft.replaced)
    // The host's copy changing while nothing's typed here: the box follows; deleted elsewhere, it empties.
    draft.follow("edited again")
    #expect(draft.text == "edited again")
    draft.follow(nil)
    #expect(draft.text.isEmpty && draft.state == .synced(onHost: false))
}

@Test @MainActor func typingAfterASaveKeepsTheTextWhenItsCopyArrives() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    draft.edit("Fix the")
    await draft.commit()
    #expect(draft.state == .synced(onHost: true))
    // The user keeps typing; the list broadcast for the save above arrives after.
    draft.edit("Fix the login bug")
    draft.follow("Fix the")
    #expect(draft.text == "Fix the login bug", "typed text isn't replaced by the host's older copy")
    #expect(draft.state == .edited(onHost: true))
    await draft.commit()
    #expect(host.drafts["k"]?.text == "Fix the login bug")
    #expect(draft.state == .synced(onHost: true))
}

@Test @MainActor func typingThroughASaveWithoutAnotherCommitStaysEdited() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    host.holding = true
    draft.edit("one")
    let first = Task { await draft.commit() }
    while host.gate == nil { await Task.yield() }
    // Typed while it saves; the debounced commit hasn't fired yet.
    draft.edit("one two")
    host.release()
    await first.value
    #expect(draft.state == .edited(onHost: true))
    draft.follow("one")
    #expect(draft.text == "one two")
    await draft.commit()
    #expect(host.drafts["k"]?.text == "one two")
}

@Test @MainActor func aFailedSaveKeepsTheTextAndTheHostCopyDoesNotReplaceIt() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    draft.edit("first sentence.")
    await draft.commit()
    // The connection drops: the next save fails, and the user keeps typing.
    host.failing = true
    draft.edit("first sentence. Second one.")
    #expect(await draft.commit() == .lost)
    #expect(draft.refusal == nil, "a drop isn't the box's error: the store sends it again")
    #expect(draft.state == .edited(onHost: true))
    draft.edit("first sentence. Second one. Third.")
    // Reconnected: the list carries the host's copy, the last save that reached it.
    host.failing = false
    draft.follow("first sentence.")
    #expect(draft.text == "first sentence. Second one. Third.")
    #expect(await draft.commit() == .saved)
    #expect(draft.refusal == nil)
    #expect(host.drafts["k"]?.text == "first sentence. Second one. Third.")
    #expect(draft.state == .synced(onHost: true))
}

@Test @MainActor func aLostReplyStillLetsRetargetReachTheDraft() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    draft.edit("draft")
    // The save reaches the host, but its reply is lost.
    host.drafts["k"] = try makeDraft("k", "draft", 2)
    host.failing = true
    await draft.commit()
    #expect(draft.state == .edited(onHost: false))
    draft.edit("draft and more")
    // Reconnected: the host has the draft, with other text.
    host.failing = false
    draft.follow("draft")
    #expect(draft.text == "draft and more")
    #expect(draft.state == .edited(onHost: true))
    var sent: [String] = []
    await draft.retarget(.session(1)) { key, _ in
        sent.append(key)
        return true
    }
    #expect(sent == ["k"], "the host has the draft: retarget reaches it")
}

/// An image attached first makes the draft on the host: the box's later choices reach it.
@Test @MainActor func aDraftMadeByAnImageTakesRetargets() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    var retargeted: [String] = []
    let retarget = { (key: String, _: DraftTarget) async -> Bool in
        retargeted.append(key)
        return true
    }
    await draft.retarget(.session(2), send: retarget)
    #expect(retargeted.isEmpty, "nothing on the host yet")
    let images = DraftImages(
        key: { draft.key }, target: draft.target,
        attach: { key, _, _, _ in try makeDraft(key, "", 1) },
        detach: { _, _ in nil })
    images.onCreated = { draft.created() }
    await images.add([("image/png", Data([1]))])
    await draft.retarget(.session(3), send: retarget)
    #expect(retargeted == ["k"])
}

@Test @MainActor func aLostReplyTheHostMatchesIsSaved() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    draft.edit("new session prompt")
    // The save reaches the host, but its reply is lost.
    host.drafts["k"] = try makeDraft("k", "new session prompt", 2)
    host.failing = true
    #expect(await draft.commit() == .lost)
    // Reconnected: the list carries the same text.
    host.failing = false
    draft.follow("new session prompt")
    #expect(draft.state == .synced(onHost: true))
    // Submitting finds the host has what the box shows.
    draft.edit("new session prompt")
    #expect(await draft.commit() == .saved)
    #expect(draft.refusal == nil)
}

/// The host's refusal is the box's error; it stays until a save is taken, or the box is sent.
@Test @MainActor func aRefusalShowsUntilASaveIsTakenOrTheBoxIsSent() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    host.refusing = "the draft is too large"
    draft.edit("huge")
    #expect(await draft.commit() == .refused(DraftRefusal(message: "the draft is too large")))
    #expect(draft.refusal?.message == "the draft is too large")
    host.refusing = nil
    draft.edit("smaller")
    #expect(await draft.commit() == .saved)
    #expect(draft.refusal == nil)
    host.refusing = "the session ended"
    draft.edit("more")
    await draft.commit()
    #expect(draft.refusal != nil)
    draft.sent()
    #expect(draft.refusal == nil, "sending the box ends an earlier refusal")
}

/// A save lost with the connection, then the box emptied (a send): the empty text is saved too, so the resend of the
/// lost one can't bring the sent text back.
@Test @MainActor func emptyingAfterALostSaveSavesTheEmptyText() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    host.failing = true
    draft.edit("typed during a drop")
    #expect(await draft.commit() == .lost)
    #expect(draft.state == .edited(onHost: false))
    host.failing = false
    draft.edit("")
    #expect(await draft.commit() == .saved)
    #expect(host.saves.map(\.text) == ["typed during a drop", ""])
    #expect(draft.state == .synced(onHost: false))
}

@Test @MainActor func anEditedBoxTheHostMatchesFollowsAgain() async throws {
    let host = FakeHost()
    let draft = box(host, existing: "sent text", clock: ticking())
    // Sent while offline: the box empties, its save fails.
    host.failing = true
    draft.edit("")
    await draft.commit()
    #expect(draft.state == .edited(onHost: true))
    // The host dropped the sent draft: the box matches it again, and follows another device's new draft.
    draft.follow(nil)
    #expect(draft.state == .synced(onHost: false))
    draft.follow("from the mac")
    #expect(draft.text == "from the mac")
    #expect(draft.state == .synced(onHost: true))
}

/// A session has one draft on the host. A box opened before another device's box made it keeps its own key; it joins the
/// host's draft when that one shows up, so what it saves and attaches next goes to the same draft instead of replacing
/// it (the text gone, the other device's thumbnails asking for images no longer there).
@Test @MainActor func aBoxJoinsTheDraftAnotherDeviceMade() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    #expect(draft.key == "k")
    // The Mac's box made the session's draft under its own key.
    host.drafts["mac"] = try makeDraft("mac", "from the mac", 2)
    draft.follow(session: HostDraft(key: "mac", text: "from the mac"))
    #expect(draft.key == "mac")
    #expect(draft.text == "from the mac")
    var attachedTo: [String] = []
    let images = DraftImages(
        key: { draft.key }, target: draft.target,
        attach: { key, _, _, _ in
            attachedTo.append(key)
            return try makeDraft(key, "from the mac", 3)
        },
        detach: { _, _ in nil })
    await images.add([("image/png", Data([1]))])
    #expect(attachedTo == ["mac"], "the image goes to the same draft")
    draft.edit("from the mac, and the ipad")
    await draft.commit()
    #expect(host.saves.last?.key == "mac")
    #expect(host.drafts.count == 1)
}

/// Text typed here before joining stays, and is saved into the joined draft; a save in flight keeps its key until its
/// reply.
@Test @MainActor func joiningKeepsTypedText() async throws {
    let host = FakeHost()
    let draft = box(host, clock: ticking())
    draft.edit("typed here")
    draft.follow(session: HostDraft(key: "mac", text: "from the mac"))
    #expect(draft.key == "mac")
    #expect(draft.text == "typed here")
    #expect(draft.state == .edited(onHost: true))
    host.holding = true
    let saving = Task { await draft.commit() }
    while host.gate == nil { await Task.yield() }
    draft.follow(session: HostDraft(key: "other", text: "elsewhere"))
    #expect(draft.key == "mac", "the save in flight decides")
    host.release()
    await saving.value
    #expect(host.saves.map(\.key) == ["mac"])
}

@Test @MainActor func settingTheShownTextIsNotAnEdit() async throws {
    let host = FakeHost()
    let draft = box(host, existing: "kept", clock: ticking())
    draft.edit("kept")
    #expect(draft.state == .synced(onHost: true))
    await draft.commit()
    #expect(host.saves.isEmpty)
}
