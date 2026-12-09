import Foundation
import Network
import PitonBenchFixture
import PitonKit

/// The daemon's side of a `view` connection, as far as the bench's sessions need it, on a loopback WebSocket: the app's
/// own `Store` and transport connect to it as they do to a host over the tailnet (`Endpoint.remote`). A sandboxed worker
/// can't connect to a Unix socket, but loopback TCP is open.
///
/// It answers the hello and every request: `code.highlight` with highlighted code (`highlight`), `conversation.history`
/// with a page of the session's older items, anything else with an empty success, then for `sessions.subscribe` the
/// session list, and for `session.watch` the session's snapshot, or what changed since `from` as the daemon resumes a
/// client. It sends a
/// watched session's changes when the bench makes them, and can drop the connection to make the app reconnect.
/// Everything runs on its own queue, off the main thread the bench measures; its CPU time still counts in the process's.
final class FakeDaemon: @unchecked Sendable {
    // @unchecked: every mutable field is touched only on `queue`.
    private let queue = DispatchQueue(label: "piton-bench.daemon", qos: .userInitiated)
    private let listener: NWListener
    private var connection: NWConnection?
    private var sessions: [SessionKey: BenchSession]
    /// The sessions the current connection watches.
    private var watching: Set<SessionKey> = []
    private var watch = Watch.waiting(nil)
    /// When the last resuming watch (one with `from`) arrived.
    private var resumedAt: ContinuousClock.Instant?
    /// Whether `conversation.history` replies go at once, or wait for the bench (`releaseHistory`).
    private var history = HistoryReplies.immediate
    /// How many `conversation.history` requests came, per session.
    private var historyRequests: [SessionKey: Int] = [:]

    /// How `conversation.history` is answered.
    private enum HistoryReplies {
        case immediate
        /// Each reply is held until the bench releases it, so it can look at the window just before a page lands.
        case held([JSON])
    }

    /// Whether the app has the first snapshot yet, and who waits for it.
    private enum Watch {
        case waiting(CheckedContinuation<Void, Never>?)
        case watched
    }

    init(sessions: [BenchSession]) throws {
        self.sessions = Dictionary(uniqueKeysWithValues: sessions.map { ($0.key, $0) })
        let parameters = NWParameters.tcp
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = 64 * 1024 * 1024
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts listening: the URL the app connects to.
    func start() async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let listener = listener
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .setup, .waiting, .cancelled: break
                @unknown default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
        guard let url = URL(string: "ws://127.0.0.1:\(port)") else { throw URLError(.badURL) }
        return url
    }

    /// Returns once the app has its first snapshot.
    func watched() async {
        await withCheckedContinuation { continuation in
            queue.async {
                switch self.watch {
                case .watched: continuation.resume()
                case .waiting: self.watch = .waiting(continuation)
                }
            }
        }
    }

    /// Makes `changes` to the bench's conversation now, in order.
    func apply(_ changes: [JSON]) {
        queue.async {
            for change in changes { self.commit(change, to: LongConversation.session) }
        }
    }

    /// Makes each change at its time, in seconds from now.
    func stream(_ changes: [(at: Double, change: JSON)]) {
        for (at, change) in changes {
            queue.asyncAfter(deadline: .now() + at) { self.commit(change, to: LongConversation.session) }
        }
    }

    /// The conversation's status: its list entry and its view's state, with what its run is doing.
    func set(status: SessionStatus, doing: JSON = .null) {
        queue.async {
            self.sessions[LongConversation.session]?.status = status
            self.sendSessions()
            self.commit(
                .object(["op": .string("state"), "state": LongConversation.state(status: status, doing: doing)]),
                to: LongConversation.session)
        }
    }

    /// Drops the connection, then makes `changes` to the conversation while the app is away. The app reconnects on its
    /// own and resumes. Returns the conversation's `seq` after them.
    func drop(then changes: [JSON]) async -> UInt64 {
        await withCheckedContinuation { continuation in
            queue.async {
                self.connection?.cancel()
                self.connection = nil
                self.watching = []
                for change in changes { self.commit(change, to: LongConversation.session) }
                continuation.resume(returning: UInt64(self.sessions[LongConversation.session]?.seq ?? 0))
            }
        }
    }

    /// Holds every `conversation.history` reply from now on, until `releaseHistory` sends it.
    func holdHistory() {
        queue.async {
            switch self.history {
            case .immediate: self.history = .held([])
            case .held: break
            }
        }
    }

