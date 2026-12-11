import Foundation
import Testing

@testable import PitonKit

// The store over fake transports: the link it reports, and what happens to requests when a connection is lost.

private let endpoint = Endpoint.remote(url: URL(string: "ws://127.0.0.1:1")!)

/// A daemon that pushes the session list after `sessions.subscribe`, and answers the rest with `rest`.
private func daemon(_ rest: @escaping @Sendable (String, JSON) -> FakeTransport.Answer = FakeTransport.standard)
    -> FakeConnector
{
    FakeConnector {
        let transport = FakeTransport()
        await transport.setAnswer { type, json in
            if type == "sessions.subscribe" {
                Task { await transport.push(emptySessions) }
                return .ok(.object([:]))
            }
            return rest(type, json)
        }
        return transport
    }
}

@MainActor
private func store(_ fake: FakeConnector, liveness: Liveness = fastLiveness, unsent: UnsentStorage = .memory) -> Store {
    Store(
        endpoint: endpoint, client: "test", device: .iphone, connector: fake.connector(liveness), unsent: unsent)
}

@Test @MainActor func connectedOnlyOnceTheSessionListArrived() async throws {
    let fake = FakeConnector {
        let transport = FakeTransport()
        // Subscribing answers, but the list hasn't come yet.
        await transport.setAnswer { _, _ in .none }
        return transport
    }
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { fake.last != nil }
    try await Task.sleep(for: .milliseconds(80))
    #expect(store.link == .connecting(attempt: 1))
}

@Test @MainActor func aQuietConnectionIsUnresponsiveThenReplaced() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until("\(store.link)") { store.link == .connected }
    await fake.last?.setSilent(true)
    try await until("\(store.link)") { store.link == .unresponsive }
    // The probe fails: a new connection takes over.
    try await until("\(store.link) \(fake.transports.count)") { store.link == .connected && fake.transports.count == 2 }
}

@Test @MainActor func aSlowPongIsUnresponsiveThenConnectedAgain() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    // Slower than `unresponsiveAfter`, quicker than `answer`.
    await fake.last?.setPongDelay(.milliseconds(70))
    try await until("\(store.link)") { store.link == .unresponsive }
    try await until("\(store.link)") { store.link == .connected }
    #expect(fake.transports.count == 1, "it answered: the same connection")
}

@Test @MainActor func aReadLostWithItsConnectionIsRetriedOnTheNext() async throws {
    let fake = daemon { type, _ in
        type == "projects.list" ? .ok(.object(["favorites": .array([]), "recent": .array([])])) : .ok(.object([:]))
    }
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let first = try #require(fake.last)
    await first.setAnswer { _, _ in .none }
    let read = Task { try await store.projectsList() }
    try await until { await first.count("projects.list") == 1 }
    await first.reset()
    _ = try await read.value
    #expect(fake.transports.count == 2)
    #expect(await fake.transports[1].count("projects.list") == 1, "sent once more on the new connection")
}

@Test @MainActor func aChangeLostWithItsConnectionFailsUnconfirmed() async throws {
    let fake = daemon { type, _ in type == "session.rename" ? .none : .ok(.object([:])) }
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let rename = Task { await store.rename(1, title: "x") }
    try await until { await fake.last?.count("session.rename") == 1 }
    await fake.last?.reset()
    #expect(await rename.value == false)
    #expect(store.lastError == Connection.RequestError.unconfirmed.description)
}

@Test @MainActor func aChangeWithNoConnectionIsNotSent() async throws {
    let store = store(daemon())
    #expect(await store.rename(1, title: "x") == false)
    #expect(store.lastError == Connection.RequestError.notSent.description)
}

/// Work lost with the connection goes again after reconnecting, in the order it was made: a text save typed before a
/// message to another session goes first; one for the message's own session is dropped by it (sending ends the draft).
@Test @MainActor func lostWorkGoesAgainInTheOrderItWasMade() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let first = try #require(fake.last)
    await first.setSilent(true)
    // Not answered: the connection is dead.
    let other = Task { try await store.saveDraft(key: "k", target: .session(9), text: "typed", at: 5) }
    try await until { store.unsavedDrafts.count == 1 }
    let own = Task { try await store.saveDraft(key: "box", target: .session(1), text: "hel", at: 6) }
    try await until { store.unsavedDrafts.count == 2 }
    store.send(1, text: "hello", at: 7)
    await #expect(throws: Connection.RequestError.self) { try await other.value }
    await #expect(throws: Connection.RequestError.self) { try await own.value }
    try await until("\(fake.transports.count)") { fake.transports.count == 2 }
    let second = fake.transports[1]
    try await until { store.unsavedDrafts.isEmpty && store.outbox.isEmpty }
    let order = await second.types().filter { $0 == "session.send" || $0 == "draft.save" }
    #expect(order == ["draft.save", "session.send"])
    let saved = await second.received.filter { $0.type == "draft.save" }.map { $0.json["draft"]?.string }
    #expect(saved == ["k"], "the box's own save was ended by the send")
}

