import Foundation

/// A `view` connection to the daemon: request/reply, the session list, and watched sessions.
///
/// One `Connection` is one transport. When it drops, `events` finishes; make a new connection and re-watch each
/// session with `resume(_:)` and the model it had, which gets a catch-up or a fresh snapshot.
public actor Connection {
    public enum Event: Sendable, Hashable {
        /// The session list and new-session drafts (after `subscribeSessions`, then on every change).
        case sessions(SessionList)
        /// Daemon-wide state (after `subscribeSessions`, then on every change).
        case daemon(DaemonState)
        /// A watched session's model changed.
        case session(SessionModel)
        /// A watched session's stream had a gap or an unknown item; it's being re-watched for a snapshot.
        case resyncing(SessionKey)
        /// What a watched session's widgets show changed.
        case context(ContextLine)
        /// A probe is out on a silent connection and hasn't answered within `Liveness.unresponsiveAfter`.
        case unresponsive
        /// The daemon was heard again after `unresponsive`.
        case responsive
    }

    public enum RequestError: Error, Equatable, CustomStringConvertible {
        /// The daemon refused the request.
        case refused(String)
        /// The connection was gone before the request was written: the daemon never got it.
        case notSent
        /// The request was written, and the connection died before its reply: the daemon may or may not have applied it.
        case unconfirmed
        case badReply(String)

        public var description: String {
            switch self {
            case .refused(let message): message
            case .notSent: "not applied: the connection to Piton dropped"
            case .unconfirmed: "the connection to Piton dropped before it confirmed this"
            case .badReply(let detail): "unexpected reply: \(detail)"
            }
        }

        /// Whether the connection was lost: the request may go again on the next one.
        public var isLost: Bool {
            switch self {
            case .notSent, .unconfirmed: true
            case .refused, .badReply: false
            }
        }
    }

    private let transport: any Transport
    private let diagnostics: Diagnostics
    private var nextID = 0
    private var waiting: [RequestID: CheckedContinuation<JSON, Error>] = [:]
    /// When each waiting request was made, for the reply's latency in diagnostics.
    private var sentAt: [RequestID: ContinuousClock.Instant] = [:]
    /// The requests written to the transport and still waiting: one lost with the connection is `unconfirmed`, one not
    /// written yet is `notSent`.
    private var written: Set<RequestID> = []
    /// When each waiting request was written, for `Liveness.overdue`.
    private var writtenAt: [RequestID: ContinuousClock.Instant] = [:]
    private let liveness: Liveness
    /// When the daemon was last heard: a line, or transfer progress.
    private var heard = ContinuousClock.now
    /// Until when a large write holds the probe back: a message goes out whole, and a probe waits behind it, whether or
    /// not the transport reports bytes moving while it's written.
    private var writingUntil: ContinuousClock.Instant?
    /// Until when a request whose reply may be large (an image) holds the probe back, for a transport that never
    /// reports bytes moving.
    private var replyUntil: ContinuousClock.Instant?
    private var lastTraffic = Traffic()
    /// Whether the transport has reported bytes moving: then the reply's own progress keeps it alive, and the reply's
    /// flat hold doesn't apply.
    private var trafficReported = false
    /// Whether the last probe is out unanswered past `Liveness.unresponsiveAfter` (`Event.unresponsive` was sent).
    private var silent = false
    private var models: [SessionKey: SessionModel] = [:]
    private var limits: [SessionKey: Int] = [:]
    private var finished = false
    private let continuation: AsyncStream<Event>.Continuation
    public nonisolated let events: AsyncStream<Event>
    /// Requests in the order they were made, written by one task: separate writes could reach the daemon in any order,
    /// and two messages to pi would then arrive swapped.
    private let outgoing: AsyncStream<(id: RequestID, line: Data)>.Continuation

    /// Opens a connection over `transport` and sends the hello. `client` names this client in the daemon's log; `device`
    /// decides which client settings the host sends it.
    public init(
        transport: any Transport, client: String, device: ClientDevice, diagnosticID: String = UUID().uuidString,
        liveness: Liveness = Liveness()
    ) async throws {
        self.transport = transport
        self.liveness = liveness
        diagnostics = Diagnostics(id: diagnosticID)
        let (events, continuation) = AsyncStream<Event>.makeStream()
        self.events = events
        self.continuation = continuation
        let (lines, outgoing) = AsyncStream<(id: RequestID, line: Data)>.makeStream()
        self.outgoing = outgoing
        diagnostics.record("rpc.hello_sending")
        try await transport.send(JSONEncoder().encode(viewHello(client: client, device: device)))
        diagnostics.record("rpc.hello_sent")
        Task { await self.readLoop() }
        Task { await self.writeLoop(lines) }
        Task { await self.livenessLoop() }
    }

    /// Checks that the daemon still answers within `Liveness.answer`, reporting `unresponsive` when it takes longer than
    /// `Liveness.unresponsiveAfter`; a dead connection is closed and `events` finishes.
    public func probe(reason: String) async -> Bool {
        await probeQuietly(reason: reason)
    }

    /// Whether the connection is still open.
    public var isOpen: Bool { !finished }

    // MARK: Liveness

    /// The daemon answered: whatever was silent isn't.
    private func hear() {
        heard = .now
        if silent {
            silent = false
            diagnostics.record("liveness.responsive", detail: .info)
            continuation.yield(.responsive)
        }
    }

    /// Probes when the connection goes quiet or a reply is overdue (`Liveness`), and closes it when the probe isn't
    /// answered. Ends with the connection.
    private func livenessLoop() async {
        while !finished {
            let traffic = await transport.traffic()
            if traffic != lastTraffic {
                lastTraffic = traffic
                heard = .now
            }
            // Where the transport reports bytes moving, a large reply shows its own progress as it arrives: its flat hold
            // applies only to a transport whose counts never move, so it never delays noticing a connection that died
            // just after a large request (the phone, 2026-12-11 11:18:57). A write's hold always applies: whether the
            // counts move during one message's write isn't known.
            let reported = traffic.sent > 0 || traffic.received > 0
            if reported && !trafficReported {
                trafficReported = true
                diagnostics.record("liveness.traffic_reported", detail: .info)
            }
            let holds = [writingUntil, trafficReported ? nil : replyUntil].compactMap { $0 }
            let oldest = writtenAt.values.min()
            let check = liveness.next(now: .now, heard: heard, waitingSince: oldest, busyUntil: holds.max())
            switch check {
            case .wait(let until):
                // Short sleeps, so a transfer's progress and new requests are noticed.
                let step = min(ContinuousClock.now.duration(to: until), .milliseconds(500))
                try? await Task.sleep(for: max(step, .milliseconds(10)))
            case .probe:
                await probeQuietly(reason: oldest.map { $0 >= heard ? "overdue" : "idle" } ?? "idle")
            }
        }
    }

    /// One probe: reports `unresponsive` when it takes longer than `unresponsiveAfter`, and the transport closes itself
    /// when it fails.
    @discardableResult
    private func probeQuietly(reason: String) async -> Bool {
        let flag = Task { [liveness] in
            try? await Task.sleep(for: liveness.unresponsiveAfter)
            guard !Task.isCancelled else { return }
            self.markSilent()
        }
        let alive = await transport.probe(within: liveness.answer, reason: reason)
        flag.cancel()
        if alive {
            hear()
        } else {
            diagnostics.record("liveness.dead reason=\(reason)", detail: .info)
        }
        return alive
    }

    private func markSilent() {
        guard !finished, !silent else { return }
        silent = true
        diagnostics.record("liveness.unresponsive", detail: .info)
        continuation.yield(.unresponsive)
    }

    /// What holds the probe back.
    private enum Hold { case writing, reply }

    /// Holds the probe back while a large transfer takes its time.
    private func holdProbe(for duration: Duration, _ hold: Hold) {
        let until = ContinuousClock.now + duration
        switch hold {
        case .writing: writingUntil = max(writingUntil ?? until, until)
        case .reply: replyUntil = max(replyUntil ?? until, until)
        }
    }

    public func close() async {
        diagnostics.record("rpc.close_requested pending_requests=\(waiting.count)")
        await transport.close()
    }

    // MARK: Requests

    /// Sends `request` and waits for its reply's data.
    @discardableResult
    public func send(_ request: Request) async throws -> JSON {
        guard !finished else { throw RequestError.notSent }
        if request.hasLargeReply { holdProbe(for: liveness.largeReply, .reply) }
        nextID += 1
        let id = "c\(nextID)"
        let json = request.json(id: id)
        let line = try JSONEncoder().encode(json)
        let started = ContinuousClock.now
        // Only the request type: other fields can carry message text or paths.
        let type = json["type"]?.string ?? "unknown"
        diagnostics.record("rpc.request id=\(id) type=\(type)")
        return try await withCheckedThrowingContinuation { continuation in
            waiting[.string(id)] = continuation
            sentAt[.string(id)] = started
            outgoing.yield((.string(id), line))
        }
    }

    private func writeLoop(_ lines: AsyncStream<(id: RequestID, line: Data)>) async {
        for await (id, line) in lines {
            // Marked written before it goes: a drop while it's being written may leave it applied.
            if waiting[id] != nil {
                written.insert(id)
                writtenAt[id] = .now
            }
            // A large message goes out whole, and a probe waits behind it.
            holdProbe(for: liveness.allowance(forWriting: line.count), .writing)
            do {
                try await transport.send(line)
                diagnostics.record("rpc.written id=\(Self.name(id))")
            } catch {
                diagnostics.record("rpc.write_failed request=\(Self.name(id)) error=\(Diagnostics.failure(error))")
                fail(id, with: RequestError.notSent)
            }
        }
    }

    public func sessions() async throws -> [SessionEntry] {
        try await sessionList().sessions
    }

    public func sessionList() async throws -> SessionList {
        try decode(try await send(.sessionsList), as: SessionList.self)
    }

    public func subscribeSessions() async throws {
        try await send(.sessionsSubscribe)
    }

    /// Changes one setting (see `Request.settingsSet`); returns the new state.
    @discardableResult
    public func setSetting(
        _ scope: SettingScope, _ key: String, to value: JSON, target: SettingTarget = .file(local: nil)
    ) async throws -> DaemonState {
        try decode(
            try await send(.settingsSet(scope: scope, key: key, value: value, target: target))["state"],
            as: DaemonState.self)
    }

    /// Changes bindings in the client file's keymap block for `context` and `device`; returns the new state.
    @discardableResult
    public func editKeyboard(
        context: [KeymapContext], device: BlockDevice?, newBlock: Bool, changes: [KeymapChange]
    ) async throws -> DaemonState {
        try decode(
            try await send(.keyboardEdit(context: context, device: device, newBlock: newBlock, changes: changes))[
                "state"],
            as: DaemonState.self)
    }

    /// Switches host logging until the policy expires or the daemon restarts; returns the new state.
    @discardableResult
    public func setLogging(_ policy: LoggingPolicy) async throws -> DaemonState {
        try decode(try await send(.daemonLogging(policy))["state"], as: DaemonState.self)
    }

    /// Every project under the daemon's workspace roots, in their folders.
    public func workspaceTree() async throws -> WorkspaceTree {
        try decode(try await send(.workspacesTree), as: WorkspaceTree.self)
    }

    /// One list (a creation route tab) of `workspace`'s tracker's open items that no worker is for yet, or why it offers
    /// none.
    public func trackerIssues(workspace: String, list: TrackerList) async throws -> TrackerListing {
        try decode(try await send(.trackerIssues(workspace: workspace, list: list)), as: TrackerListing.self)
    }

    /// The open items of `workspace`'s tracker that `query` finds: the item a reference (`#12`, `ENG-12`) names, or a
    /// text search.
    public func searchTracker(workspace: String, query: String) async throws -> TrackerListing {
        try decode(try await send(.trackerSearch(workspace: workspace, query: query)), as: TrackerListing.self)
    }

    /// A project chosen for a new session: the repository's trust question first, or what the flow does next.
    public func openProject(_ project: String) async throws -> ProjectOpen {
        try decode(try await send(.projectOpen(project: project)), as: ProjectOpen.self)
    }

    /// Saves a prompt box's text under `key`: creates, saves, or (empty) deletes the draft. The draft as the host keeps
    /// it: this one, a newer one from another device, or nil (deleted).
    public func saveDraft(key: String, target: DraftTarget, text: String, at: UInt64) async throws -> Draft? {
        let reply = try await send(.draftSave(key: key, target: target, text: text, at: at))
        guard let draft = reply["draft"] else { return nil }
        return try decode(draft, as: Draft.self)
    }

    /// Adds image `image` to a draft (creating it for `target` when needed): the draft as kept. Sent again with the same
    /// id, it adds nothing.
    public func attachImage(
        key: String, image: String, target: DraftTarget, mimeType: String, data: Data, at: UInt64
    ) async throws -> Draft {
        let reply = try await send(
            .draftAttach(key: key, image: image, target: target, mimeType: mimeType, data: data, at: at))
        return try decode(reply["draft"], as: Draft.self)
    }

    /// Removes one image from a draft: the draft as kept, or nil when it's gone (nothing left in it).
    public func detachImage(key: String, image: String) async throws -> Draft? {
        let reply = try await send(.draftDetach(key: key, image: image))
        guard let draft = reply["draft"] else { return nil }
        return try decode(draft, as: Draft.self)
    }

    /// One image of a draft, with its data.
    public func draftImage(key: String, image: String) async throws -> ImageData {
        try decode(try await send(.draftImage(key: key, image: image)), as: ImageData.self)
    }

    /// Changes what a new session's draft is for.
    public func retargetDraft(key: String, target: DraftTarget) async throws {
        try await send(.draftRetarget(key: key, target: target))
    }

    /// Creates a session from a saved new-session draft, or says the repository needs the user's trust first.
    public func create(draft: String) async throws -> CreateOutcome {
        let reply = try await send(.sessionCreate(draft: draft))
        if let needed = reply["trust_needed"] {
            return .trustNeeded(try decode(needed, as: TrustNeeded.self))
        }
        return .created(try decode(reply["session"], as: SessionEntry.self))
    }

    /// Creates a host session in `project` and sends `prompt` at once: what tests that need a running pi use. The title
    /// comes from an item so the title model isn't needed.
    public func start(project: String, mode: LaunchMode = .host, title: String = "test", prompt: String) async throws
        -> CreateOutcome
    {
        let key = UUID().uuidString
        let item = SessionItem(id: "linear:issue:test-\(key)", reference: nil, title: title)
        let target = NewSession(project: project, checkout: .source, mode: mode, item: item).target
        _ = try await saveDraft(key: key, target: target, text: prompt, at: UInt64(Date().timeIntervalSince1970 * 1000))
        return try await create(draft: key)
    }

    public func retry(_ session: SessionKey, approve: String? = nil) async throws {
        try await send(.sessionRetry(session, approve: approve))
    }

    public func resume(_ session: SessionKey) async throws {
        try await send(.sessionResume(session))
    }

    /// Resumes a project's pi session file that no record has; returns the session it becomes.
    public func resume(project: String, file: String) async throws -> SessionEntry {
        try decode(try await send(.sessionResumeFile(project: project, file: file))["session"], as: SessionEntry.self)
    }

    public func discard(_ session: SessionKey) async throws {
        try await send(.sessionDiscard(session))
    }

    public func rename(_ session: SessionKey, title: String) async throws {
        try await send(.sessionRename(session, title: title))
    }

    /// The models a session can use, and what it starts with. Before a session runs, the host lists them where its
    /// sessions run: the first list in a project takes a few seconds.
    public func models(for target: ModelsFor) async throws -> ModelList {
        try decode(try await send(.modelsList(target)), as: ModelList.self)
    }

    public func choose(_ session: SessionKey, _ choice: ModelChoice) async throws {
        try await send(.sessionChoose(session, choice))
    }

    public func setModel(_ session: SessionKey, _ model: ModelRef) async throws {
        try await send(.sessionSetModel(session, model))
    }

    public func setThinking(_ session: SessionKey, _ level: ThinkingLevel) async throws {
        try await send(.sessionSetThinking(session, level))
    }

    public func delete(_ session: SessionKey) async throws {
        try await send(.sessionDelete(session))
    }

    public func delete(project: String, file: String) async throws {
        try await send(.sessionDeleteFile(project: project, file: file))
    }

    public func workerDeleteCheck(_ path: String) async throws -> WorkerDeleteCheck {
        try decode(try await send(.workerDeleteCheck(path: path)), as: WorkerDeleteCheck.self)
    }

    /// Deletes a worker the user confirmed from `check`. A protected-files question on the source's update isn't asked
    /// here: the daemon reports it as a refusal to show.
    public func deleteWorker(_ check: WorkerDeleteCheck, deleteSessions: Bool) async throws -> WorkerDeleteOutcome {
        let reply = try await send(
            .workerDelete(path: check.worker.path, seen: check.seen, deleteSessions: deleteSessions))
        guard let refused = reply["refused"] else { return .deleted(warning: reply["warning"]?.string) }
        if refused["kind"]?.string == "changed" { return .changed }
        return .refused(reply["message"]?.string ?? refused["kind"]?.string ?? "refused")
    }

    public func projects() async throws -> Projects {
        try decode(try await send(.projectsList), as: Projects.self)
    }

    /// Adds `project` to the host's favorites or removes it; the projects as they are after.
    public func setFavorite(_ project: String, _ favorite: Bool) async throws -> Projects {
        try decode(try await send(.projectFavorite(project: project, favorite: favorite)), as: Projects.self)
    }

    public func projectWorkers(_ project: String) async throws -> [ProjectWorker] {
        try decode(try await send(.projectWorkers(project: project))["workers"], as: [ProjectWorker].self)
    }

    /// A page of `project`'s stopped sessions, older than `before` (the last page's oldest `updatedAt`) when given.
    public func projectHistory(_ project: String, before: UInt64? = nil, limit: Int? = nil) async throws
        -> ProjectHistory
    {
        try decode(
            try await send(.projectSessions(project: project, before: before, limit: limit)), as: ProjectHistory.self)
    }

    /// Records the user's answer for the grants they were shown; refused when the grants changed since.
    public func decideTrust(workspace: String, _ decision: TrustDecision, grants: [String]) async throws {
        try await send(.trustDecide(workspace: workspace, decision: decision, grants: grants))
    }

    /// Watches a session from a snapshot.
    public func watch(_ session: SessionKey, limit: Int? = nil) async throws {
        limits[session] = limit
        models[session] = SessionModel(session: session)
        try await send(.sessionWatch(session, from: nil, limit: limit))
    }

    /// Watches a session with a model kept from earlier (another connection, or an earlier watch): the daemon catches
    /// it up in one line, or sends a snapshot when it can't.
    public func resume(_ model: SessionModel, limit: Int? = nil) async throws {
        limits[model.session] = limit
        models[model.session] = model
        try await send(.sessionWatch(model.session, from: model.resumePoint, limit: limit))
    }

    public func unwatch(_ session: SessionKey) async throws {
        models[session] = nil
        try await send(.sessionUnwatch(session))
    }

    public func model(_ session: SessionKey) -> SessionModel? {
        models[session]
    }

    /// Loads older items into the watched model, and returns the page; the model with it comes as an event, as every
    /// change does. Nil when the model has no items to load before.
    public func loadEarlier(_ session: SessionKey, limit: Int? = nil) async throws -> ConversationHistory? {
        guard let first = models[session]?.items.first else { return nil }
        let page = try decode(
            try await send(.conversationHistory(session, before: first.id, limit: limit)), as: ConversationHistory.self)
        models[session]?.prepend(page)
        if let model = models[session] { continuation.yield(.session(model)) }
        return page
    }

    public func toolOutput(_ session: SessionKey, callID: String) async throws -> JSON {
        try await send(.sessionToolOutput(session, callID: callID))
    }

    public func image(_ session: SessionKey, id: ImageID) async throws -> ImageData {
        try decode(try await send(.sessionImage(session, image: id)), as: ImageData.self)
    }

    public func fileReview(_ session: SessionKey, dialog: String) async throws -> FileDiff {
        try decode(try await send(.sessionFileReview(session, dialog: dialog)), as: FileDiff.self)
    }

    public func toolDiff(_ session: SessionKey, callID: String) async throws -> FileDiff {
        try decode(try await send(.sessionToolDiff(session, callID: callID)), as: FileDiff.self)
    }

    public func highlight(language: String?, code: String) async throws -> HighlightedCode {
        try decode(try await send(.codeHighlight(language: language, code: code)), as: HighlightedCode.self)
    }

    /// Sends a message. Repeating it with the same `id` (after a lost reply) reaches pi only once.
    @discardableResult
    public func sendMessage(
        _ session: SessionKey, text: String, mode: SendMode = .prompt, id: String = UUID().uuidString,
        draft: String? = nil
    ) async throws -> SentMessage {
        let reply = try await send(.sessionSend(session, messageID: id, text: text, mode: mode, draft: draft))
        guard reply["disposition"]?.string == "edited" else { return .delivered }
        let box = reply["draft"]
        return .edited(box: box == nil || box == .null ? nil : try decode(box, as: Draft.self))
    }

    public func abort(_ session: SessionKey) async throws {
        try await send(.sessionAbort(session))
    }

    /// Changes a queued message. A refusal (it was sent or removed meanwhile) is an outcome, not an error.
    public func changeQueue(_ session: SessionKey, _ change: QueueChange) async throws -> QueueOutcome {
        let reply = try await send(.queue(session, change))
        if let refused = reply["refused"] {
            let code = QueueRefusal(rawValue: refused["code"]?.string ?? "") ?? .other
            return .refused(code, message: reply["message"]?.string ?? "refused")
        }
        guard let draft = reply["draft"] else { return .done }
        return .box(draft == .null ? nil : try decode(draft, as: Draft.self))
    }

    public func answer(_ session: SessionKey, dialog: String, with answer: DialogAnswer) async throws {
        try await send(.sessionAnswer(session, requestID: dialog, answer: answer))
    }

    public func decide(_ session: SessionKey, question: String, _ decision: Decision) async throws {
        try await send(.sessionDecide(session, question: question, decision: decision))
    }

    public func stop(_ session: SessionKey) async throws {
        try await send(.sessionStop(session))
    }

    public func credentials() async throws -> CredentialListing {
        try decode(try await send(.credentialsList), as: CredentialListing.self)
    }

    public func refreshCredentials(_ secrets: CredentialSecrets, wait: Bool) async throws -> CredentialReply {
        try decode(try await send(.credentialsRefresh(secrets, wait: wait)), as: CredentialReply.self)
    }

    public func cancelCredentialRefresh() async throws {
        try await send(.credentialsCancel)
    }

    // MARK: Incoming

    private func readLoop() async {
        let decoder = JSONDecoder()
        do {
            for try await line in transport.lines {
                let incoming: Incoming
                do {
                    incoming = try decoder.decode(Incoming.self, from: line)
                } catch {
                    // Where it failed, never the error's text: that can include daemon-provided content.
                    diagnostics.record(
                        "rpc.decode_failed bytes=\(line.count) \(Diagnostics.decoding(error, line: line))")
                    // A line this client can't read (newer daemon): fail loudly in debug builds, skip otherwise.
                    assertionFailure("undecodable line from piton: \(error)")
                    continue
                }
                handle(incoming)
            }
        } catch {
            diagnostics.record("rpc.read_failed error=\(Diagnostics.failure(error))")
        }
        diagnostics.record("rpc.stream_ended pending_requests=\(waiting.count)")
        finish()
    }

    private func handle(_ incoming: Incoming) {
        hear()
        switch incoming {
        case .reply(.ok(let id, let data)):
            recordReply(id, ok: true)
            settle(id)
            waiting.removeValue(forKey: id)?.resume(returning: data)
        case .reply(.failed(let id, let error)):
            recordReply(id, ok: false)
            settle(id)
            waiting.removeValue(forKey: id)?.resume(throwing: RequestError.refused(error))
        case .sessions(let list):
            continuation.yield(.sessions(list))
        case .daemon(let state):
            continuation.yield(.daemon(state))
        case .snapshot(let snapshot):
            diagnostics.record(
                "watch.snapshot_received session=\(snapshot.session) seq=\(snapshot.seq) items=\(snapshot.items.count)")
            guard var model = models[snapshot.session] else { return }
            do {
                try model.apply(snapshot)
                models[snapshot.session] = model
                continuation.yield(.session(model))
            } catch {
                resync(snapshot.session)
            }
        case .catchUp(let catchUp):
            diagnostics.record(
                "watch.catch_up_received session=\(catchUp.session) seq=\(catchUp.seq) items=\(catchUp.items.count)")
            guard var model = models[catchUp.session] else { return }
            do {
                try model.apply(catchUp)
                models[catchUp.session] = model
                // One update for the whole catch-up: the conversation redraws once.
                continuation.yield(.session(model))
            } catch {
                resync(catchUp.session)
            }
        case .context(let line):
            guard models[line.session] != nil else { return }
            continuation.yield(.context(line))
        case .change(let line):
            guard var model = models[line.session] else { return }
            // Before its first snapshot (or after a reset) a model takes nothing but the snapshot.
            guard model.resumePoint != nil else { return }
            do {
                try model.apply(line)
                models[line.session] = model
                continuation.yield(.session(model))
            } catch {
                resync(line.session)
            }
        }
    }

    /// A gap or an unknown item: drop the model and ask for a fresh snapshot.
    private func resync(_ session: SessionKey) {
        diagnostics.record("watch.resync session=\(session) seq=\(models[session]?.seq ?? 0)")
        models[session] = SessionModel(session: session)
        continuation.yield(.resyncing(session))
        let limit = limits[session] ?? nil
        Task { try? await self.send(.sessionWatch(session, from: nil, limit: limit)) }
    }

    private func recordReply(_ id: RequestID, ok: Bool) {
        let elapsed = sentAt.removeValue(forKey: id).map { "\($0.duration(to: .now))" } ?? "unknown"
        diagnostics.record("rpc.reply id=\(Self.name(id)) ok=\(ok) elapsed=\(elapsed)")
    }

    private static func name(_ id: RequestID) -> String {
        switch id {
        case .string(let s): s
        case .number(let n): String(n)
        }
    }

    private func settle(_ id: RequestID) {
        written.remove(id)
        writtenAt[id] = nil
    }

    private func fail(_ id: RequestID, with error: Error) {
        sentAt[id] = nil
        settle(id)
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func finish() {
        finished = true
        for (id, continuation) in waiting {
            continuation.resume(throwing: written.contains(id) ? RequestError.unconfirmed : RequestError.notSent)
        }
        waiting.removeAll()
        sentAt.removeAll()
        written.removeAll()
        writtenAt.removeAll()
        continuation.finish()
        outgoing.finish()
    }

    private func decode<T: Decodable>(_ value: JSON?, as type: T.Type) throws -> T {
        guard let value else { throw RequestError.badReply("missing data for \(T.self)") }
        do {
            return try value.decode(type)
        } catch {
            throw RequestError.badReply("\(T.self): \(error)")
        }
    }
}
