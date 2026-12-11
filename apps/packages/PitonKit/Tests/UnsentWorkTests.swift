import Foundation
import Testing

@testable import PitonKit

private func message(_ id: String, session: SessionKey = 1) -> Store.Outgoing {
    Store.Outgoing(id: id, session: session, text: id, mode: .prompt, draft: nil, images: [])
}

private func text(_ key: String, _ text: String, at: UInt64, session: SessionKey = 1) -> UnsavedDraft {
    UnsavedDraft(key: key, target: .session(session), text: text, at: at)
}

private func image(_ id: String, draft: String = "box") -> UnsentImage {
    UnsentImage(id: id, draft: draft, target: .session(1), mimeType: "image/png", at: 1)
}

// MARK: The rules

@Test func aTextSaveReplacesItsKeysAndGoesLast() {
    var work = UnsentWork()
    work.save(text("a", "one", at: 1))
    work.attach(image("i1"))
    work.save(text("a", "one two", at: 2))
    #expect(work.entries == [.attach(image("i1")), .text(text("a", "one two", at: 2))])
    // An older save than the kept one is ignored.
    work.save(text("a", "stale", at: 1))
    #expect(work.texts == [text("a", "one two", at: 2)])
}

@Test func aMessageEndsItsSessionsEarlierText() {
    var work = UnsentWork()
    work.save(text("box", "hel", at: 1, session: 1))
    work.save(text("other", "elsewhere", at: 1, session: 2))
    work.send(message("m1", session: 1), at: 2)
    #expect(work.entries == [.text(text("other", "elsewhere", at: 1, session: 2)), .message(message("m1"))])
}

/// An image whose upload never went out is just dropped; one whose upload went out (its reply lost) becomes a removal
/// the host settles either way; one the host had becomes a removal.
@Test func removingAnImageTellsTheHostOnlyWhenItMayHaveIt() {
    var work = UnsentWork()
    work.attach(image("local"))
    #expect(work.remove(image: "local", from: "box") == .local)
    #expect(work.isEmpty)
    work.attach(image("sent"))
    work.markSent(image: "sent", of: "box")
    #expect(work.remove(image: "sent", from: "box") == .queued)
    #expect(work.entries == [.detach(draft: "box", image: "sent")])
    #expect(work.remove(image: "hosted", from: "box") == .queued)
    #expect(work.entries.last == .detach(draft: "box", image: "hosted"))
}

@Test func deliveryGoesOldestFirstAndSkipsFailedMessages() {
    var work = UnsentWork()
    var failed = message("m1")
    failed.state = .failed("refused")
    work.send(failed, at: 1)
    work.attach(image("i1"))
    work.send(message("m2"), at: 2)
    #expect(work.next == .attach(image("i1")))
    work.answered(.attach(image("i1")))
    #expect(work.next == .message(message("m2")))
    work.answered(.message(message("m2")))
    #expect(work.next == nil)
    #expect(work.messages.map(\.id) == ["m1"], "a failed message waits for Retry or Delete")
}

/// A message the host can't have comes back (never written, or refused); one whose send went out stays, to go again.
@Test func onlyAMessageTheHostCantHaveIsWithdrawn() {
    var work = UnsentWork()
    work.send(message("never"), at: 1)
    var written = message("written")
    written.written = true
    work.send(written, at: 2)
    var refused = message("refused")
    refused.written = true
    refused.state = .failed("no such session")
    work.send(refused, at: 3)
    #expect(work.withdraw(message: "never")?.id == "never")
    #expect(work.withdraw(message: "written") == nil, "it may have reached pi")
    #expect(work.withdraw(message: "refused")?.id == "refused")
    #expect(work.withdraw(message: "gone") == nil)
    #expect(work.messages.map(\.id) == ["written"])
}

/// A text save answered is done only while it's the one kept: a newer save made meanwhile stays.
@Test func aNewerTextSaveOutlivesTheOlderOnesAnswer() {
    var work = UnsentWork()
    work.save(text("a", "one", at: 1))
    work.save(text("a", "one two", at: 2))
    work.answered(.text(text("a", "one", at: 1)))
    #expect(work.texts == [text("a", "one two", at: 2)])
}

/// What an earlier run left goes first; its text save for a key saved again since is older, and goes.
@Test func loadedWorkGoesFirst() {
    var work = UnsentWork()
    work.save(text("a", "new", at: 9, session: 2))
    work.send(message("m2"), at: 10)
    var loaded = UnsentWork()
    loaded.send(message("m1"), at: 1)
    loaded.save(text("a", "old", at: 2, session: 2))
    loaded.save(text("b", "kept", at: 3, session: 3))
    work.prepend(loaded)
    #expect(
        work.entries == [
            .message(message("m1")), .text(text("b", "kept", at: 3, session: 3)),
            .text(text("a", "new", at: 9, session: 2)), .message(message("m2")),
        ])
}

