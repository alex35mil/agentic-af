import Foundation
import Testing

@testable import PitonKit

// PitonKit's Connection against a real daemon and real pi (faux model, host mode), always this checkout's debug build of
// piton: `mise run apps:test:e2e` builds it first. Never the environment's `PITON_BIN`: the daemon sets that in every
// session to the installed piton, which may be older than the code under test.

private let repo = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // PitonKit
    .deletingLastPathComponent()  // packages
    .deletingLastPathComponent()  // apps
    .deletingLastPathComponent()  // repo
private let pitonBin = repo.appendingPathComponent("cli/target/debug/piton").path

struct PitonNotBuilt: Error, CustomStringConvertible {
    let path: String
    var description: String { "no piton binary at \(path): run `mise run cli:build` (or `mise run apps:test:e2e`)" }
}

/// A daemon in a scratch directory, stopped when the test ends.
private final class Daemon: @unchecked Sendable {
    // @unchecked: `process` is replaced only by `restart`, which tests call from one task.
    let dir: URL
    let workspace: URL
    let socket: String
    let log: URL
    /// The test daemon's global configuration folder.
    let config: URL
    /// Where the test's stores keep their unsent work, instead of the app's Application Support.
    var unsent: UnsentStorage { .directory(dir.appendingPathComponent("unsent")) }
    private var process = Process()
    private var environment: [String: String] = [:]

    init() throws {
        guard FileManager.default.isExecutableFile(atPath: pitonBin) else { throw PitonNotBuilt(path: pitonBin) }
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).resolvingSymlinksInPath()
        dir = tmp.appendingPathComponent("pitonkit-\(UUID().uuidString.prefix(8))")
        // Native apps start sessions only in checkouts under a root.
        let root = dir.appendingPathComponent("Projects")
        workspace = root.appendingPathComponent("ws")
        let agent = dir.appendingPathComponent("agent")
        try FileManager.default.createDirectory(
            at: workspace.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        socket = dir.appendingPathComponent("piton.sock").path
        let fixtures = repo.appendingPathComponent("cli/tests/fixtures")
        let ext = fixtures.appendingPathComponent("faux-extension.ts").path
        // The tailnet listener on loopback, with a fake `tailscale` that says the client is the owner's phone.
        let tailscale = fixtures.appendingPathComponent("fake-tailscale.sh").path
        let whois = dir.appendingPathComponent("whois.json")
        try
            #"{"Node":{"StableID":"iphone","Name":"iphone.tail.ts.net.","User":1},"UserProfile":{"ID":1,"LoginName":"me@example.com"}}"#
            .write(to: whois, atomically: true, encoding: .utf8)
        log = dir.appendingPathComponent("piton.log")
        // The global configuration folder's host file: how the daemon runs, and the host preferences. Keep-awake starts
        // off, so no caffeinate runs. fnox is off: unset, it's used when installed, and the user's own fnox config (with
        // secrets behind it) would then wrap every test session.
        // Passed as `--config-home`; sessions get it from the daemon.
        config = dir.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        // Every launch needs the pi package: an empty stand-in with every part the daemon loads, so pi loads only the
        // faux extension (as the CLI's e2e suites do, `emptyPackage` in cli/tests/e2e/config.mjs).
        let package = dir.appendingPathComponent("pi-package")
        for part in ["extensions", "skills", "workflows/extensions", "workflows/skills"] {
            try FileManager.default.createDirectory(
                at: package.appendingPathComponent(part), withIntermediateDirectories: true)
        }
        try """
        socket = "\(socket)"
        log = "\(log.path)"
        roots = ["\(root.path)"]
        keep_awake = false
        [pi]
        args = ["-e", "\(ext)", "--model", "faux/faux-1"]
        package = "\(package.path)"
        [env]
        login_shell = false
        [stop]
        terminate_after = "3s"
        kill_after = "1s"
        [integrations.mise]
        enabled = false
        [integrations.fnox]
        enabled = false
        [integrations.tailscale]
        enabled = true
        command = ["\(tailscale)"]
        port = 0
        """.write(to: config.appendingPathComponent("config.host.toml"), atomically: true, encoding: .utf8)
        // A fixed host identity in the daemon's database (next to its socket).
        let seed = Process()
        seed.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        seed.arguments = [
            dir.appendingPathComponent("piton.db").path,
            """
            CREATE TABLE host (id INTEGER PRIMARY KEY CHECK (id = 1), host_id TEXT NOT NULL);
            INSERT INTO host VALUES (1, 'a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0');
            PRAGMA user_version = 1;
            """,
        ]
        try seed.run()
        seed.waitUntilExit()
        var env = ProcessInfo.processInfo.environment
        // Never the runner's own session's channel: a `piton` inside a session asks it for the session's facts.
        env.removeValue(forKey: "PITON_AGENT_SOCKET")
        env.removeValue(forKey: "PITON_AGENT_TOKEN")
        env["PI_CODING_AGENT_DIR"] = agent.path
        env["PITON_FAUX_TPS"] = "40"
        env["PITON_FAKE_WHOIS"] = whois.path
        environment = env
        try launch()
    }

