import Foundation
import Testing

@testable import PitonKit

// The store's unsent work over fake transports and a scratch folder: what's kept on the device and when, images
// through drops, the order things reach the host, and a relaunch.

private let endpoint = Endpoint.remote(url: URL(string: "ws://127.0.0.1:1")!)

/// A daemon that pushes the session list after `sessions.subscribe`, keeps images by draft (repeat-safe, as the real
/// one), and answers the rest with an empty reply.
private func daemon() -> FakeConnector {
    let hosted = HostedImages()
    return FakeConnector {
        let transport = FakeTransport()
        await transport.setAnswer { type, json in
            switch type {
            case "sessions.subscribe":
                Task { await transport.push(emptySessions) }
                return .ok(.object([:]))
            case "draft.attach":
                let draft = json["draft"]?.string ?? ""
                let images = hosted.attach(draft: draft, image: json["image"]?.string ?? "")
                return .ok(.object(["draft": draftJSON(draft, images)]))
            case "draft.detach":
                let draft = json["draft"]?.string ?? ""
                let images = hosted.detach(draft: draft, image: json["image"]?.string ?? "")
                return .ok(images.isEmpty ? .object([:]) : .object(["draft": draftJSON(draft, images)]))
            default:
                return .ok(.object([:]))
            }
        }
        return transport
    }
}

/// The images the fake daemon keeps, by draft.
private final class HostedImages: @unchecked Sendable {
    // @unchecked: under `lock`.
    private let lock = NSLock()
    private var drafts: [String: [String]] = [:]

    func attach(draft: String, image: String) -> [String] {
        lock.withLock {
            if !drafts[draft, default: []].contains(image) { drafts[draft, default: []].append(image) }
            return drafts[draft] ?? []
        }
    }

    func detach(draft: String, image: String) -> [String] {
        lock.withLock {
            drafts[draft]?.removeAll { $0 == image }
            return drafts[draft] ?? []
        }
    }
}

private func draftJSON(_ key: String, _ images: [String]) -> JSON {
    .object([
        "key": .string(key), "text": .string(""), "updated_at": .integer(1),
        "target": .object(["kind": .string("session"), "session": .integer(1)]),
        "images": .array(
            images.map { .object(["id": .string($0), "mime_type": .string("image/png"), "size": .integer(1)]) }),
    ])
}

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "piton-unsent-\(UUID().uuidString)")
}

@MainActor
private func store(_ fake: FakeConnector, _ root: URL) -> Store {
    Store(
        endpoint: endpoint, client: "test", device: .iphone, connector: fake.connector(fastLiveness),
        unsent: .directory(root))
}

/// What's on disk for the store's endpoint.
private func onDisk(_ root: URL) async -> UnsentWork {
    switch await UnsentWriter(.directory(root), endpoint: endpoint).load() {
    case .work(let work): work
    case .none, .setAside, .failed: UnsentWork()
    }
}

private func image(_ id: String, draft: String = "box") -> UnsentImage {
    UnsentImage(id: id, draft: draft, target: .session(1), mimeType: "image/png", at: 1)
}

/// A message is on the device before it goes; a text save on a live connection never is.
@Test @MainActor func aMessageIsKeptBeforeItGoesAndLiveTextNever() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let store = store(fake, root)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let transport = try #require(fake.last)
    // The daemon holds messages: the one sent is on disk meanwhile.
    await transport.setAnswer { type, _ in type == "session.send" ? .none : .ok(.object([:])) }
    store.send(1, text: "hello")
    try await until { await transport.count("session.send") == 1 }
    #expect(await onDisk(root).messages.map(\.text) == ["hello"])
    await transport.setAnswer { _, _ in .ok(.object([:])) }
    _ = try await store.saveDraft(key: "k", target: .session(2), text: "typed", at: 5)
    #expect(await onDisk(root).texts.isEmpty, "answered at once: never written")
}

/// Text saved while the connection isn't known to be live is kept on the device.
@Test @MainActor func textWhileNotConnectedIsKept() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = store(daemon(), root)
    await #expect(throws: Connection.RequestError.notSent) {
        try await store.saveDraft(key: "k", target: .session(2), text: "offline", at: 5)
    }
    try await until { await onDisk(root).texts.map(\.text) == ["offline"] }
}

/// Leaving the foreground writes the text the host hasn't answered yet, and returns once it's written.
@Test @MainActor func flushingWritesUnansweredText() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let store = store(fake, root)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    await fake.last?.setAnswer { _, _ in .none }
    let save = Task { try await store.saveDraft(key: "k", target: .session(2), text: "half a thought", at: 5) }
    try await until { store.unsavedDrafts.count == 1 }
    #expect(await onDisk(root).texts.isEmpty)
    await store.flushUnsent()
    #expect(await onDisk(root).texts.map(\.text) == ["half a thought"])
    save.cancel()
}

/// A text save waiting its turn behind a message to its session is on the device once the connection drops, before
/// anything else is sent.
@Test @MainActor func textWaitingBehindAMessageIsKeptWhenTheConnectionDrops() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let store = store(fake, root)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let first = try #require(fake.last)
    await first.setAnswer { type, _ in type == "session.send" ? .none : .ok(.object([:])) }
    store.send(1, text: "hello")
    try await until { await first.count("session.send") == 1 }
    let save = Task { try await store.saveDraft(key: "box", target: .session(1), text: "and more", at: .max) }
    try await until { store.unsavedDrafts.count == 1 }
    #expect(await onDisk(root).texts.isEmpty, "waiting, on a live connection")
    // Nothing answers any more: once the drop is seen, the text is on the device.
    await first.setSilent(true)
    await #expect(throws: Connection.RequestError.self) { try await save.value }
    try await until { await onDisk(root).texts.map(\.text) == ["and more"] }
}