/// A message sent and a text saved while a probe is slow (unresponsive) go once the pong comes, on the same connection.
@Test @MainActor func workKeptWhileUnresponsiveGoesWhenItAnswersAgain() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let transport = try #require(fake.last)
    await transport.setPongDelay(.milliseconds(90))
    try await until("\(store.link)") { store.link == .unresponsive }
    store.send(1, text: "while it was quiet")
    await #expect(throws: Connection.RequestError.notSent) {
        try await store.saveDraft(key: "k", target: .session(2), text: "typed", at: 5)
    }
    await transport.setPongDelay(.zero)
    try await until("\(store.link) \(store.outbox) \(store.unsavedDrafts)") {
        store.link == .connected && store.outbox.isEmpty && store.unsavedDrafts.isEmpty
    }
    #expect(fake.transports.count == 1, "the same connection")
    #expect(await transport.count("session.send") == 1)
    #expect(await transport.count("draft.save") == 1)
}

/// A watch lost with its connection (the phone, 2026-12-11 09:37:49: the drop came 20 ms after the watch was written)
/// leaves no error: the reconnect watches again.
@Test @MainActor func aLostWatchLeavesNoError() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    // The first connection takes the watch and dies before answering it.
    let first = try #require(fake.last)
    await first.setAnswer { _, _ in .none }
    store.watch(7)
    try await until { await first.count("session.watch") == 1 }
    await first.reset()
    try await until { fake.transports.count == 2 && store.link == .connected }
    try await until { await fake.transports[1].count("session.watch") == 1 }
    #expect(store.lastError == nil)
}

/// The phone, 2026-12-10 23:13: a save and a message went out on a connection that had died unnoticed; once the drop
/// was seen, the store reconnected and delivered the message, and the box kept "disconnected" through every later save.
/// Now: the message is delivered once, the save again, and the box shows nothing.
@Test @MainActor func aDropLeavesNoErrorInTheBox() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    let box = PromptDraft(store: store, target: .session(1), key: "k")
    await fake.last?.setSilent(true)
    box.edit("and the")
    let saving = Task { await box.commit() }
    store.send(1, text: "and the")
    box.sent()
    #expect(await saving.value == .lost)
    box.edit("")
    await box.commit()
    try await until { store.link == .connected && fake.transports.count == 2 }
    try await until { store.outbox.isEmpty && store.unsavedDrafts.isEmpty }
    let second = fake.transports[1]
    #expect(await second.count("session.send") == 1)
    #expect(box.refusal == nil)
    box.edit("next")
    #expect(await box.commit() == .saved)
    #expect(box.refusal == nil)
}

/// Back in the foreground with a connection that died meanwhile: a replacement opens beside it and takes over, before
/// the old one's probe would have failed.
@Test @MainActor func theForegroundReplacesAQuietConnection() async throws {
    let fake = daemon()
    // A slow answer window, so the replacement wins well before the probe fails.
    let liveness = Liveness(
        idle: .seconds(30), overdue: .seconds(30), answer: .seconds(2), replaceAfter: .milliseconds(40))
    let store = store(fake, liveness: liveness)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    await fake.last?.setSilent(true)
    let started = ContinuousClock.now
    store.wake(.foreground)
    try await until("\(store.link) \(fake.transports.count)") { store.link == .connected && fake.transports.count == 2 }
    #expect(started.duration(to: .now) < .seconds(1), "replaced without waiting for the probe")
    #expect(await fake.transports[0].closed)
}

/// The first ping after the phone wakes its radio is often slow: an answer later than `replaceAfter` but within
/// `unresponsiveAfter` drops the replacement and never shows the link unresponsive (the phone, 2026-12-11 09:00:34: a
/// 308 ms pong).
@Test @MainActor func aSlowFirstPingIsNotShownAsUnresponsive() async throws {
    // Opening a connection through the proxy takes longer than the late answer (about 140 ms on the phone).
    let opened = OpenCount()
    let plain = daemon()
    let fake = FakeConnector {
        if await opened.next() > 1 { try await Task.sleep(for: .milliseconds(200)) }
        return try await plain.connector(fastLiveness).open("") as! FakeTransport
    }
    let liveness = Liveness(
        idle: .seconds(30), overdue: .seconds(30), answer: .seconds(2), replaceAfter: .milliseconds(30),
        unresponsiveAfter: .milliseconds(300))
    let store = store(fake, liveness: liveness)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    await fake.last?.setPongDelay(.milliseconds(80))
    var links: [Store.Link] = []
    let watcher = Task { @MainActor in
        while !Task.isCancelled {
            if links.last != store.link { links.append(store.link) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    store.wake(.foreground)
    try await Task.sleep(for: .milliseconds(250))
    watcher.cancel()
    #expect(!links.contains(.unresponsive), "\(links)")
    #expect(store.link == .connected)
    #expect(await fake.transports[0].closed == false, "the answer kept the connection")
}

@Test @MainActor func theForegroundKeepsAConnectionThatAnswers() async throws {
    let fake = daemon()
    let store = store(fake)
    store.start()
    defer { store.stop() }
    try await until { store.link == .connected }
    store.wake(.foreground)
    try await Task.sleep(for: .milliseconds(120))
    #expect(fake.transports.count == 1)
    #expect(store.link == .connected)
}
