import Foundation
import Network
import Observation

/// Where the app reaches the daemon.
public enum Endpoint: Sendable, Hashable, Codable {
    /// The daemon's Unix socket (the macOS app on the same Mac).
    case local(socket: String)
    /// The tailnet WebSocket (`ws://<mac>:7357`), for the phone and other devices.
    case remote(url: URL)

    /// The daemon's socket. Fixed: the daemon's `socket` setting is an override for tests and development, and a daemon
    /// using another socket runs without the Mac app (docs/daemon.md).
    public static var defaultLocal: Endpoint {
        .local(socket: NSHomeDirectory() + "/.local/state/piton/piton.sock")
    }

    func transport(diagnosticID: String) async throws -> any Transport {
        switch self {
        case .local(let socket): try UnixSocketTransport(path: socket)
        case .remote(let url): try await WebSocketTransport.connect(to: url, diagnosticID: diagnosticID)
        }
    }

    public var label: String {
        switch self {
        case .local: "This Mac"
        case .remote(let url): url.host() ?? url.absoluteString
        }
    }

    /// Whether the device's network decides if it can be reached: a Unix socket on this Mac needs none.
    var needsNetwork: Bool {
        switch self {
        case .local: false
        case .remote: true
        }
    }
}

/// How a store opens its connections: the transport, and when a connection checks that the daemon still answers.
public struct Connector: Sendable {
    public let open: @Sendable (_ diagnosticID: String) async throws -> any Transport
    public let liveness: Liveness

    public init(liveness: Liveness, open: @escaping @Sendable (_ diagnosticID: String) async throws -> any Transport) {
        self.liveness = liveness
        self.open = open
    }

    /// The endpoint's own transport, with the default timings: what the apps use.
    public static func standard(_ endpoint: Endpoint) -> Connector {
        Connector(liveness: Liveness()) { id in try await endpoint.transport(diagnosticID: id) }
    }
}

/// The app's state: one connection to the daemon, the session list, and the sessions being watched. Reconnects with
/// backoff when the connection drops, resuming every watched session from its last `seq`.
@MainActor
@Observable
public final class Store {
    /// The connection to the daemon: set only through `transition` (see `Link`).
    public private(set) var link: Link = .connecting(attempt: 1)
    /// Every session the host keeps, in any state but archived.
    public private(set) var sessions: [SessionEntry] = []
    /// The drafts of sessions not created yet, newest first.
    public private(set) var drafts: [Draft] = []
    /// Sessions under their Epic or parent Task, as the daemon groups them.
    public private(set) var sessionGroups: [SessionGroup] = []
    /// Daemon-wide state (keep-awake); nil until the daemon sends it. Setting it updates the key bindings.
    public private(set) var daemon: DaemonState? {
        didSet {
            guard let daemon else { return }
            keymapBlocks = daemon.keyboardShortcuts
            // A selection the host can't resolve keeps the last good theme.
            if let resolved = daemon.theme.resolved { theme = resolved }
        }
    }
    /// The theme the host resolved for this device: this device's cache until the daemon sends its state; nil before
    /// the first one ever (the app's built-in look).
    public private(set) var theme: ResolvedTheme? = ThemeCache().theme()
    /// The host's `[[keyboard.shortcuts]]` blocks: this device's cache until the daemon sends its state.
    public private(set) var keymapBlocks = KeymapCache().blocks()
    /// The defaults and the host's blocks, for this device.
    public var keymap: Keymap { Keymap(file: keymapBlocks, device: device) }
    /// Models of watched sessions, and of the last few shown before them (`kept`), by key. A kept session's model is what
    /// it was when it stopped being watched: watching it again shows it at once and catches it up.
    public private(set) var models: [SessionKey: SessionModel] = [:]
    /// The sessions no longer watched whose models stay, most recent last.
    private var kept = KeptSessions(limit: 5)
    /// The sessions the store has models for, or is getting them for: watched or kept. What's cached for a session (its
    /// images) lives as long as it's here. Changes only on a watch, an unwatch, or a session ending, never with a model:
    /// a view reading it doesn't redraw for every streamed change.
    public var shown: Set<SessionKey> { Set(watchers.keys).union(kept.sessions) }
    /// Watched live sessions' context panels, by key: the daemon's latest.
    public private(set) var contexts: [SessionKey: SessionContext] = [:]
    /// The context boxes switched in each session, kept while the app runs; a session's switches outlive its watch.
    public var contextModes = ContextBoxModes()
    /// Where the user left each conversation reading, while the app runs: it opens there again. A conversation left
    /// following its end has none. Not observed: the conversation reads it as it opens, and writes it as it scrolls. Kept
    /// with the view its item is of, so a spot from before pi started again is never looked for among new ids.
    @ObservationIgnored public var readingSpots: [SessionKey: SavedSpot] = [:]
    /// The last failed request, for the UI to show.
    public var lastError: String?
    /// What the host hasn't confirmed, in the order the user made it: messages, images added to or removed from a box,
    /// and a box's text. Kept on the device (`unsent`), and delivered oldest first whenever the link is connected.
    public private(set) var unsentWork = UnsentWork()
    /// Messages not yet confirmed by the daemon, oldest first. A message leaves the outbox when the daemon accepts it
    /// (it then appears in the conversation); see `send`.
    public var outbox: [Outgoing] { unsentWork.messages }
    /// Prompt boxes' text saves the host hasn't answered, the last one per draft key; see `saveDraft`.
    var unsavedDrafts: [UnsavedDraft] { unsentWork.texts }
    /// Writes the unsent work to the device, off the main thread.
    private let writer: UnsentWriter
    /// Loading what an earlier run left: nothing is delivered before it's in.
    private var loading: Task<Void, Never>?

    public let endpoint: Endpoint
    private let client: String
    /// The device this app runs on: the host resolves client settings for it.
    public let device: ClientDevice
    private let connector: Connector
    private var connection: Connection?
    /// A connection opened beside a quiet one when the app came back to the foreground, ready to take over: `run`
    /// adopts it when the quiet one closes.
    private var replacement: (connection: Connection, trace: Diagnostics)?
    /// Highlighted code by content (`highlight`).
    @ObservationIgnored private lazy var highlights = CodeHighlights { [weak self] language, code in
        guard let self else { throw Connection.RequestError.notSent }
        return try await self.read { try await $0.highlight(language: language, code: code) }
    }
    /// Pending file reviews' diffs, by session and dialog (`fileReview`).
    @ObservationIgnored private var reviews: [ReviewKey: FileDiff] = [:]
    private struct ReviewKey: Hashable {
        let session: SessionKey
        let dialog: String
    }
    /// How many screens are watching each session. SwiftUI can show a new screen (watch) before it removes the old
    /// one (unwatch) for the same session, so a set would drop the newer screen's watch.
    private var watchers: [SessionKey: Int] = [:]
    private var watched: Dictionary<SessionKey, Int>.Keys { watchers.keys }
    private var runner: Task<Void, Never>?
    private let diagnostics = Diagnostics()
    private var pathMonitor: NWPathMonitor?
    /// A connection check in flight (`wake`), so overlapping triggers send one ping.
    private var verifying: Task<Void, Never>?
    /// Attempts that failed in a row since the last connection that worked: the next delay grows with it.
    private var failures = 0
    /// The wait `run` is in (before a retry, or for the network), and which one: `wake` ends it early.
    private var sleeper: CheckedContinuation<Void, Never>?
    private var sleepID = 0
    /// Reads waiting for the next connection (`read`), resumed when the link is connected again.
    private var readyWaiters: [UUID: CheckedContinuation<Connection?, Never>] = [:]
    /// How long a read lost with its connection waits for the next one.
    static let readWait: Duration = .seconds(15)

