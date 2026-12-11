import Foundation

@testable import PitonKit

/// A daemon on the other end of a fake transport, scripted by a test: it answers requests (`answer`), can go silent (no
/// replies, no pongs) as a dead proxy leg does, can hold pongs back, and can reset the connection.
actor FakeTransport: Transport {
    /// What the daemon does with one request.
    enum Answer: Sendable {
        /// Replies with this data.
        case ok(JSON)
        /// Refuses it.
        case refused(String)
        /// Never replies.
        case none
    }

    nonisolated let lines: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var answer: @Sendable (_ type: String, _ request: JSON) -> Answer
    /// Requests the daemon received, in order: their `type` and the whole object.
    private(set) var received: [(type: String, json: JSON)] = []
    /// While set, nothing gets through: no replies, and probes fail after their timeout.
    private(set) var silent = false
    /// How long a probe takes to be answered while not silent.
    var pongDelay: Duration = .zero
    /// Probes sent so far.
    private(set) var probes = 0
    private(set) var closed = false
    /// Bytes moved, as `traffic` reports them; a test advances them to show progress.
    var progress = Traffic()

    init(answer: @escaping @Sendable (_ type: String, _ request: JSON) -> Answer = FakeTransport.standard) {
        (lines, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.answer = answer
    }

    /// Replies to everything with no data, and to `sessions.subscribe` with an empty list first.
    static let standard: @Sendable (String, JSON) -> Answer = { _, _ in .ok(.object([:])) }

    func setAnswer(_ answer: @escaping @Sendable (String, JSON) -> Answer) {
        self.answer = answer
    }

    func setSilent(_ silent: Bool) {
        self.silent = silent
    }

    func setPongDelay(_ delay: Duration) {
        pongDelay = delay
    }

    func advance(sent: Int64 = 0, received: Int64 = 0) {
        progress.sent += sent
        progress.received += received
    }

    /// Requests received of `type`.
    func count(_ type: String) -> Int {
        received.filter { $0.type == type }.count
    }

    func types() -> [String] {
        received.map(\.type)
    }

    /// The daemon pushes a line (a session list, a change).
    func push(_ line: JSON) {
        guard !silent, !closed else { return }
        continuation.yield(try! JSONEncoder().encode(line))
    }

    /// The connection resets: the read side ends at once.
    func reset() {
        guard !closed else { return }
        closed = true
        continuation.finish()
    }

    // MARK: Transport

    func send(_ line: Data) async throws {
        guard !closed else { throw TransportError.closed }
        guard let json = try? JSONDecoder().decode(JSON.self, from: line), let type = json["type"]?.string else {
            // The hello.
            return
        }
        received.append((type, json))
        guard !silent, let id = json["id"] else { return }
        let reply: JSON
        switch answer(type, json) {
        case .ok(let data):
            reply = .object(["type": .string("reply"), "id": id, "ok": .bool(true), "data": data])
        case .refused(let message):
            reply = .object(["type": .string("reply"), "id": id, "ok": .bool(false), "error": .string(message)])
        case .none:
            return
        }
        // After the request's own write returns, as a real reply arrives.
        let encoded = try JSONEncoder().encode(reply)
        Task { self.deliver(encoded) }
    }

    private func deliver(_ line: Data) {
        guard !silent, !closed else { return }
        continuation.yield(line)
    }

    func close() async {
        reset()
    }

    func probe(within timeout: Duration, reason: String) async -> Bool {
        probes += 1
        guard !closed else { return false }
        if silent || pongDelay > timeout {
            try? await Task.sleep(for: timeout)
            // Still dead: the transport closes itself, as the WebSocket's does.
            if silent || pongDelay > timeout {
                reset()
                return false
            }
            return true
        }
        try? await Task.sleep(for: pongDelay)
        return !closed
    }

    func traffic() async -> Traffic {
        progress
    }
}

/// A connector over fake transports: each connection gets the next one `make` returns, and the test keeps them to
/// script.
final class FakeConnector: @unchecked Sendable {
    // @unchecked: `opened` is guarded by `lock`.
    private let lock = NSLock()
    private var opened: [FakeTransport] = []
    private let make: @Sendable () async throws -> FakeTransport

    init(make: @escaping @Sendable () async throws -> FakeTransport = { FakeTransport() }) {
        self.make = make
    }

    var transports: [FakeTransport] {
        lock.withLock { opened }
    }

    var last: FakeTransport? { transports.last }

    func connector(_ liveness: Liveness) -> Connector {
        Connector(liveness: liveness) { [self] _ in
            let transport = try await make()
            record(transport)
            return transport
        }
    }

    private func record(_ transport: FakeTransport) {
        lock.withLock { opened.append(transport) }
    }
}

/// Counts connections opened, for a connector that treats the first differently.
actor OpenCount {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

/// Timings for tests: the same rules in milliseconds.
let fastLiveness = Liveness(
    idle: .milliseconds(150), overdue: .milliseconds(100), answer: .milliseconds(100), replaceAfter: .milliseconds(20),
    unresponsiveAfter: .milliseconds(40), minimumRate: 64 * 1024, largeReply: .milliseconds(400))

/// Waits until `condition` holds, or fails the test after `timeout`.
@MainActor
func until(
    _ what: @autoclosure () -> String = "", timeout: Duration = .seconds(5), line: Int = #line,
    _ condition: @MainActor () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        if ContinuousClock.now > deadline {
            struct TimedOut: Error, CustomStringConvertible {
                let description: String
            }
            throw TimedOut(description: "timed out at line \(line): \(what())")
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// An empty session list, as the daemon pushes after `sessions.subscribe`.
let emptySessions: JSON = .object([
    "type": .string("sessions"), "sessions": .array([]), "drafts": .array([]), "groups": .array([]),
])