    /// How many `conversation.history` replies are held.
    func heldHistory() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async {
                switch self.history {
                case .immediate: continuation.resume(returning: 0)
                case .held(let replies): continuation.resume(returning: replies.count)
                }
            }
        }
    }

    /// Sends the held replies, and holds the next ones too.
    func releaseHistory() {
        queue.async {
            switch self.history {
            case .immediate: break
            case .held(let replies):
                self.history = .held([])
                for reply in replies { self.send(reply) }
            }
        }
    }

    /// How many `conversation.history` requests `session` got so far.
    func historyRequests(_ session: SessionKey) async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.historyRequests[session] ?? 0) }
        }
    }

    /// When the last resuming watch arrived.
    func lastResume() async -> ContinuousClock.Instant? {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: self.resumedAt) } }
    }

    private func accept(_ connection: NWConnection) {
        self.connection?.cancel()
        self.connection = connection
        watching = []
        connection.start(queue: queue)
        receive(connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, self.connection === connection else { return }
            if let data, let request = try? JSONDecoder().decode(JSON.self, from: data) { self.handle(request) }
            self.receive(connection)
        }
    }

    private func handle(_ request: JSON) {
        // The hello has no id and gets no reply.
        guard let id = request["id"] else { return }
        if request["type"]?.string == "code.highlight" {
            send(.object(["type": .string("reply"), "id": id, "ok": .bool(true), "data": Self.highlight(request)]))
            return
        }
        if request["type"]?.string == "conversation.history" {
            guard case .integer(let key)? = request["session"], let session = sessions[SessionKey(key)],
                case .integer(let before)? = request["before"]
            else { return }
            let limit: Int =
                switch request["limit"] {
                case .integer(let limit)?: Int(limit)
                case .null?, .bool?, .number?, .string?, .array?, .object?, nil: Paging.limit
                }
            historyRequests[session.key, default: 0] += 1
            let page = session.history(before: Int(before), limit: limit)
            let reply = JSON.object(["type": .string("reply"), "id": id, "ok": .bool(true), "data": page])
            switch history {
            case .immediate: send(reply)
            case .held(let replies): history = .held(replies + [reply])
            }
            return
        }
        send(.object(["type": .string("reply"), "id": id, "ok": .bool(true), "data": .object([:])]))
        switch request["type"]?.string {
        case "sessions.subscribe":
            sendSessions()
        case "session.watch":
            guard case .integer(let key)? = request["session"], let session = sessions[SessionKey(key)] else { return }
            watching.insert(session.key)
            if let from = request["from"], case .integer(let view)? = from["view"],
                case .integer(let seq)? = from["seq"]
            {
                resumedAt = .now
                // As the daemon catches a client up: what changed since in one line, or a snapshot when it can't.
                send(session.catchUp(view: ViewID(view), since: Int(seq)) ?? session.snapshot)
            } else {
                send(session.snapshot)
            }
            if case .waiting(let waiting) = watch { waiting?.resume() }
            watch = .watched
        case "session.unwatch":
            guard case .integer(let key)? = request["session"] else { return }
            watching.remove(SessionKey(key))
        default:
            break
        }
    }

    /// A `code.highlight` reply, so code blocks draw as the core's would. The bench's code is Swift of four shapes
    /// (`LongConversation.code`); this tags what the core would in them: a `//` line is a comment, `let`, `guard`,
    /// `else`, and `return` are keywords, `nil` a constant, a quoted word a string. Everything else is plain.
    private static func highlight(_ request: JSON) -> JSON {
        let code = request["code"]?.string ?? ""
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map { line -> JSON in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                return .array([.object(["text": .string(String(line)), "meaning": .string("comment")])])
            }
            var runs: [JSON] = []
            for (index, word) in line.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { runs.append(.object(["text": .string(" ")])) }
                if word.isEmpty { continue }
                let meaning: String? =
                    switch word {
                    case "let", "guard", "else", "return": "keyword"
                    case "nil": "constant"
                    default: word.hasPrefix("\"") ? "string" : nil
                    }
                var run: [String: JSON] = ["text": .string(String(word))]
                if let meaning { run["meaning"] = .string(meaning) }
                runs.append(.object(run))
            }
            return .array(runs)
        }
        return .object(["language": request["language"] ?? .null, "lines": .array(lines)])
    }

    private func sendSessions() {
        send(LongConversation.sessions(sessions.values.sorted { $0.key > $1.key }.map(\.entry)))
    }

    private func commit(_ change: JSON, to key: SessionKey) {
        guard let line = sessions[key]?.commit(change) else { return }
        if watching.contains(key) { send(line) }
    }

    private func send(_ line: JSON) {
        guard let connection, let data = try? JSONEncoder().encode(line) else { return }
        let context = NWConnection.ContentContext(
            identifier: "line", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }
}