    /// A store that reaches `endpoint` through `connector` (tests pass one over a fake transport), keeping its unsent
    /// work in `unsent`. What an earlier run left there is loaded first and delivered once connected.
    public init(
        endpoint: Endpoint, client: String, device: ClientDevice, connector: Connector, unsent: UnsentStorage
    ) {
        self.endpoint = endpoint
        self.client = client
        self.device = device
        self.connector = connector
        writer = UnsentWriter(unsent, endpoint: endpoint)
        let writer = writer
        let diagnostics = diagnostics
        loading = Task { [weak self] in
            let loaded = await writer.load()
            switch loaded {
            case .none:
                break
            case .work(let work):
                diagnostics.record(
                    "unsent.loaded entries=\(work.entries.count) messages=\(work.messages.count)", detail: .info)
                self?.unsentWork.prepend(work)
            case .setAside:
                diagnostics.record("unsent.set_aside reason=unreadable", detail: .info)
            case .failed(let code):
                diagnostics.record("unsent.load_failed code=\(code)", detail: .info)
            }
            self?.loading = nil
            self?.deliverOutbox()
        }
    }

    /// A store that reaches `endpoint` through its own transport (`Connector.standard`).
    public convenience init(endpoint: Endpoint, client: String, device: ClientDevice, unsent: UnsentStorage) {
        self.init(endpoint: endpoint, client: client, device: device, connector: .standard(endpoint), unsent: unsent)
    }

    /// Writes what's unsent now (the latest wins). Messages and images are written as soon as they're made; text
    /// only while the connection isn't known to be live, or when `withText` (leaving the foreground).
    @discardableResult
    private func persist(withText: Bool = false) -> Task<Void, Never> {
        let work = unsentWork.persisted(withText: withText || !link.isConnected)
        writes += 1
        let version = writes
        let writer = writer
        return Task { await writer.write(work, version: version) }
    }

    /// Writes made so far, numbering each so the writer never lets an older one replace a newer one.
    @ObservationIgnored private var writes: UInt64 = 0

    /// Writes everything the host hasn't confirmed, text included, and returns once it's on disk: for leaving the
    /// foreground (iOS suspends the app soon after) and for quitting.
    public func flushUnsent() async {
        await persist(withText: true).value
    }

    /// Starts connecting (and keeps reconnecting) until `stop`.
    public func start() {
        guard runner == nil else { return }
        diagnostics.record("store.start")
        let monitor = NWPathMonitor()
        let diagnostics = diagnostics
        monitor.pathUpdateHandler = { [weak self] path in
            // Status/interface types only: no IP addresses, Wi-Fi names, or endpoint URLs.
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map { String(describing: $0.type) }.joined(separator: ",")
            diagnostics.record(
                "network.path status=\(path.status) interfaces=\(interfaces) expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
            )
            // A network change (Wi-Fi to cellular, a VPN or proxy switching) can leave the connection dead while
            // writes still seem to succeed. The first update is the current path, not a change.
            let signature = "\(path.status) \(interfaces)"
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(to: signature, satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "piton.network-diagnostics"))
        pathMonitor = monitor
        runner = Task { [weak self] in await self?.run() }
    }

    public func stop() {
        diagnostics.record("store.stop")
        releaseTextWaiters()
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPath = nil
        verifying?.cancel()
        verifying = nil
        runner?.cancel()
        runner = nil
        endSleep()
        for waiter in readyWaiters.values { waiter.resume(returning: nil) }
        readyWaiters.removeAll()
        let connection = connection
        let replacement = replacement?.connection
        self.connection = nil
        self.replacement = nil
        Task {
            await connection?.close()
            await replacement?.close()
        }
    }

    /// Makes sure the connection works, for when it may have died unnoticed: the app returning to the foreground (iOS
    /// suspends it in the background), or a network change. A store waiting to retry retries now, with the shortest
    /// delay again. A connected store probes the daemon; coming back to the foreground, a probe still unanswered after
    /// `Liveness.replaceAfter` opens a replacement beside the connection, and whichever answers first is kept.
    public func wake(_ reason: Wakeup) {
        guard runner != nil else { return }
        failures = 0
        switch link {
        case .offline, .connecting:
            return
        case .retrying:
            diagnostics.record("store.retry_now reason=\(reason.rawValue)", detail: .info)
            endSleep()
        case .connected, .unresponsive:
            check(reason)
        }
    }

    /// Probes the connection; see `wake`.
    private func check(_ reason: Wakeup) {
        guard let connection, verifying == nil else { return }
        let liveness = connector.liveness
        verifying = Task { [weak self] in
            let started = ContinuousClock.now
            let probe = Task { await connection.probe(reason: reason.rawValue) }
            let replacing: Task<Void, Never>? =
                switch reason {
                case .foreground, .user:
                    Task { [weak self] in
                        try? await Task.sleep(for: liveness.replaceAfter)
                        guard !Task.isCancelled else { return }
                        await self?.replace(connection)
                    }
                case .network: nil
                }
            let alive = await probe.value
            if alive { replacing?.cancel() }
            await replacing?.value
            self?.diagnostics.record(
                "store.verified reason=\(reason.rawValue) alive=\(alive) elapsed=\(started.duration(to: .now))",
                detail: .info)
            self?.verifying = nil
        }
    }

    /// Opens a connection beside `quiet`; when it's ready before `quiet` answers its probe (the caller cancels this
    /// task when it does), it takes over and `quiet` is closed.
    private func replace(_ quiet: Connection) async {
        let trace = Diagnostics()
        trace.record("connect.replacement_begin store=\(diagnostics.id)", detail: .info)
        let started = ContinuousClock.now
        do {
            let fresh = try await open(trace: trace)
            guard !Task.isCancelled, connection === quiet, runner != nil else {
                trace.record("connect.replacement_dropped elapsed=\(started.duration(to: .now))", detail: .info)
                await fresh.close()
                return
            }
            trace.record("connect.replacement_ready elapsed=\(started.duration(to: .now))", detail: .info)
            replacement = (fresh, trace)
            await quiet.close()
        } catch {
            trace.record("connect.replacement_failed error=\(Diagnostics.failure(error))", detail: .info)
        }
    }

    /// The last network path seen (status and interfaces), to tell a change from a repeat.
    private var lastPath: String?

    private func networkChanged(to path: String, satisfied: Bool) {
        defer { lastPath = path }
        guard endpoint.needsNetwork else { return }
        switch (satisfied, link) {
        case (false, .offline):
            return
        case (false, .connecting), (false, .connected), (false, .unresponsive), (false, .retrying):
            diagnostics.record("store.offline", detail: .info)
            transition(.pathLost)
            // Whatever was open can't answer now: its requests fail at once instead of waiting for a probe.
            let open = connection
            Task { await open?.close() }
            return
        case (true, .offline):
            diagnostics.record("store.online", detail: .info)
            failures = 0
            transition(.pathRestored)
            endSleep()
            return
        case (true, .connecting), (true, .connected), (true, .unresponsive), (true, .retrying):
            break
        }
        guard let lastPath, lastPath != path else { return }
        wake(.network)
    }

    /// Moves the link on (see `Link.next`). Connected (ready, or answering again after an unresponsive spell), reads
    /// waiting for a connection go, and so do the outbox and the draft saves kept meanwhile.
    private func transition(_ event: Link.Event) {
        let next = link.next(event)
        guard next != link else { return }
        link = next
        switch next {
        case .connected:
            guard let connection else { return }
            let waiters = readyWaiters
            readyWaiters.removeAll()
            for waiter in waiters.values { waiter.resume(returning: connection) }
            deliverOutbox()
        case .offline, .connecting, .unresponsive, .retrying:
            break
        }
    }

    /// Waits until `deadline` (or, without one, until woken), or until `endSleep`.
    private func sleep(until deadline: ContinuousClock.Instant?) async {
        sleepID += 1
        let id = sleepID
        await withCheckedContinuation { continuation in
            sleeper = continuation
            guard let deadline else { return }
            Task { [weak self] in
                try? await Task.sleep(until: deadline)
                guard let self, self.sleepID == id else { return }
                self.endSleep()
            }
        }
    }

    private func endSleep() {
        let waiting = sleeper
        sleeper = nil
        waiting?.resume()
    }

    // MARK: Sessions

    /// Watch and unwatch requests, in the order screens made them. Separate tasks could reach the daemon in any
    /// order: "watch" before an earlier "unwatch" leaves a screen waiting for a snapshot that never comes.
    private var subscriptions: Task<Void, Never>?