/// Messages and images are kept on the device at once; text only when asked.
@Test func onlyTheRareKindsAreKeptAtOnce() {
    var work = UnsentWork()
    work.send(message("m1"), at: 1)
    work.attach(image("i1"))
    work.save(text("a", "t", at: 2))
    #expect(work.persisted(withText: false).entries == [.message(message("m1")), .attach(image("i1"))])
    #expect(work.persisted(withText: true) == work)
}

// MARK: The file

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "piton-unsent-\(UUID().uuidString)")
}

private let endpoint = Endpoint.remote(url: URL(string: "ws://127.0.0.1:1")!)

@Test func unsentWorkRoundTrips() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = UnsentWriter(.directory(root), endpoint: endpoint)
    var work = UnsentWork()
    var failed = message("m2")
    failed.state = .failed("refused")
    work.send(message("m1"), at: 1)
    work.send(failed, at: 2)
    try await writer.storeImage("i1", data: Data([1, 2]))
    work.attach(image("i1"))
    _ = work.remove(image: "gone", from: "box")
    work.save(
        UnsavedDraft(
            key: "n", target: NewSession(project: "/p", checkout: .source, mode: .host).target, text: "", at: 3))
    await writer.write(work, version: 1)
    let reader = UnsentWriter(.directory(root), endpoint: endpoint)
    #expect(await reader.load() == .work(work))
    #expect(await reader.image("i1") == Data([1, 2]))
    // Another endpoint keeps its own.
    #expect(await UnsentWriter(.directory(root), endpoint: .local(socket: "/tmp/s")).load() == .none)
}

/// The image files follow the queue: one no entry lists goes, and nothing left removes the folder.
@Test func imageFilesFollowTheQueue() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = UnsentWriter(.directory(root), endpoint: endpoint)
    try await writer.storeImage("i1", data: Data([1]))
    var work = UnsentWork()
    work.attach(image("i1"))
    await writer.write(work, version: 1)
    #expect(await writer.image("i1") != nil)
    work.answered(.attach(image("i1")))
    await writer.write(work, version: 2)
    #expect(await writer.image("i1") == nil)
    let folder = try #require(UnsentStorage.directory(root).folder(for: endpoint))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

/// An image stored but not in a written queue yet survives an older queue's write: its entry is on its way.
@Test func aFreshImageSurvivesAnOlderWrite() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = UnsentWriter(.directory(root), endpoint: endpoint)
    var older = UnsentWork()
    older.send(message("m1"), at: 1)
    try await writer.storeImage("i1", data: Data([1]))
    await writer.write(older, version: 1)
    #expect(await writer.image("i1") != nil)
    await writer.discardImage("i1")
    #expect(await writer.image("i1") == nil)
}

@Test func unreadableUnsentWorkIsSetAside() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try #require(UnsentStorage.directory(root).folder(for: endpoint))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for contents in ["not json", #"{"version":99,"entries":[]}"#] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: folder.appending(path: "queue.json"))
        let writer = UnsentWriter(.directory(root), endpoint: endpoint)
        #expect(await writer.load() == .setAside, "\(contents)")
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await writer.load() == .none)
    }
    let aside = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains(".unreadable-") }
    #expect(aside.count == 2)
}

/// A burst of writes ends with the latest on disk, whatever order the writer runs them in.
@Test func theLatestWriteWins() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = UnsentWriter(.directory(root), endpoint: endpoint)
    var work = UnsentWork()
    var snapshots: [(UInt64, UnsentWork)] = []
    for index in 0..<50 {
        work.send(message("m\(index)"), at: UInt64(index))
        snapshots.append((UInt64(index + 1), work))
    }
    // The newest first, then the rest: the older ones arriving late are skipped.
    for (version, snapshot) in snapshots.reversed() { await writer.write(snapshot, version: version) }
    #expect(await UnsentWriter(.directory(root), endpoint: endpoint).load() == .work(work))
}

@Test func memoryStorageWritesNothing() async {
    let writer = UnsentWriter(.memory, endpoint: endpoint)
    var work = UnsentWork()
    work.send(message("m1"), at: 1)
    await writer.write(work, version: 1)
    #expect(await writer.load() == .none)
}