    private func launch() throws {
        process = Process()
        process.executableURL = URL(fileURLWithPath: pitonBin)
        process.arguments = ["--config-home", config.path, "daemon"]
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// Freezes the daemon: its connections stay open but nothing answers, like a connection that died behind a proxy.
    func freeze() { kill(process.processIdentifier, SIGSTOP) }
    func thaw() { kill(process.processIdentifier, SIGCONT) }

    /// Stops the daemon (ending its sessions) and starts it again with the same socket and pi agent dir.
    func restart() throws {
        process.terminate()
        process.waitUntilExit()
        try launch()
    }

    func connect(_ client: String) async throws -> Connection {
        let deadline = Date().addingTimeInterval(10)
        while true {
            do {
                return try await Connection(
                    transport: try UnixSocketTransport(path: socket), client: client, device: .mac)
            } catch {
                if Date() > deadline { throw error }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The tailnet WebSocket's URL (on loopback here).
    func webSocketURL() async throws -> URL {
        let deadline = Date().addingTimeInterval(10)
        while true {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            if let match = text.firstMatch(of: /tailnet: listening on 127\.0\.0\.1:(\d+)/) {
                return URL(string: "ws://127.0.0.1:\(match.1)")!
            }
            if Date() > deadline { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A connection over the tailnet WebSocket (on loopback here).
    func connectWebSocket(_ client: String) async throws -> Connection {
        let url = try await webSocketURL()
        return try await Connection(
            transport: try await WebSocketTransport.connect(to: url), client: client, device: .mac)
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: dir)
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let line: Int
    let state: String
    var description: String { "timed out waiting (line \(line)): \(state)" }
}

/// Polls a main-actor condition; on timeout, reports `state()`.
@MainActor
private func eventually(
    _ timeout: Duration = .seconds(20), line: Int = #line, state: @MainActor () -> String = { "" },
    _ condition: @MainActor () -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        if clock.now > deadline { throw TimedOut(line: line, state: state()) }
        try await Task.sleep(for: .milliseconds(25))
    }
}

/// Waits for an event matching `predicate`.
private func next<T: Sendable>(
    _ events: AsyncStream<Connection.Event>, timeout: Duration = .seconds(20),
    _ predicate: @escaping @Sendable (Connection.Event) -> T?
) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask {
            for await event in events {
                if let value = predicate(event) { return value }
            }
            return nil
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        let result = try await group.next() ?? nil
        group.cancelAll()
        guard let result else { throw CancellationError() }
        return result
    }
}

private func settledModel(_ key: SessionKey, where check: @escaping @Sendable (SessionModel) -> Bool)
    -> @Sendable (Connection.Event) -> SessionModel?
{
    { event in
        guard case .session(let model) = event, model.session == key, model.state?.status == .idle, check(model)
        else { return nil }
        return model
    }
}

extension Connection {
    /// A live host session in `project` through the creation route, its first prompt `prompt` (the title is set, so no
    /// title model runs): its key, once the session is live.
    func live(_ project: String, prompt: String = "hi", title: String = "test") async throws -> SessionKey {
        let key = try await start(project: project, title: title, prompt: prompt).session().key
        for _ in 0..<400 {
            let entry = try await sessions().first { $0.key == key }
            switch entry?.state {
            case .live?: return key
            case .failed(_, _, _, let message)?: throw Connection.RequestError.refused(message)
            case .creating?, .stopped?, nil: try await Task.sleep(for: .milliseconds(50))
            }
        }
        throw Connection.RequestError.badReply("session \(key) didn't go live")
    }
}

private func assistantText(_ model: SessionModel) -> String? {
    for item in model.items.reversed() {
        if case .assistant(let message) = item, !message.streaming {
            return message.content.compactMap { $0["text"]?.string }.joined()
        }
    }
    return nil
}

@Suite(.serialized)
struct IntegrationTests {
    @Test func startStreamAndSettle() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let connection = try await daemon.connect("pitonkit-test")
        try await connection.subscribeSessions()
        let session = (key: try await connection.live(daemon.workspace.path, title: "Streaming"), ())
        let listed = try await next(connection.events) { event -> [SessionEntry]? in
            guard case .sessions(let list) = event,
                list.sessions.contains(where: { $0.key == session.key && $0.live != nil })
            else { return nil }
            return list.sessions
        }
        // The daemon reports the workspace as pi sees it: with symlinks resolved (/var -> /private/var).
        let realWorkspace = try #require(
            realpath(daemon.workspace.path, nil).map { p in
                defer { free(p) }
                return String(cString: p)
            })
        #expect(listed.first { $0.key == session.key }?.workspace == realWorkspace)

        try await connection.watch(session.key)
        _ = try await next(connection.events, settledModel(session.key) { assistantText($0) == "echo: hi" })
        try await connection.sendMessage(session.key, text: "slow 20")
        let model = try await next(
            connection.events, settledModel(session.key) { assistantText($0)?.hasPrefix("word0") == true })
        #expect(assistantText(model) == (0..<20).map { "word\($0)" }.joined(separator: " "))
        #expect(model.state?.title == "Streaming", "the session's title names pi's session")
        await connection.close()
    }

    @Test func dialogsAndTools() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let connection = try await daemon.connect("pitonkit-test")
        let session = (key: try await connection.live(daemon.workspace.path), ())
        try await connection.watch(session.key)
        _ = try await next(connection.events, settledModel(session.key) { assistantText($0) == "echo: hi" })
        try await connection.sendMessage(session.key, text: "ask")
        let dialog = try await next(connection.events) { event -> Dialog? in
            guard case .session(let model) = event, let dialog = model.state?.dialogs.first else { return nil }
            return dialog
        }
        #expect(dialog.method == .select)
        try await connection.answer(session.key, dialog: dialog.id, with: .value("beta"))
        await #expect(throws: Connection.RequestError.self) {
            try await connection.answer(session.key, dialog: dialog.id, with: .value("alpha"))
        }
        let model = try await next(
            connection.events,
            settledModel(session.key) { m in
                m.items.contains { if case .tool(let t) = $0 { t.status == .done } else { false } }
            })
        let tool = model.items.compactMap { if case .tool(let t) = $0 { t } else { nil } }.first
        #expect(tool?.preview == "picked beta")
        let output = try await connection.toolOutput(session.key, callID: tool!.callID)
        #expect(output["content"]?[0]?["text"]?.string == "picked beta")
        await connection.close()
    }

    @Test func resumeAfterADrop() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        var connection = try await daemon.connect("pitonkit-test")
        let session = (key: try await connection.live(daemon.workspace.path, prompt: "first"), ())
        try await connection.watch(session.key)
        let before = try await next(connection.events, settledModel(session.key) { assistantText($0) != nil })
        await connection.close()

        // Something happens while this client is away.
        let other = try await daemon.connect("other")
        try await other.sendMessage(session.key, text: "while away")
        try await Task.sleep(for: .seconds(1.5))

        connection = try await daemon.connect("pitonkit-test")
        try await connection.resume(before)
        // One update brings it current: the catch-up, not a replay of every change.
        let after = try await next(connection.events) { event -> SessionModel? in
            guard case .session(let m) = event, m.session == session.key else { return nil }
            return m
        }
        #expect(assistantText(after) == "echo: while away")
        #expect(after.resumePoint?.view == before.resumePoint?.view, "the same view: caught up, not a snapshot")
        // The resumed model equals what a fresh watcher gets.
        let fresh = try await daemon.connect("fresh")
        try await fresh.watch(session.key)
        let snapshot = try await next(fresh.events) { event -> SessionModel? in
            guard case .session(let m) = event, m.session == session.key else { return nil }
            return m
        }
        #expect(after.items == snapshot.items)
        #expect(after.seq == snapshot.seq)
        await connection.close()
        await other.close()
        await fresh.close()
    }