    private func enqueue(_ label: String, _ request: @escaping @MainActor (Connection) async throws -> Void) {
        let previous = subscriptions
        let queued = ContinuousClock.now
        let diagnostics = diagnostics
        diagnostics.record("subscription.queued \(label) behind_previous=\(previous != nil)")
        subscriptions = Task { [weak self] in
            await previous?.value
            // No connection: `run` re-watches every watched session when it reconnects.
            guard let self, let connection = self.connection else {
                diagnostics.record("subscription.deferred \(label) reason=no_connection")
                return
            }
            diagnostics.record("subscription.started \(label) waited=\(queued.duration(to: .now))")
            let outcome: String
            do {
                try await request(connection)
                outcome = "ok"
            } catch let error as Connection.RequestError where error.isLost {
                // Redone by the reconnect (`prepare`): not an error to show.
                outcome = "lost"
            } catch {
                self.lastError = String(describing: error)
                outcome = "failed"
            }
            diagnostics.record(
                "subscription.finished \(label) outcome=\(outcome) elapsed=\(queued.duration(to: .now))")
        }
    }

    /// A screen starts showing `session`. Balanced by `unwatch` when it goes away. A kept session shows its model at once
    /// and is caught up from it.
    public func watch(_ session: SessionKey) {
        let count = watchers[session, default: 0]
        watchers[session] = count + 1
        let wasKept = kept.take(session)
        diagnostics.record(
            "watch.requested session=\(session) watchers=\(count + 1) kept=\(wasKept) connected=\(connection != nil)")
        // Already watched by another screen: it shares the model.
        guard count == 0 else { return }
        enqueue("watch session=\(session)") { [weak self] connection in
            // The model as it is when the request goes: a screen may have come and gone since.
            if let model = self?.models[session], model.resumePoint != nil {
                try await connection.resume(model)
            } else {
                try await connection.watch(session)
            }
        }
    }

    /// A screen stops showing `session`; the daemon stops sending it when no screen shows it. Its model is kept, as one
    /// of the last few sessions shown.
    public func unwatch(_ session: SessionKey) {
        guard let count = watchers[session] else { return }
        guard count <= 1 else {
            watchers[session] = count - 1
            return
        }
        watchers[session] = nil
        contexts[session] = nil
        if models[session]?.resumePoint != nil {
            if let dropped = kept.keep(session) { models[dropped] = nil }
        } else {
            models[session] = nil
        }
        enqueue("unwatch session=\(session)") { try await $0.unwatch(session) }
    }

    /// Forgets a session that ended or that the daemon refused, whoever was watching it.
    private func forget(_ session: SessionKey) {
        watchers[session] = nil
        models[session] = nil
        _ = kept.take(session)
        contexts[session] = nil
        readingSpots[session] = nil
        for message in outbox where message.session == session && message.state == .sending {
            unsentWork.update(message: message.id) { $0.state = .failed("the session ended") }
        }
        persist()
    }

    /// A message the user sent that the daemon hasn't confirmed.
    public struct Outgoing: Sendable, Identifiable, Equatable, Codable {
        public enum State: Sendable, Equatable, Codable {
            /// On its way, or waiting for the connection to come back; it's re-sent then.
            case sending
            /// The daemon or pi refused it. `retry` sends it again; `withdraw` takes it back.
            case failed(String)
        }

        /// Also the message's id on the wire: the daemon passes a message to pi once, however often it's sent.
        public let id: String
        public let session: SessionKey
        public let text: String
        public let mode: SendMode
        /// The prompt box's draft: its images go with the message (the host reads them when it sends).
        public let draft: String?
        /// The ids of the images that go with it, from the box's draft: what Delete removes.
        public let images: [String]
        public internal(set) var state: State
        /// Whether a send of it may have been written to a connection: set and kept on the device before the write. A
        /// written message whose reply was lost may have reached pi, so it can't be taken back (`withdraw`).
        public internal(set) var written: Bool

        public init(
            id: String, session: SessionKey, text: String, mode: SendMode, draft: String?, images: [String],
            state: State = .sending, written: Bool = false
        ) {
            self.id = id
            self.session = session
            self.text = text
            self.mode = mode
            self.draft = draft
            self.images = images
            self.state = state
            self.written = written
        }

        /// Whether the user can take it back (`Store.withdraw`): the host can't have it, because no send of it was ever
        /// written, or the host refused it.
        public var withdrawable: Bool {
            switch state {
            case .failed: true
            case .sending: !written
            }
        }
    }

    /// What taking an unsent message back is for.
    public enum Withdrawal: Sendable, Equatable {
        /// It goes back into its box: its images stay in the draft.
        case edit
        /// It's dropped, with its images.
        case delete
    }

    /// The outbox's messages for `session`.
    public func outbox(for session: SessionKey) -> [Outgoing] {
        outbox.filter { $0.session == session }
    }

    /// Sends a message. It waits in the outbox until the daemon confirms it. When the connection drops before the
    /// reply, the message may or may not have reached pi: it's sent again with the same id after reconnecting, and the
    /// daemon passes it on only if it hadn't.
    ///
    /// Sending ends the session's draft, on the host and here: a save of the box's text the host hasn't confirmed yet is
    /// dropped, so it can't bring the sent text back as the draft after a reconnect.
    public func send(
        _ session: SessionKey, text: String, mode: SendMode = .prompt, draft: String? = nil, images: [String] = [],
        at: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
    ) {
        let message = Outgoing(
            id: UUID().uuidString, session: session, text: text, mode: mode, draft: draft, images: images)
        unsentWork.send(message, at: at)
        diagnostics.record(
            "outbox.queued message=\(message.id) session=\(session) mode=\(mode.rawValue)", detail: .info)
        // On the device before it goes: a kill or a crash from here on can't lose it.
        let written = persist()
        Task { [weak self] in
            await written.value
            self?.deliverOutbox()
        }
    }

    /// Sends a failed message again.
    public func retry(_ message: Outgoing.ID) {
        unsentWork.update(message: message) { $0.state = .sending }
        persist()
        deliverOutbox()
    }

    /// Takes an unsent message back, for `purpose`: the message, or nil when it may have reached pi already (a send of
    /// it was written and its reply lost) or is gone. It's sent again then, and the daemon passes it on once. Deleting
    /// removes its images from its draft too, in order (the last one removes a draft without text). The draft's text is
    /// its box's to save: text typed since the send is newer than the message's.
    public func withdraw(_ message: Outgoing.ID, for purpose: Withdrawal) -> Outgoing? {
        guard let withdrawn = unsentWork.withdraw(message: message) else { return nil }
        diagnostics.record("outbox.withdrawn message=\(message) purpose=\(purpose)", detail: .info)
        switch purpose {
        case .edit:
            break
        case .delete:
            if let draft = withdrawn.draft {
                for image in withdrawn.images { detach(image: image, from: draft) { _ in } }
            }
        }
        persist()
        return withdrawn
    }

    /// The task sending the outbox, if one is running.
    private var delivering: Task<Void, Never>?

    /// Delivers the unsent work one entry at a time, oldest first, each after the previous one's reply: the host gets a
    /// box's images before the message that sends them, and a message before the text typed after it. Stops when the
    /// connection drops; it starts again whenever the link is connected (`transition`). Nothing goes before what an
    /// earlier run left is loaded.
    private func deliverOutbox() {
        guard delivering == nil, loading == nil else { return }
        delivering = Task { [weak self] in
            while let self, let connection = self.connection, self.link.isConnected, let entry = self.unsentWork.next {
                let delivered = await self.deliver(entry, over: connection)
                // A connection that dropped meanwhile may already have been replaced: carry on over the new one.
                if !delivered && self.connection === connection { break }
            }
            self?.delivering = nil
        }
    }

    /// What a delivered entry came to.
    private enum Delivery {
        /// The host took it.
        case taken
        /// The host refused it, saying why.
        case refused(String)
        /// The connection lost it: it goes again on the next one.
        case lost(Connection.RequestError)
    }

    /// Text saves waiting their turn in the queue (`saveDraft`), by draft key: told the host's answer.
    @ObservationIgnored private var textWaiters:
        [String: (at: UInt64, continuation: CheckedContinuation<Draft?, Error>)] = [:]