/// A text save the host is slow to answer is written once it's overdue, while the link still reads connected.
@Test @MainActor func anOverdueTextSaveIsKept() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let liveness = Liveness(
        idle: .seconds(30), overdue: .milliseconds(100), answer: .seconds(5), replaceAfter: .seconds(5),
        unresponsiveAfter: .seconds(5))
    let store = Store(
        endpoint: endpoint, client: "test", device: .iphone, connector: fake.connector(liveness),
        unsent: .directory(root))
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    await fake.last?.setAnswer { _, _ in .none }
    let save = Task { try await store.saveDraft(key: "k", target: .session(2), text: "slow", at: 5) }
    try await until { await onDisk(root).texts.map(\.text) == ["slow"] }
    #expect(store.link == .connected)
    save.cancel()
}

/// An image attached with no connection waits, kept on the device; once connected it's uploaded under its own id, and
/// the box hears it's attached.
@Test @MainActor func anImageAttachedOfflineUploadsAfterConnecting() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let store = store(fake, root)
    var outcome: Store.ImageOutcome?
    store.attach(image("i1"), data: Data([1, 2])) { outcome = $0 }
    try await until { await onDisk(root).images(of: "box").map(\.id) == ["i1"] }
    #expect(await UnsentWriter(.directory(root), endpoint: endpoint).image("i1") == Data([1, 2]))
    store.start()
    defer { store.stop() }
    try await until { outcome != nil }
    #expect(outcome == .attached([DraftImage(id: "i1", mimeType: "image/png", size: 1)]))
    let sent = await fake.last?.received.first { $0.type == "draft.attach" }?.json
    #expect(sent?["image"]?.string == "i1")
    #expect(sent?["data"]?.string == Data([1, 2]).base64EncodedString())
    try await until { await onDisk(root).isEmpty }
}

/// A message sent after an image in the same box goes after it, so the host sends it with the image.
@Test @MainActor func aMessageWaitsForItsBoxsImages() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let store = store(fake, root)
    store.attach(image("i1"), data: Data([1])) { _ in }
    store.send(1, text: "look", draft: "box", images: 1)
    store.start()
    defer { store.stop() }
    try await until { store.outbox.isEmpty && store.waitingImages(of: "box").isEmpty }
    let order = await fake.last?.types().filter { $0 == "draft.attach" || $0 == "session.send" }
    #expect(order == ["draft.attach", "session.send"])
}

/// An image whose upload went out but whose reply was lost may be on the host: removing it then tells the host.
@Test @MainActor func removingAnImageWhoseUploadWentOutTellsTheHost() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = daemon()
    let store = store(fake, root)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let first = try #require(fake.last)
    // The upload is written, and the connection dies before its reply.
    await first.setAnswer { type, _ in type == "draft.attach" ? .none : .ok(.object([:])) }
    store.attach(image("i1"), data: Data([1])) { _ in }
    try await until { await first.count("draft.attach") == 1 }
    await first.reset()
    store.detach(image: "i1", from: "box") { _ in }
    try await until { fake.transports.count == 2 && store.unsentWork.isEmpty }
    let second = fake.transports[1]
    #expect(await second.types().filter { $0.hasPrefix("draft.") } == ["draft.detach"])
}

/// What a store that never connected left on the device reaches the host from the next one, once each.
@Test @MainActor func aRelaunchDeliversWhatWasLeftOnce() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    var first: Store? = store(daemon(), root)
    first?.send(1, text: "before the relaunch")
    first?.attach(image("i1"), data: Data([7])) { _ in }
    _ = try? await first?.saveDraft(key: "k", target: .session(2), text: "typed offline", at: 5)
    try await until { await onDisk(root).entries.count == 3 }
    first = nil

    let fake = daemon()
    let next = store(fake, root)
    next.start()
    defer { next.stop() }
    try await until { next.unsentWork.isEmpty && fake.last != nil }
    let transport = try #require(fake.last)
    let types = await transport.types().filter { ["session.send", "draft.attach", "draft.save"].contains($0) }
    #expect(types == ["session.send", "draft.attach", "draft.save"])
    try await until { await onDisk(root).isEmpty }
}

/// A box opened after a relaunch shows its waiting image and hears when it's attached.
@Test @MainActor func aBoxShowsAnEarlierRunsImage() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    var first: Store? = store(daemon(), root)
    first?.attach(image("i1"), data: Data([7])) { _ in }
    try await until { await onDisk(root).entries.count == 1 }
    first = nil

    let next = store(daemon(), root)
    try await until { !next.waitingImages(of: "box").isEmpty }
    let images = DraftImages(key: { "box" }, target: .session(1), queue: next)
    #expect(images.waiting.map(\.id) == ["i1"])
    next.start()
    defer { next.stop() }
    try await until { images.attached.map(\.id) == ["i1"] && images.waiting.isEmpty }
}
