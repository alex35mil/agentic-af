import Foundation
import Network
import PitonBenchFixture
import PitonKit

/// The daemon's side of a `view` connection, as far as one conversation needs it, on a loopback WebSocket: the app's own
/// `Store` and transport connect to it as they do to a host over the tailnet (`Endpoint.remote`). A sandboxed worker
/// can't connect to a Unix socket, but loopback TCP is open.
///
/// It answers the hello and every request: an empty success, then for `sessions.subscribe` the session list and for
/// `session.watch` the conversation's snapshot. It sends changes when the bench asks. Everything runs on its own queue,
/// off the main thread the bench measures; its CPU time still counts in the process's.
final class FakeDaemon: @unchecked Sendable {
    // @unchecked: every mutable field is touched only on `queue`.
    private let queue = DispatchQueue(label: "piton-bench.daemon", qos: .userInitiated)
    private let listener: NWListener
    private let conversation: LongConversation
    private var connection: NWConnection?
    private var seq = 0
    private var status = SessionStatus.idle
    private var watch = Watch.waiting(nil)

    /// Whether the app has the snapshot yet, and who waits for it.
    private enum Watch {
        case waiting(CheckedContinuation<Void, Never>?)
        case watched
    }

    init(conversation: LongConversation) throws {
        self.conversation = conversation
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

    /// Returns once the app has the conversation's snapshot.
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

    /// Sends `changes` now, in order.
    func apply(_ changes: [JSON]) {
        queue.async { changes.forEach(self.commit) }
    }

    /// Sends each change at its time, in seconds from now.
    func stream(_ changes: [(at: Double, change: JSON)]) {
        for (at, change) in changes {
            queue.asyncAfter(deadline: .now() + at) { self.commit(change) }
        }
    }

    /// The session's status: its list entry and its view's state.
    func set(status: SessionStatus) {
        queue.async {
            self.status = status
            self.send(LongConversation.sessions(status: status))
            self.commit(.object(["op": .string("state"), "state": LongConversation.state(status: status)]))
        }
    }

    private func accept(_ connection: NWConnection) {
        self.connection?.cancel()
        self.connection = connection
        connection.start(queue: queue)
        receive(connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, let request = try? JSONDecoder().decode(JSON.self, from: data) { self.handle(request) }
            self.receive(connection)
        }
    }

    private func handle(_ request: JSON) {
        // The hello has no id and gets no reply.
        guard let id = request["id"] else { return }
        send(.object(["type": .string("reply"), "id": id, "ok": .bool(true), "data": .object([:])]))
        switch request["type"]?.string {
        case "sessions.subscribe":
            send(LongConversation.sessions(status: status))
        case "session.watch":
            send(conversation.snapshot(seq: seq, status: status))
            if case .waiting(let waiting) = watch { waiting?.resume() }
            watch = .watched
        default:
            break
        }
    }

    private func commit(_ change: JSON) {
        seq += 1
        send(LongConversation.change(seq: seq, change))
    }

    private func send(_ line: JSON) {
        guard let connection, let data = try? JSONEncoder().encode(line) else { return }
        let context = NWConnection.ContentContext(
            identifier: "line", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }
}