    /// Tells the save waiting for `draft` (the same one, not an older or newer save of its key) how it went.
    private func answerText(_ draft: UnsavedDraft, _ result: Result<Draft?, Error>) {
        guard let waiter = textWaiters[draft.key], waiter.at == draft.at else { return }
        textWaiters[draft.key] = nil
        waiter.continuation.resume(with: result)
    }

    /// The connection ended: saves still waiting their turn won't get it on this one. They stay queued, and the box
    /// hears they were lost.
    private func releaseTextWaiters() {
        let waiting = textWaiters
        textWaiters.removeAll()
        if !waiting.isEmpty { persist(withText: true) }
        for waiter in waiting.values { waiter.continuation.resume(throwing: Connection.RequestError.notSent) }
    }

    /// Sends one entry; false when the connection dropped before the reply.
    private func deliver(_ entry: UnsentEntry, over connection: Connection) async -> Bool {
        let outcome: Delivery
        var kept: Draft?
        do {
            kept = try await send(entry, over: connection)
            outcome = .taken
        } catch let error as Connection.RequestError where error.isLost {
            outcome = .lost(error)
        } catch {
            outcome = .refused(String(describing: error))
            if case .text(let draft) = entry { answerText(draft, .failure(error)) }
        }
        if case .text(let draft) = entry {
            switch outcome {
            case .taken: answerText(draft, .success(kept))
            case .lost(let error): answerText(draft, .failure(error))
            case .refused: break
            }
        }
        switch outcome {
        case .taken:
            unsentWork.answered(entry)
        case .refused(let reason):
            switch entry {
            case .message(let message):
                // It waits, failed, for Retry or Delete.
                unsentWork.update(message: message.id) { $0.state = .failed(reason) }
            case .attach(let image):
                unsentWork.answered(entry)
                images[image.id] = nil
                tell(image.id, .refused(DraftRefusal(message: reason)))
            case .detach(_, let image):
                unsentWork.answered(entry)
                tell("detach:\(image)", .refused(DraftRefusal(message: reason)))
            case .text:
                // The box's next change shows why (a text save) or finds the image already gone (a removal).
                unsentWork.answered(entry)
            }
        case .lost(.notSent):
            // Never written: the host can't have it, and it can still be taken back unless an earlier send went out.
            if case .message(let message) = entry, !message.written {
                unsentWork.update(message: message.id) { $0.written = false }
            }
        case .lost:
            break
        }
        record(entry, outcome)
        // Lost: whatever text is unanswered goes to the device too, while the link still reads connected.
        switch outcome {
        case .taken, .refused: persist()
        case .lost: persist(withText: true)
        }
        switch outcome {
        case .taken, .refused: return true
        case .lost: return false
        }
    }

    /// Sends one entry over `connection`; a text save's reply is the draft as the host keeps it.
    @discardableResult
    private func send(_ entry: UnsentEntry, over connection: Connection) async throws -> Draft? {
        switch entry {
        case .message(let message):
            // Recorded as maybe with pi before it goes, so a kill or a lost reply can't let the user take it back.
            if !message.written {
                unsentWork.update(message: message.id) { $0.written = true }
                await persist().value
            }
            try await connection.sendMessage(
                message.session, text: message.text, mode: message.mode, id: message.id, draft: message.draft)
            return nil
        case .text(let draft):
            return try await connection.saveDraft(
                key: draft.key, target: draft.target, text: draft.text, at: draft.at)
        case .attach(let image):
            guard let data = await writer.image(image.id) ?? images[image.id] else {
                // Its data is gone (a failed write, then a relaunch): nothing to send.
                throw Connection.RequestError.refused("the image's data wasn't kept")
            }
            // Recorded as maybe on the host before it goes, so a removal after a kill tells the host.
            unsentWork.markSent(image: image.id, of: image.draft)
            await persist().value
            let draft = try await connection.attachImage(
                key: image.draft, image: image.id, target: image.target, mimeType: image.mimeType, data: data,
                at: image.at)
            images[image.id] = nil
            tell(image.id, .attached(draft.images))
            return nil
        case .detach(let draft, let image):
            let kept = try await connection.detachImage(key: draft, image: image)
            tell("detach:\(image)", .removed(kept?.images))
            return nil
        }
    }

    private func record(_ entry: UnsentEntry, _ outcome: Delivery) {
        let what: String =
            switch entry {
            case .message(let message): "message=\(message.id)"
            case .attach(let image): "attach image=\(image.id)"
            case .detach(_, let image): "detach image=\(image)"
            case .text(let draft): "text at=\(draft.at)"
            }
        switch outcome {
        case .taken: diagnostics.record("unsent.taken \(what)", detail: .info)
        case .refused: diagnostics.record("unsent.refused \(what)", detail: .info)
        case .lost(let error):
            diagnostics.record("unsent.lost \(what) error=\(Diagnostics.failure(error))", detail: .info)
        }
    }

    public func abort(_ session: SessionKey) async -> Bool {
        await attempt { try await self.require().abort(session) }
    }