/// A session as the fake daemon keeps it: its items, kept current with every change it makes, and the `seq` each item
/// last changed at, for catching a client up as the daemon does (`View::catch_up`). It opens with a window of them and
/// pages back through the rest, cut by `paging`.
struct BenchSession {
    let key: SessionKey
    let title: String
    var status: SessionStatus = .idle
    /// Every item, oldest first.
    private(set) var items: [JSON]
    let paging: Paging
    /// How many items a snapshot holds, when fixed: the bench's main conversation opens on its whole `count` window, so
    /// every phase draws the same items whatever the paging. Nil: the paging's window, as the daemon cuts it.
    let window: Int?
    private(set) var seq = 0
    /// The `seq` each item last changed at, by its id.
    private var changed: [JSON: Int] = [:]
    private var state: JSON?
    /// What its prompt box holds, when anything.
    let draft: String?

    init(
        key: SessionKey, title: String, items: [JSON], paging: Paging = .entries, window: Int? = nil,
        draft: String? = nil
    ) {
        self.key = key
        self.title = title
        self.items = items
        self.paging = paging
        self.window = window
        self.draft = draft
    }

    var snapshot: JSON {
        let start =
            window.map { max(items.count - $0, 0) }
            ?? paging.start(end: items.count, limit: Paging.limit, starts: Paging.entryStarts(items))
        return LongConversation.snapshot(
            session: key, seq: seq, items: Array(items[start...]), hasMore: start > 0, title: title, status: status)
    }

    /// The `conversation.history` reply: the page of `limit` before item `before`.
    func history(before: Int, limit: Int) -> JSON {
        let end = LongConversation.end(of: items, before: before)
        let start = paging.start(end: end, limit: limit, starts: Paging.entryStarts(Array(items[..<end])))
        return LongConversation.history(session: key, items[start..<end])
    }

    var entry: JSON { LongConversation.entry(session: key, title: title, status: status, draft: draft) }

    /// The `catch_up` line for a client that has `view` up to `seq`, or nil when it needs a snapshot.
    func catchUp(view: ViewID, since seq: Int) -> JSON? {
        guard view == LongConversation.view, seq <= self.seq, seq >= 0 else { return nil }
        let changed = items.filter { item in item["id"].flatMap { self.changed[$0] }.map { $0 > seq } ?? false }
        return .object([
            "type": .string("catch_up"), "session": .integer(Int64(key)), "view": .integer(Int64(view)),
            "seq": .integer(Int64(self.seq)), "items": .array(changed),
            "state": state ?? LongConversation.state(status: status, title: title),
        ])
    }

    /// Applies `change` to the items and returns its line.
    mutating func commit(_ change: JSON) -> JSON {
        seq += 1
        apply(change)
        return LongConversation.change(seq: seq, change, session: key)
    }

    private mutating func apply(_ change: JSON) {
        switch change["op"]?.string {
        case "append":
            guard let item = change["item"] else { return }
            items.append(item)
            if let id = item["id"] { changed[id] = seq }
        case "replace":
            guard let item = change["item"], let index = index(of: item["id"]) else { return }
            items[index] = item
            if let id = item["id"] { changed[id] = seq }
        case "state":
            state = change["state"]
        case "delta":
            guard let index = index(of: change["item"]), case .integer(let block)? = change["index"],
                let field = change["field"]?.string, let text = change["text"]?.string,
                case .object(var item) = items[index], case .array(var content)? = item["content"],
                content.indices.contains(Int(block)), case .object(var map) = content[Int(block)]
            else { return }
            map[field] = .string((map[field]?.string ?? "") + text)
            content[Int(block)] = .object(map)
            item["content"] = .array(content)
            items[index] = .object(item)
            if let id = change["item"] { changed[id] = seq }
        default:
            break
        }
    }

    private func index(of id: JSON?) -> Int? {
        guard let id else { return nil }
        return items.lastIndex { $0["id"] == id }
    }
}