    @Test func refusalsAreTyped() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let connection = try await daemon.connect("pitonkit-test")
        await #expect(throws: Connection.RequestError.refused("no live session 424242")) {
            try await connection.watch(424242)
        }
        await connection.close()
    }

    /// The phone's path: the same protocol over the tailnet WebSocket, sharing a session with a local client.
    @Test func overTheWebSocket() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let local = try await daemon.connect("mac")
        let session = (key: try await local.live(daemon.workspace.path, prompt: "from the mac", title: "Mac"), ())

        let phone = try await daemon.connectWebSocket("iphone")
        try await phone.subscribeSessions()
        let listed = try await next(phone.events) { event -> SessionEntry? in
            guard case .sessions(let list) = event else { return nil }
            return list.sessions.first { $0.key == session.key && $0.live != nil }
        }
        #expect(listed.title == "Mac")
        try await phone.watch(session.key)
        _ = try await next(phone.events, settledModel(session.key) { assistantText($0) == "echo: from the mac" })
        try await phone.sendMessage(session.key, text: "from the phone")
        let model = try await next(
            phone.events, settledModel(session.key) { assistantText($0) == "echo: from the phone" })
        #expect(model.items.count == 4)
        let log = try String(contentsOf: daemon.log, encoding: .utf8)
        #expect(log.contains("view client connected over the tailnet: iphone"))
        await phone.close()
        await local.close()
    }

    /// URLSession keeps its delegate even after a task fails, until invalidateAndCancel is called. Every failed
    /// reconnect used to retain a transport/session. Exercise the real Foundation ownership behavior, not just flags.
    @Test @MainActor func failedWebSocketReleasesItsSessionDelegate() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let url = try await daemon.webSocketURL()
        try Data("not JSON".utf8).write(to: daemon.dir.appendingPathComponent("whois.json"))
        for _ in 0..<3 {
            var transport: WebSocketTransport? = WebSocketTransport(url: url)
            weak var released = transport
            await #expect(throws: WebSocketTransport.WebSocketError.self) {
                try await transport!.open()
            }
            transport = nil
            try await eventually(.seconds(5)) { released == nil }
        }
    }

    @Test @MainActor func closedWebSocketReleasesItsSessionDelegate() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        var transport: WebSocketTransport? = WebSocketTransport(url: try await daemon.webSocketURL())
        weak var released = transport
        try await transport!.open()
        await transport!.close()
        // Repeated terminal callbacks/close must be harmless.
        await transport!.close()
        transport = nil
        try await eventually(.seconds(5)) { released == nil }
    }

    /// The app's Store: list, watch, send, answer; reconnect after a daemon restart.
    @Test @MainActor func storeReconnects() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let store = Store(
            endpoint: .local(socket: daemon.socket), client: "store-test", device: .mac, unsent: daemon.unsent)
        store.start()
        defer { store.stop() }
        let describe = { @MainActor in
            "link=\(store.link) sessions=\(store.sessions.map { "\($0.key):\($0.state):\($0.title ?? "-")" }) "
                + "models=\(store.models.mapValues { m in "\(m.state?.status as Any) items=\(m.items.count)" }) "
                + "error=\(store.lastError ?? "-")"
        }
        try await eventually(state: describe) { store.link == .connected }

        // A draft, saved as it's typed and listed with its text; submitted, it goes live and its item names it.
        let target = NewSession(
            project: daemon.workspace.path, checkout: .source, mode: .host,
            item: SessionItem(id: "linear:issue:test-hello", reference: nil, title: "Hello")
        ).target
        let box = PromptDraft(store: store, target: target)
        box.edit("hello store")
        await box.commit()
        try await eventually(state: describe) { store.drafts.first?.text == "hello store" }
        box.edit("hello store!")
        await box.commit()
        try await eventually(state: describe) { store.drafts.first?.text == "hello store!" }
        let key = try #require(await store.createSession(draft: box.key)?.created)
        try await eventually(state: describe) { store.drafts.isEmpty }
        try await eventually(state: describe) { store.sessions.first { $0.key == key }?.live != nil }
        store.watch(key)
        try await eventually(state: describe) { store.models[key].flatMap(assistantText) == "echo: hello store!" }
        #expect(store.sessions.first { $0.key == key }?.title == "Hello")

        store.send(key, text: "ask")
        try await eventually(state: describe) { store.models[key]?.state?.dialogs.isEmpty == false }
        #expect(store.outbox.isEmpty, "confirmed messages leave the outbox")
        let dialog = try #require(store.models[key]?.state?.dialogs.first)
        #expect(await store.answer(key, dialog: dialog.id, with: .value("alpha")))
        try await eventually(state: describe) {
            store.models[key]?.state?.status == .idle && store.models[key]?.state?.dialogs.isEmpty == true
        }

        // Its composer keeps unsent text.
        let composer = PromptDraft(store: store, target: .session(key))
        composer.edit("half a reply")
        await composer.commit()
        try await eventually(state: describe) { store.sessions.first { $0.key == key }?.draft?.text == "half a reply" }

        // The daemon restarts: its pi ends with it, and the session comes back live by itself, its composer text too.
        try daemon.restart()
        try await eventually(state: describe) { store.link != .connected }
        try await eventually(state: describe) { store.link == .connected }
        try await eventually(state: describe) { store.sessions.first { $0.key == key }?.live != nil }
        let kept = try #require(store.sessions.first { $0.key == key }?.draft)
        #expect(kept.key == composer.key && kept.text == "half a reply")
        store.unwatch(key)
        store.watch(key)
        // The resumed conversation: the first prompt is still its first message.
        try await eventually(state: describe) {
            store.models[key]?.items.contains {
                if case .user(let user) = $0 {
                    user.content.array?.first?["text"]?.string == "hello store!"
                } else {
                    false
                }
            } == true
        }
        store.send(key, text: "after restart")
        try await eventually { store.models[key].flatMap(assistantText) == "echo: after restart" }

        // Stopped by hand, then resumed: the same session and conversation.
        #expect(await store.stopSession(key))
        try await eventually(state: describe) { store.sessions.first { $0.key == key }?.state == .stopped }
        #expect(await store.resume(key))
        try await eventually(state: describe) { store.sessions.first { $0.key == key }?.live != nil }

        // Stopped again and deleted: gone from the list, its conversation file too.
        let file = try #require(store.sessions.first { $0.key == key }?.live?.piFile)
        #expect(await store.stopSession(key))
        try await eventually(state: describe) { store.sessions.first { $0.key == key }?.state == .stopped }
        #expect(await store.deleteSession(key))
        try await eventually(state: describe) { !store.sessions.contains { $0.key == key } }
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    /// A message sent while disconnected waits in the outbox and goes out once the store reconnects; a message the
    /// daemon refuses stays there as failed until retried or discarded.
    @Test @MainActor func outboxSurvivesADrop() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let local = try await daemon.connect("seed")
        let session = (key: try await local.live(daemon.workspace.path), ())
        let store = Store(
            endpoint: .local(socket: daemon.socket), client: "outbox", device: .mac, unsent: daemon.unsent)
        store.start()
        defer { store.stop() }
        try await eventually { store.link == .connected }
        store.watch(session.key)
        try await eventually { store.models[session.key]?.resumePoint != nil }

        // Disconnected: the message waits.
        store.stop()
        store.send(session.key, text: "while offline")
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.outbox.map(\.state) == [.sending])
        store.start()
        try await eventually(
            state: { "\(store.outbox)" },
            { store.outbox.isEmpty && store.models[session.key].flatMap(assistantText) == "echo: while offline" })
        let users = store.models[session.key]?.items.filter { if case .user = $0 { true } else { false } }
        #expect(users?.count == 2, "the first prompt, then the message, sent once")

        // Several messages written quickly reach pi in the order they were written.
        for text in ["slow 20", "second", "third"] { store.send(session.key, text: text) }
        try await eventually(
            state: { "\(store.outbox)" },
            { store.outbox.isEmpty && store.models[session.key].flatMap(assistantText) == "echo: third" })
        let texts = store.models[session.key]?.items.compactMap { item -> String? in
            if case .user(let user) = item {
                user.content.array?.first?["text"]?.string ?? user.content.string
            } else {
                nil
            }
        }
        #expect(texts == ["hi", "while offline", "slow 20", "second", "third"])

        // Refused: the session isn't live.
        store.send(424242, text: "nowhere")
        try await eventually(
            state: { "\(store.outbox)" },
            { if case .failed = store.outbox.first?.state { true } else { false } })
        let failed = try #require(store.outbox.first)
        #expect(store.withdraw(failed.id, for: .delete) == failed)
        #expect(store.outbox.isEmpty)
        await local.close()
    }

    /// Unsent work outlives the app: a message, an image, and a text save made by a store that never connected reach
    /// the host from a new store on the same folder, each once, the image with the message.
    @Test @MainActor func unsentWorkSurvivesARelaunch() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let local = try await daemon.connect("seed")
        let session = try await local.live(daemon.workspace.path)
        let endpoint = Endpoint.local(socket: daemon.socket)
        // A 2×2 RGB PNG.
        let png = try #require(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFElEQVR4nGP4z8DAAMIM/////w8AH+4F+7C4l8kAAAAASUVORK5CYII="
            ))

        // Never connected: nothing goes, everything is kept on the device.
        var closed: Store? = Store(endpoint: endpoint, client: "closed", device: .mac, unsent: daemon.unsent)
        closed?.attach(
            UnsentImage(
                id: "relaunch-img", draft: "relaunch-box", target: .session(session), mimeType: "image/png", at: 1),
            data: png
        ) { _ in }
        closed?.send(session, text: "with an image", draft: "relaunch-box", images: ["relaunch-img"])
        let other = NewSession(project: daemon.workspace.path, checkout: .source, mode: .host).target
        await #expect(throws: Connection.RequestError.notSent) {
            try await closed?.saveDraft(key: "kept", target: other, text: "typed offline", at: 5)
        }
        await closed?.flushUnsent()
        closed = nil

        let store = Store(endpoint: endpoint, client: "relaunched", device: .mac, unsent: daemon.unsent)
        store.start()
        defer { store.stop() }
        store.watch(session)
        let userMessages = { @MainActor in
            store.models[session]?.items.compactMap { item -> UserItem? in
                if case .user(let user) = item { user } else { nil }
            } ?? []
        }
        try await eventually(
            state: { "unsent=\(store.unsentWork.entries.count) drafts=\(store.drafts.map(\.text))" },
            {
                store.unsentWork.isEmpty && userMessages().count == 2
                    && store.drafts.contains { $0.key == "kept" && $0.text == "typed offline" }
            })
        let sent = try #require(userMessages().last)
        #expect(sent.content.array?.contains { $0["type"]?.string == "image" } == true, "the image went with it")
        // Nothing is left: a new store finds nothing.
        let next = Store(endpoint: endpoint, client: "next", device: .mac, unsent: daemon.unsent)
        try await Task.sleep(for: .milliseconds(200))
        #expect(next.unsentWork.isEmpty)
        await local.close()
    }

    /// Keep-awake from the app: the daemon's state is pushed, the toggle changes it, and the phone sees it too.
    @Test @MainActor func keepAwakeToggle() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let mac = Store(endpoint: .local(socket: daemon.socket), client: "mac", device: .mac, unsent: daemon.unsent)
        let phone = Store(
            endpoint: .remote(url: try await daemon.webSocketURL()), client: "phone", device: .iphone,
            unsent: daemon.unsent)
        mac.start()
        phone.start()
        defer {
            mac.stop()
            phone.stop()
        }
        // The test daemon's config.host.toml sets keep_awake = false.
        try await eventually { mac.daemon?.keepAwake == false && phone.daemon?.keepAwake == false }
        #expect(await mac.setKeepAwake(true))
        try await eventually { phone.daemon?.keepAwake == true && phone.daemon?.awake == false }
        let awake = PromptDraft(
            store: mac,
            target: NewSession(
                project: daemon.workspace.path, checkout: .source, mode: .host,
                item: SessionItem(id: "linear:issue:test-awake", reference: nil, title: "Awake")
            ).target)
        awake.edit("hi")
        await awake.commit()
        _ = try #require(await mac.createSession(draft: awake.key)?.created)
        try await eventually(
            state: { "\(String(describing: phone.daemon))" },
            { phone.daemon?.awake == true && phone.daemon?.sessions == 1 })
        #expect(await phone.setKeepAwake(false))
        try await eventually { mac.daemon?.keepAwake == false && mac.daemon?.awake == false }
    }

    /// Host logging from the app: the daemon holds it, every client sees the switch, and the Mac app's own capture
    /// follows it (`AppLogging.shared` is the host-controlled source on macOS).
    @Test @MainActor func hostLoggingSwitch() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let mac = Store(endpoint: .local(socket: daemon.socket), client: "mac", device: .mac, unsent: daemon.unsent)
        let phone = Store(
            endpoint: .remote(url: try await daemon.webSocketURL()), client: "phone", device: .iphone,
            unsent: daemon.unsent)
        mac.start()
        phone.start()
        defer {
            mac.stop()
            phone.stop()
        }
        try await eventually { mac.daemon?.logging == HostLogging(policy: .info, default: .info) }
        #expect(await mac.setHostLogging(.debug(expiration: .manual)))
        try await eventually { phone.daemon?.logging.policy == .debug(expiration: .manual) }
        #expect(AppLogging.shared.policy == .debug(expiration: .manual))
        #expect(await phone.setHostLogging(.info))
        try await eventually { mac.daemon?.logging.policy == .info }
        #expect(AppLogging.shared.policy == .info)
    }

    /// A connection that died unnoticed (open, but nothing answers): coming back to the foreground finds it within the
    /// probe's deadline, and the store shows it unresponsive, then reconnects once the daemon answers again.
    @Test @MainActor func foregroundFindsADeadConnection() async throws {
        let daemon = try Daemon()
        defer {
            daemon.thaw()
            daemon.stop()
        }
        let store = Store(
            endpoint: .remote(url: try await daemon.webSocketURL()), client: "verify", device: .mac,
            unsent: daemon.unsent)
        store.start()
        defer { store.stop() }
        try await eventually { store.link == .connected }

        // Alive: the check changes nothing.
        store.wake(.foreground)
        try await Task.sleep(for: .milliseconds(500))
        #expect(store.link == .connected)

        daemon.freeze()
        let started = ContinuousClock.now
        store.wake(.foreground)
        try await eventually(.seconds(5), state: { "\(store.link)" }, { store.link != .connected })
        // Unresponsive once the probe takes longer than `unresponsiveAfter` (1 s): soon, not after a timeout.
        #expect(started.duration(to: .now) < .seconds(2), "found by the check, not by waiting")

        daemon.thaw()
        store.wake(.foreground)
        try await eventually(state: { "\(store.link)" }, { store.link == .connected })
    }

    /// A quiet WebSocket stays up: the connection probes it while it's quiet, and the daemon answers, so it's never
    /// mistaken for a dead one.
    @Test @MainActor func idleWebSocketStaysUp() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let store = Store(
            endpoint: .remote(url: try await daemon.webSocketURL()), client: "idle", device: .mac, unsent: daemon.unsent
        )
        store.start()
        defer { store.stop() }
        try await eventually { store.link == .connected }
        try await Task.sleep(for: .seconds(14))
        #expect(store.link == .connected)
        let log = try String(contentsOf: daemon.log, encoding: .utf8)
        #expect(log.components(separatedBy: "view client connected over the tailnet").count - 1 == 1, "one connection")
    }

    /// Opening a session, going back to the list, and opening it again (the UI's onDisappear/onAppear): the model must
    /// come back each time, over the Unix socket and the WebSocket.
    @Test @MainActor func reopenASession() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let local = try await daemon.connect("seed")
        let session = (key: try await local.live(daemon.workspace.path, prompt: "seed"), ())
        let url = try await daemon.webSocketURL()
        for endpoint in [Endpoint.local(socket: daemon.socket), .remote(url: url)] {
            let store = Store(endpoint: endpoint, client: "reopen", device: .mac, unsent: daemon.unsent)
            store.start()
            defer { store.stop() }
            try await eventually { store.link == .connected && !store.sessions.isEmpty }
            for round in 1...3 {
                store.watch(session.key)
                try await eventually(
                    state: { "\(endpoint) round \(round): models=\(store.models.keys)" },
                    { store.models[session.key]?.resumePoint != nil })
                store.unwatch(session.key)
                #expect(store.models[session.key] != nil, "kept after the unwatch, to show at once next time")
            }
            // Something happens while it isn't watched: watching it again shows the kept copy at once, then catches it
            // up.
            let kept = try #require(store.models[session.key])
            try await local.sendMessage(session.key, text: "while unwatched")
            try await Task.sleep(for: .seconds(1))
            store.watch(session.key)
            #expect(store.models[session.key] == kept, "the kept copy shows before the daemon answers")
            try await eventually(
                state: { "\(endpoint): \(store.models[session.key].flatMap(assistantText) ?? "-")" },
                { store.models[session.key].flatMap(assistantText) == "echo: while unwatched" })
            #expect(store.models[session.key]?.resumePoint?.view == kept.resumePoint?.view, "caught up")
            store.unwatch(session.key)
            // Back, then straight back in (old screen's unwatch, then the new screen's watch) on an idle session: no
            // new changes will come, so the model has to come from a snapshot after the re-watch.
            store.watch(session.key)
            try await eventually { store.models[session.key]?.resumePoint != nil }
            for _ in 1...5 {
                store.unwatch(session.key)
                store.watch(session.key)
            }
            try await eventually(
                state: { "\(endpoint): unwatch+watch left models=\(store.models.keys)" },
                { store.models[session.key]?.resumePoint != nil })
            store.unwatch(session.key)
            // SwiftUI can show the new screen (watch) before it removes the old one (unwatch) for the same session.
            store.watch(session.key)
            try await eventually { store.models[session.key]?.resumePoint != nil }
            store.watch(session.key)
            store.unwatch(session.key)
            try await Task.sleep(for: .milliseconds(300))
            #expect(
                store.models[session.key] != nil,
                "\(endpoint): the newer screen's watch survives the older one's unwatch")
            store.send(session.key, text: "still watched")
            try await eventually(
                state: { "\(endpoint): \(store.models[session.key].flatMap(assistantText) ?? "-")" },
                { store.models[session.key].flatMap(assistantText) == "echo: still watched" })
            store.unwatch(session.key)
        }
        await local.close()
    }
}