    /// Saves the queued message open in `session`'s prompt box as edited (`text`; the box's images, under `draft`, go
    /// with it): it keeps its place and lane. The box's content as it is after (what it had before the edit), or nil when
    /// the request failed (`lastError` says why). Not through the outbox: the edit is this box's, now.
    public func saveEdit(_ session: SessionKey, text: String, draft: String) async -> SentMessage? {
        do {
            return try await require().sendMessage(session, text: text, draft: draft)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// Changes a queued message: nil when the request failed (`lastError` says why). A refusal (the message was sent or
    /// removed meanwhile) is an outcome to show.
    public func changeQueue(_ session: SessionKey, _ change: QueueChange) async -> QueueOutcome? {
        do {
            return try await require().changeQueue(session, change)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    public func answer(_ session: SessionKey, dialog: String, with answer: DialogAnswer) async -> Bool {
        await attempt { try await self.require().answer(session, dialog: dialog, with: answer) }
    }

    public func decide(_ session: SessionKey, question: String, _ decision: Decision) async -> Bool {
        await attempt { try await self.require().decide(session, question: question, decision) }
    }

    /// Turns keep-awake on or off: `keep_awake` in the host's `config.host.toml`, in whichever file of the pair sets it.
    public func setKeepAwake(_ on: Bool) async -> Bool {
        await setSetting(.host, "keep_awake", to: .bool(on))
    }

    /// Changes one of the host's settings (see `Request.settingsSet`).
    /// Sets a client setting where this device takes it from: the device section in effect here for `key`, or every
    /// device (`default`) when no section applies yet. The one rule for every client setting a screen changes.
    @discardableResult
    public func setClientSetting(_ key: String, to value: JSON) async -> Bool {
        await setSetting(.client, key, to: value, target: .section(sectionInEffect(for: key)))
    }

    /// The device section `key`'s value comes from on this device, or `default` when none does.
    public func sectionInEffect(for key: String) -> DeviceSection {
        switch daemon?.setting(.client, key)?.location {
        case .devices(_, let section): section ?? .default
        case .file, nil: .default
        }
    }

    public func setSetting(
        _ scope: SettingScope, _ key: String, to value: JSON, target: SettingTarget = .file(local: nil)
    ) async -> Bool {
        do {
            let state = try await require().setSetting(scope, key, to: value, target: target)
            daemon = state
            ClientPreferences().cache(state)
            settingsProblem = nil
            return true
        } catch {
            lastError = String(describing: error)
            settingsProblem = SettingsProblem(key: key, message: String(describing: error))
            return false
        }
    }

    /// The last change to a setting the host refused, and why, for Settings to show until the next change succeeds or
    /// the user dismisses it.
    public var settingsProblem: SettingsProblem?

    /// Changes bindings in the client file's keymap block for `context` and `device` (see `Request.keyboardEdit`).
    public func editKeyboard(
        context: KeymapContext, device: BlockDevice?, newBlock: Bool = false, changes: [KeymapChange]
    ) async -> Bool {
        do {
            let state = try await require().editKeyboard(
                context: Array(context.path.dropFirst()), device: device, newBlock: newBlock, changes: changes)
            daemon = state
            ClientPreferences().cache(state)
            return true
        } catch {
            lastError = String(describing: error)
            return false
        }
    }

    /// Switches host logging until the policy expires or the daemon restarts.
    public func setHostLogging(_ policy: LoggingPolicy) async -> Bool {
        do {
            daemon = try await require().setLogging(policy)
            return true
        } catch {
            lastError = String(describing: error)
            return false
        }
    }

    public func stopSession(_ session: SessionKey) async -> Bool {
        await attempt { try await self.require().stop(session) }
    }

    /// The secrets the live sessions' fnox proxies use. Throws when the request failed.
    public func credentials() async throws -> CredentialListing {
        try await read { try await $0.credentials() }
    }

    /// Clears `secrets` from fnox's daemon and restarts the sessions that use them. Throws when the daemon refused.
    public func refreshCredentials(_ secrets: CredentialSecrets, wait: Bool) async throws -> CredentialReply {
        try await require().refreshCredentials(secrets, wait: wait)
    }

    /// Cancels the refresh that waits. False when it failed (`lastError` says why).
    public func cancelCredentialRefresh() async -> Bool {
        await attempt { try await self.require().cancelCredentialRefresh() }
    }

    /// A project chosen for a new session: the repository's trust question, or what the flow does next; nil when the
    /// request failed (`lastError` says why).
    public func openProject(_ project: String) async -> ProjectOpen? {
        do {
            return try await require().openProject(project)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// Saves a prompt box's text under `key` (empty deletes it). The draft as the host keeps it, or nil; throws when the
    /// request failed.
    ///
    /// A save the connection loses (`notSent` or `unconfirmed`) is kept and sent again after reconnecting, with its
    /// `at`, so the host's newer-save-wins rule settles it; a newer save of the same key replaces it. The host settles
    /// a repeat of one it already has.
    public func saveDraft(key: String, target: DraftTarget, text: String, at: UInt64) async throws -> Draft? {
        let draft = UnsavedDraft(key: key, target: target, text: text, at: at)
        unsentWork.save(draft)
        // Not connected: kept, and sent once the link is.
        guard let connection, link.isConnected, loading == nil else {
            persist(withText: true)
            deliverOutbox()
            throw Connection.RequestError.notSent
        }
        // A message to its session made before it is still on its way: sending ends the session's draft on the host, so
        // this save waits its turn, in order, and hears the host's answer when it comes. Any other save goes at once.
        guard !unsentWork.waitsForMessage(draft) else {
            return try await withCheckedThrowingContinuation { continuation in
                textWaiters.removeValue(forKey: key)?.continuation.resume(throwing: Connection.RequestError.notSent)
                textWaiters[key] = (at, continuation)
                deliverOutbox()
            }
        }
        // Unanswered after `overdue`: written, whatever the link says yet.
        let overdue = connector.liveness.overdue
        let watch = Task { [weak self] in
            try? await Task.sleep(for: overdue)
            guard !Task.isCancelled, let self, self.unsavedDrafts.contains(draft) else { return }
            self.persist(withText: true)
        }
        defer { watch.cancel() }
        do {
            let kept = try await connection.saveDraft(key: key, target: target, text: text, at: at)
            unsentWork.answered(.text(draft))
            persist()
            return kept
        } catch let error as Connection.RequestError where error.isLost {
            persist(withText: true)
            throw error
        } catch {
            unsentWork.answered(.text(draft))
            persist()
            throw error
        }
    }

    // MARK: Images

    /// What became of an image added to or removed from a box.
    public enum ImageOutcome: Sendable, Equatable {
        /// The host has it now: the draft's images as the host keeps them.
        case attached([DraftImage])
        /// The host doesn't have it any more: the draft's images, or nil when the draft is gone.
        case removed([DraftImage]?)
        /// The host refused it (a type, a limit).
        case refused(DraftRefusal)
    }

    /// The boxes waiting to hear what became of their images, by image id: told once the host answers.
    @ObservationIgnored private var imageWatchers: [String: @MainActor (ImageOutcome) -> Void] = [:]
    /// Images' data until it's on the device (`UnsentWriter.storeImage`), so an upload never waits for the write.
    @ObservationIgnored private var images: [String: Data] = [:]

    /// Adds an image to its box: kept on the device, then uploaded in order (before a message sent from the box after
    /// it). `outcome` hears when the host has it, or refused it.
    public func attach(_ image: UnsentImage, data: Data, outcome: @escaping @MainActor (ImageOutcome) -> Void) {
        images[image.id] = data
        imageWatchers[image.id] = outcome
        unsentWork.attach(image)
        diagnostics.record("unsent.attach image=\(image.id) bytes=\(data.count)", detail: .info)
        let writer = writer
        Task { [weak self] in
            // The data before its entry, so a kept entry always has its image.
            do { try await writer.storeImage(image.id, data: data) } catch {
                self?.diagnostics.record("unsent.image_write_failed code=\((error as NSError).code)", detail: .info)
            }
            await self?.persist().value
            self?.deliverOutbox()
        }
    }

    /// Removes an image from its box. One that never left the device just goes; one the host may have (its upload went
    /// out, or the host listed it) is removed there in order. `outcome` hears when the host answers, if it must.
    public func detach(image: String, from draft: String, outcome: @escaping @MainActor (ImageOutcome) -> Void) {
        switch unsentWork.remove(image: image, from: draft) {
        case .local:
            imageWatchers[image] = nil
            images[image] = nil
            let writer = writer
            Task { await writer.discardImage(image) }
        case .queued:
            imageWatchers["detach:\(image)"] = outcome
            deliverOutbox()
        }
        persist()
    }

    /// The images still waiting for `draft`'s box, from this run or an earlier one.
    public func waitingImages(of draft: String) -> [UnsentImage] {
        unsentWork.images(of: draft)
    }

    /// A waiting image's data: in memory, or kept on the device.
    public func waitingImage(_ id: String) async -> Data? {
        if let data = images[id] { return data }
        return await writer.image(id)
    }

    /// A box opened after its image was attached (an earlier run's) hears what becomes of it too.
    public func watch(image id: String, outcome: @escaping @MainActor (ImageOutcome) -> Void) {
        imageWatchers[id] = outcome
    }

    private func tell(_ key: String, _ outcome: ImageOutcome) {
        imageWatchers.removeValue(forKey: key)?(outcome)
    }

    /// One image of a draft, with its data.
    public func draftImage(key: String, image: String) async throws -> ImageData {
        try await read { try await $0.draftImage(key: key, image: image) }
    }

    /// Changes where a new session's draft runs, or sandbox or host. False when it failed (`lastError` says why).
    public func retargetDraft(key: String, target: DraftTarget) async -> Bool {
        await attempt { try await self.require().retargetDraft(key: key, target: target) }
    }

    /// Creates the session a saved new-session draft is for: its outcome (a session, or the repository's trust question
    /// first), or nil when it failed (`lastError` says why).
    public func createSession(draft: String) async -> CreateOutcome? {
        do {
            return try await require().create(draft: draft)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// Runs a failed session's steps again; `approve` is the commit whose protected-file changes the user approved.
    public func retry(_ session: SessionKey, approve: String? = nil) async -> Bool {
        await attempt { try await self.require().retry(session, approve: approve) }
    }

    public func resume(_ session: SessionKey) async -> Bool {
        await attempt { try await self.require().resume(session) }
    }

    /// Resumes a project's pi session file no record has: the key of the session it becomes, or nil (`lastError` says
    /// why).
    public func resume(project: String, file: String) async -> SessionKey? {
        do {
            return try await require().resume(project: project, file: file).key
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// Discards a draft or a failed first run; cancels a failed resume.
    public func discardSession(_ session: SessionKey) async -> Bool {
        await attempt { try await self.require().discard(session) }
    }

    public func rename(_ session: SessionKey, title: String) async -> Bool {
        await attempt { try await self.require().rename(session, title: title) }
    }

    /// The models a session can use, and what it starts with. Throws when the host can't list them.
    public func models(for target: ModelsFor) async throws -> ModelList {
        try await read { try await $0.models(for: target) }
    }

    /// A failed first run's model and thinking level, for its retry.
    public func choose(_ session: SessionKey, _ choice: ModelChoice) async -> Bool {
        await attempt { try await self.require().choose(session, choice) }
    }

    /// The model a live session answers with from its next turn.
    public func setModel(_ session: SessionKey, _ model: ModelRef) async -> Bool {
        await attempt { try await self.require().setModel(session, model) }
    }

    /// The thinking level a live session uses from its next turn.
    public func setThinking(_ session: SessionKey, _ level: ThinkingLevel) async -> Bool {
        await attempt { try await self.require().setThinking(session, level) }
    }

    /// Deletes a session for good, with pi's file: confirm with the user first.
    public func deleteSession(_ session: SessionKey) async -> Bool {
        await attempt { try await self.require().delete(session) }
    }

    /// Deletes a project's pi session file no record has: confirm with the user first.
    public func deleteSessionFile(project: String, file: String) async -> Bool {
        await attempt { try await self.require().delete(project: project, file: file) }
    }

    /// What deleting the worker at `path` would do, for the confirmation.
    public func workerDeleteCheck(_ path: String) async throws -> WorkerDeleteCheck {
        try await read { try await $0.workerDeleteCheck(path) }
    }

    /// Deletes a worker the user confirmed: its outcome, or nil when the request failed (`lastError` says why).
    public func deleteWorker(_ check: WorkerDeleteCheck, deleteSessions: Bool) async -> WorkerDeleteOutcome? {
        do {
            return try await require().deleteWorker(check, deleteSessions: deleteSessions)
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// Favorites and recent projects. Throws when the daemon refuses or isn't connected.
    public func projectsList() async throws -> Projects {
        try await read { try await $0.projects() }
    }

    /// Adds `project` to the host's favorites (`favorites` in its host file) or removes it; the projects after.
    public func setFavorite(_ project: String, _ favorite: Bool) async throws -> Projects {
        try await require().setFavorite(project, favorite)
    }

    /// A project's workers, for the new-session sheet.
    public func projectWorkers(_ project: String) async throws -> [ProjectWorker] {
        try await read { try await $0.projectWorkers(project) }
    }

    /// A page of a project's stopped sessions, older than `before` when given.
    public func projectHistory(_ project: String, before: UInt64? = nil) async throws -> ProjectHistory {
        try await read { try await $0.projectHistory(project, before: before) }
    }

    /// One list (a tab) of a project's tracker issues, or why it has none.
    public func trackerIssues(_ project: String, list: TrackerList) async throws -> TrackerListing {
        try await read { try await $0.trackerIssues(workspace: project, list: list) }
    }

    /// The project's tracker issues `query` finds.
    public func searchTracker(_ project: String, query: String) async throws -> TrackerListing {
        try await read { try await $0.searchTracker(workspace: project, query: query) }
    }

    /// Records the user's answer to the trust question, for the grants it showed. False when it failed (`lastError`
    /// says why: for example, the grants changed since, so the question must be asked again).
    public func decideTrust(workspace: String, _ decision: TrustDecision, grants: [String]) async -> Bool {
        await attempt { try await self.require().decideTrust(workspace: workspace, decision, grants: grants) }
    }

    /// Every project under the daemon's workspace roots, in their folders. Throws when the daemon refuses (for example,
    /// no roots configured) or isn't connected; the error describes why.
    public func workspaceTree() async throws -> WorkspaceTree {
        try await read { try await $0.workspaceTree() }
    }

    /// Loads the page of older items before the watched model's first. The model with the page comes after, as every
    /// change does: `models` may not have it yet when this returns.
    public func loadEarlier(_ session: SessionKey) async -> EarlierLoad {
        do {
            let page = try await read { try await $0.loadEarlier(session) }
            guard let page else { return .loaded(more: false) }
            return .loaded(more: page.hasMore)
        } catch {
            lastError = String(describing: error)
            return .failed
        }
    }

    public func toolOutput(_ session: SessionKey, callID: String) async -> JSON? {
        do {
            return try await read { try await $0.toolOutput(session, callID: callID) }
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// One image's data. Screens keep what they fetched (see PitonUI's ImageLibrary).
    public func image(_ session: SessionKey, id: ImageID) async -> ImageData? {
        do {
            return try await read { try await $0.image(session, id: id) }
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// Code highlighted by the core, kept by content: ask once per finished block (a streaming block stays plain until
    /// it's closed). Throws when the connection is down; the caller shows the code plain.
    public func highlight(language: String?, code: String) async throws -> HighlightedCode {
        try await highlights.highlight(language: language, code: code)
    }

    /// The highlighted code kept for `code`, if any: what a view shows before it asks.
    public func cachedHighlight(language: String?, code: String) async -> HighlightedCode? {
        await highlights.cached(language: language, code: code)
    }

    /// A pending file review's highlighted diff, kept per dialog: a dialog's content never changes while it's pending.
    public func fileReview(_ session: SessionKey, dialog: String) async throws -> FileDiff {
        let key = ReviewKey(session: session, dialog: dialog)
        if let kept = reviews[key] { return kept }
        let diff = try await read { try await $0.fileReview(session, dialog: dialog) }
        // Answered dialogs leave the state; keep only the reviews still pending.
        let pending = Set(
            models.flatMap { key, model in model.state?.dialogs.map { ReviewKey(session: key, dialog: $0.id) } ?? [] })
        reviews = reviews.filter { pending.contains($0.key) }
        reviews[key] = diff
        return diff
    }

    /// An `edit` or `write` call's highlighted diff. Not kept here: the view that shows it keeps it, and the core keeps
    /// what it highlighted.
    public func toolDiff(_ session: SessionKey, callID: String) async throws -> FileDiff {
        try await read { try await $0.toolDiff(session, callID: callID) }
    }

    // MARK: Connection

    /// The connection, when the link is connected; a request made otherwise was never sent.
    private func require() throws -> Connection {
        guard let connection, link.isConnected else { throw Connection.RequestError.notSent }
        return connection
    }

    /// A read: sent once more on the next connection when the first is lost with its connection, waiting up to
    /// `readWait` for one.
    ///
    /// What a request lost with its connection becomes is decided where the store makes it ("Lost replies" in
    /// docs/design.md): reads go through `read`; changes through `require`, failing `notSent` or `unconfirmed`; text
    /// saves through `saveDraft`, kept and sent again; messages through the outbox, sent again by id. Watches are
    /// redone by every reconnect (`prepare`).
    private func read<T: Sendable>(_ body: @escaping (Connection) async throws -> T) async throws -> T {
        do {
            return try await body(try await ready())
        } catch let error as Connection.RequestError where error.isLost {
            diagnostics.record("read.retry after=\(Diagnostics.failure(error))")
            return try await body(try await ready())
        }
    }

    /// The connection once the link is connected, waiting up to `readWait`; throws `notSent` when it isn't by then. A
    /// connection that just ended counts as gone even before `run` has seen it end, so a read lost with it waits for the
    /// next one instead of going out on it again.
    private func ready() async throws -> Connection {
        if let connection, link.isConnected, await connection.isOpen { return connection }
        guard runner != nil else { throw Connection.RequestError.notSent }
        let id = UUID()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.readWait)
            guard !Task.isCancelled else { return }
            self?.readyWaiters.removeValue(forKey: id)?.resume(returning: nil)
        }
        defer { timeout.cancel() }
        let connection = await withCheckedContinuation { continuation in readyWaiters[id] = continuation }
        guard let connection else { throw Connection.RequestError.notSent }
        return connection
    }

    @discardableResult
    private func attempt(_ body: () async throws -> Void) async -> Bool {
        do {
            try await body()
            return true
        } catch {
            lastError = String(describing: error)
            return false
        }
    }

    /// Opens a connection: the transport, then the hello.
    private func open(trace: Diagnostics) async throws -> Connection {
        try await Connection(
            transport: try await connector.open(trace.id), client: client, device: device, diagnosticID: trace.id,
            liveness: connector.liveness)
    }

    /// The delay before attempt `failures + 1`: 0.5 s doubling to 15 s, each ±20 % so many clients don't retry in step.
    nonisolated static func retryDelay(failures: Int, jitter: Double = Double.random(in: -0.2...0.2)) -> Duration {
        let base = min(15.0, 0.5 * pow(2.0, Double(max(failures - 1, 0))))
        return .milliseconds(Int64(base * (1 + jitter) * 1000))
    }

    private func run() async {
        while !Task.isCancelled {
            switch link {
            case .offline:
                // No network: nothing to try until it's back (`networkChanged` ends the wait).
                await sleep(until: nil)
                continue
            case .connecting, .connected, .unresponsive, .retrying:
                break
            }
            transition(.connecting(attempt: failures + 1))
            let started = ContinuousClock.now
            let connection: Connection
            let trace: Diagnostics
            do {
                if let ready = replacement {
                    replacement = nil
                    (connection, trace) = ready
                    trace.record("connect.adopted_replacement", detail: .info)
                } else {
                    trace = Diagnostics()
                    let kind =
                        switch endpoint {
                        case .local: "local"
                        case .remote: "remote"
                        }
                    trace.record(
                        "connect.begin store=\(diagnostics.id) attempt=\(failures + 1) transport=\(kind)",
                        detail: .info)
                    connection = try await open(trace: trace)
                    trace.record("connect.transport_ready elapsed=\(started.duration(to: .now))")
                }
                self.connection = connection
                try await prepare(connection, trace: trace, started: started)
            } catch {
                Diagnostics().record(
                    "connect.failed elapsed=\(started.duration(to: .now)) error=\(Diagnostics.failure(error)) cancelled=\(Task.isCancelled)",
                    detail: .info)
                self.connection = nil
                if Task.isCancelled { return }
                failures += 1
                await retry(after: String(describing: error))
                continue
            }
            failures = 0
            // Connected: messages whose reply the drop lost (or sent while disconnected), then draft saves, go again.
            transition(.ready)
            for await event in connection.events {
                apply(event)
            }
            trace.record(
                "connect.ended elapsed=\(started.duration(to: .now)) cancelled=\(Task.isCancelled)", detail: .info)
            if self.connection === connection { self.connection = nil }
            // Saves waiting their turn are kept, and go on the next connection: their boxes hear they were lost. The link
            // still reads connected until `retry`, so the text is written explicitly.
            releaseTextWaiters()
            persist(withText: true)
            if Task.isCancelled { return }
            // A replacement ready to take over is adopted at once.
            if replacement != nil { continue }
            failures = 1
            await retry(after: "connection lost")
        }
    }

    /// Subscribes to the session list and resumes what was watched before the drop (a catch-up, or a snapshot). A
    /// session that ended meanwhile (for example the daemon restarted) is refused: forget it, don't fail the
    /// connection. The link is connected only after this.
    private func prepare(_ connection: Connection, trace: Diagnostics, started: ContinuousClock.Instant) async throws {
        trace.record("connect.subscribing")
        try await connection.subscribeSessions()
        trace.record("connect.subscribed elapsed=\(started.duration(to: .now))", detail: .info)
        for key in Array(watched) {
            do {
                if let model = models[key], model.resumePoint != nil {
                    trace.record("watch.resume session=\(key) seq=\(model.seq)")
                    try await connection.resume(model)
                } else {
                    trace.record("watch.snapshot session=\(key)")
                    try await connection.watch(key)
                }
            } catch Connection.RequestError.refused {
                trace.record("watch.refused session=\(key)")
                forget(key)
            }
        }
        trace.record("connect.ready elapsed=\(started.duration(to: .now))", detail: .info)
    }

    /// Waits before the next attempt, unless woken (`wake`, the network coming back).
    private func retry(after error: String) async {
        let delay = Self.retryDelay(failures: failures)
        let at = ContinuousClock.now + delay
        transition(.ended(error: error, attempt: failures, at: at))
        diagnostics.record("connect.retry_scheduled delay=\(delay)")
        await sleep(until: at)
    }

    private func apply(_ event: Connection.Event) {
        switch event {
        case .sessions(let list):
            sessions = list.sessions.sorted(by: Self.order)
            drafts = list.drafts
            sessionGroups = list.groups
            // A watched or kept session that isn't live any more (stopped, gone) has no view to follow: the screen
            // shows its state instead, and watches again when it's live, from a snapshot (its pi's view is new).
            let live = Set(list.sessions.filter { $0.live != nil }.map(\.key))
            for key in Array(watched) + kept.sessions where !live.contains(key) {
                forget(key)
            }
        case .session(let model):
            guard watchers[model.session] != nil else { return }
            if models[model.session] == nil {
                diagnostics.record(
                    "watch.model_shown session=\(model.session) seq=\(model.seq) items=\(model.items.count)")
            }
            models[model.session] = model
        case .daemon(let state):
            daemon = state
            // The host's shared client preferences, for starting offline.
            ClientPreferences().cache(state)
            #if os(macOS)
                // The Mac app's own file capture follows the host policy.
                AppLogging.shared.follow(state.logging.policy)
            #endif
        case .resyncing:
            break
        case .context(let line):
            guard watchers[line.session] != nil else { return }
            contexts[line.session] = line.context
        case .unresponsive:
            transition(.unresponsive)
            // Not known to be live: text the host hasn't answered goes to the device.
            persist(withText: true)
        case .responsive:
            transition(.responsive)
        }
    }

    /// Newest first by creation, whatever the state, so a session never moves as it works, waits, or stops. Session
    /// keys increase with creation time (the daemon seeds them from the clock and counts up), so the key is the order.
    nonisolated static func order(_ a: SessionEntry, _ b: SessionEntry) -> Bool {
        a.key > b.key
    }

    /// The session picker's rows (⌘T): the live sessions needing input, the drafts of sessions not created yet, then the
    /// working and the idle live sessions; within each group, the latest activity first (a live session's last
    /// status change, a draft's last edit). Sessions on their way out (stopping) or not running (creating, failed,
    /// stopped) aren't offered: the sidebar has them.
    public var switchable: [Switchable] {
        Self.switchable(sessions, drafts: drafts)
    }

    nonisolated static func switchable(_ sessions: [SessionEntry], drafts: [Draft]) -> [Switchable] {
        let live = sessions.compactMap { session -> Switchable? in
            guard let live = session.live else { return nil }
            switch live.status {
            case .needsInput, .working, .idle: return .session(session, live)
            case .stopping: return nil
            }
        }
        let drafted = drafts.compactMap { draft -> Switchable? in
            switch draft.target {
            case .newSession(let session): .draft(draft, project: session.project)
            case .session: nil
            }
        }
        return (live + drafted).sorted { a, b in
            a.group != b.group ? a.group < b.group : (a.activeAt, a.id) > (b.activeAt, b.id)
        }
    }

    /// The sidebar's order, which never follows state: projects by name; in each, the project's own checkout first,
    /// then new workers, then its workers by name; within each, sessions in `order`.
    public var projects: [ProjectGroup] {
        Self.group(sessions, drafts: drafts, groups: sessionGroups)
    }

    nonisolated static func group(
        _ sessions: [SessionEntry], drafts: [Draft] = [], groups sessionGroups: [SessionGroup] = []
    ) -> [ProjectGroup] {
        let byProject = Dictionary(grouping: sessions, by: \.project)
        var draftsByProject: [String: [Draft]] = [:]
        for draft in drafts {
            if case .newSession(let session) = draft.target {
                draftsByProject[session.project, default: []].append(draft)
            }
        }
        let paths = Set(byProject.keys).union(draftsByProject.keys)
        let groups = paths.map { path in
            let byCheckout = Dictionary(grouping: byProject[path] ?? [], by: \.checkout)
            let checkouts = byCheckout.map { checkout, sessions in
                ProjectGroup.CheckoutGroup(checkout: checkout, sessions: sessions.sorted(by: order))
            }
            .sorted { a, b in a.checkout.order < b.checkout.order }
            // Tuples compare left to right: the kind, then the name.
            return ProjectGroup(
                path: path, checkouts: checkouts, drafts: draftsByProject[path] ?? [],
                rows: ProjectRow.rows(checkouts.flatMap(\.sessions), groups: sessionGroups))
        }
        return groups.sorted { a, b in
            switch a.name.localizedStandardCompare(b.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            // Two checkouts of the same name: by path.
            case .orderedSame: a.path < b.path
            }
        }
    }
}

/// The sessions no longer watched whose models the store keeps, at most `limit`, most recently unwatched last: a session
/// switched back to shows at once. Watching one takes it out; keeping one more drops the oldest.
struct KeptSessions: Sendable, Equatable {
    let limit: Int
    private(set) var sessions: [SessionKey] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// Keeps `session` as the most recent; the session dropped to make room, if any.
    mutating func keep(_ session: SessionKey) -> SessionKey? {
        sessions.removeAll { $0 == session }
        sessions.append(session)
        guard sessions.count > limit else { return nil }
        return sessions.removeFirst()
    }

    /// Takes `session` out (it's watched again, or gone): whether it was kept.
    mutating func take(_ session: SessionKey) -> Bool {
        guard let index = sessions.firstIndex(of: session) else { return false }
        sessions.remove(at: index)
        return true
    }
}

extension Checkout {
    /// The source checkout first, then new workers, then workers by name.
    var order: (Int, String) {
        switch self {
        case .source: (0, "")
        case .newWorker: (1, "")
        case .worker(let name): (2, name)
        }
    }
}

/// A row of the session picker (⌘T): a live session, or a draft of a session not created yet.
public enum Switchable: Sendable, Hashable, Identifiable {
    case session(SessionEntry, LiveSession)
    case draft(Draft, project: String)

    public var id: String {
        switch self {
        case .session(let session, _): "session:\(session.key)"
        case .draft(let draft, _): "draft:\(draft.key)"
        }
    }

    public var project: String {
        switch self {
        case .session(let session, _): session.project
        case .draft(_, let project): project
        }
    }

    /// Its group in the picker: needing input, drafts (waiting on the user to send them), working, then idle.
    var group: Int {
        switch self {
        case .session(_, let live):
            switch live.status {
            case .needsInput: 0
            case .working: 2
            case .idle: 3
            case .stopping: 4
            }
        case .draft: 1
        }
    }

    /// Its last activity, in Unix milliseconds: a live session's last status change, a draft's last edit.
    var activeAt: UInt64 {
        switch self {
        case .session(_, let live): live.activeAt
        case .draft(let draft, _): draft.updatedAt
        }
    }
}

/// A project's sessions: in its own checkout, in workers being created, and in each of its workers.
public struct ProjectGroup: Sendable, Hashable, Identifiable {
    public struct CheckoutGroup: Sendable, Hashable, Identifiable {
        public let checkout: Checkout
        public let sessions: [SessionEntry]
        public var id: Checkout { checkout }
    }

    /// The project's checkout path.
    public let path: String
    public let checkouts: [CheckoutGroup]
    /// Its sessions not created yet, newest first.
    public let drafts: [Draft]
    /// Its sessions as the list draws them: in the checkouts' order, a group's sessions together where its first one
    /// would be.
    public let rows: [ProjectRow]

    public init(path: String, checkouts: [CheckoutGroup], drafts: [Draft], rows: [ProjectRow]? = nil) {
        self.path = path
        self.checkouts = checkouts
        self.drafts = drafts
        self.rows = rows ?? checkouts.flatMap(\.sessions).map(ProjectRow.session)
    }

    public var id: String { path }
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public var sessionCount: Int { checkouts.reduce(0) { $0 + $1.sessions.count } + drafts.count }

    /// Its sessions waiting on the user, by why: its header's badges, since the order doesn't show them.
    public var waiting: Waiting {
        checkouts.flatMap(\.sessions).reduce(into: Waiting()) { counts, session in
            switch session.waitReason {
            case .needsInput?: counts.needsInput += 1
            case .failed?: counts.failed += 1
            case nil: break
            }
        }
    }

    /// How many of a project's sessions wait on the user, per reason.
    public struct Waiting: Sendable, Hashable {
        public var needsInput = 0
        public var failed = 0
    }
}

/// Why a session waits on the user.
public enum WaitReason: Sendable, Hashable {
    /// Its agent asks something.
    case needsInput
    /// A run failed.
    case failed
}

/// A row of a project's list: a session, or a group of sessions under their parent.
public enum ProjectRow: Sendable, Hashable, Identifiable {
    case session(SessionEntry)
    case group(GroupedSessions)

    public var id: String {
        switch self {
        case .session(let session): "session:\(session.key)"
        case .group(let group): "group:\(group.parent.id)"
        }
    }

    /// Its sessions, top to bottom: a group's own session first, then its children's, nested groups' included.
    public var sessions: [SessionEntry] {
        switch self {
        case .session(let session): [session]
        case .group(let group): group.sessions
        }
    }

    /// `sessions` (in the list's order) with each daemon group gathered where its first session is. Membership and
    /// nesting are the daemon's; a group none of whose sessions is here is left out.
    static func rows(_ sessions: [SessionEntry], groups: [SessionGroup]) -> [ProjectRow] {
        let byKey = Dictionary(uniqueKeysWithValues: sessions.map { ($0.key, $0) })
        let groupOf: [SessionKey: SessionGroup] = groups.reduce(into: [:]) { index, group in
            for key in group.keys { index[key] = group }
        }
        var placed = Set<String>()
        return sessions.compactMap { session in
            guard let group = groupOf[session.key] else { return .session(session) }
            guard placed.insert(group.parent.id).inserted else { return nil }
            return GroupedSessions(group, sessions: byKey).map(ProjectRow.group)
        }
    }
}

/// A parent's sessions as the list draws them: its own session on top, then what it holds, a nested parent Task's group
/// included.
public struct GroupedSessions: Sendable, Hashable {
    public let parent: SessionGroup.Parent
    /// The parent's own session: the group's top card; nil draws a header with the parent's reference and title.
    public let session: SessionEntry?
    public let children: [Child]

    public indirect enum Child: Sendable, Hashable, Identifiable {
        case session(SessionEntry)
        case group(GroupedSessions)

        public var id: String {
            switch self {
            case .session(let session): "session:\(session.key)"
            case .group(let group): "group:\(group.parent.id)"
            }
        }
    }

    public init(parent: SessionGroup.Parent, session: SessionEntry?, children: [Child]) {
        self.parent = parent
        self.session = session
        self.children = children
    }

    /// The daemon's group with its sessions; sessions the list doesn't have are skipped, and a group left with none is
    /// nil.
    init?(_ group: SessionGroup, sessions byKey: [SessionKey: SessionEntry]) {
        let children = group.children.compactMap { child -> Child? in
            switch child {
            case .session(let key): byKey[key].map(Child.session)
            case .group(let nested): GroupedSessions(nested, sessions: byKey).map(Child.group)
            }
        }
        let own = group.session.flatMap { byKey[$0] }
        guard own != nil || !children.isEmpty else { return nil }
        self.init(parent: group.parent, session: own, children: children)
    }

    /// Every session, top to bottom.
    public var sessions: [SessionEntry] {
        (session.map { [$0] } ?? [])
            + children.flatMap { child -> [SessionEntry] in
                switch child {
                case .session(let session): [session]
                case .group(let group): group.sessions
                }
            }
    }

    /// The group with only the sessions `shown` keeps; nil when none is left.
    public func filtered(_ shown: (SessionEntry) -> Bool) -> GroupedSessions? {
        let children = self.children.compactMap { child -> Child? in
            switch child {
            case .session(let session): shown(session) ? child : nil
            case .group(let group): group.filtered(shown).map(Child.group)
            }
        }
        let own = session.flatMap { shown($0) ? $0 : nil }
        guard own != nil || !children.isEmpty else { return nil }
        return GroupedSessions(parent: parent, session: own, children: children)
    }
}

extension SessionEntry {
    /// Why it waits on the user, or nil when it doesn't.
    public var waitReason: WaitReason? {
        switch state {
        case .live(let live):
            switch live.status {
            case .needsInput: .needsInput
            case .idle, .working, .stopping: nil
            }
        case .failed: .failed
        case .creating, .stopped: nil
        }
    }
}
