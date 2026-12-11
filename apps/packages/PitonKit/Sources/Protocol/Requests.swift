import Foundation

// Requests on a `view` connection, and the hello that opens one.
// Mirrored from the daemon: see `Protocol.swift`.

/// A request on a `view` connection (without its id).
public enum Request: Sendable, Hashable {
    case sessionsList
    case sessionsSubscribe
    case daemonState
    /// Changes one setting of `scope`; `value: .null` returns it to the default (for a client setting, removes the
    /// section). `target` is a file for host and project settings, a device section for client ones.
    case settingsSet(scope: SettingScope, key: String, value: JSON, target: SettingTarget)
    /// Changes bindings in the client file's block for `context` and `device` (the last with exactly those and no
    /// `override`, or a new one; with `newBlock`, always a new one at the end).
    case keyboardEdit(context: [KeymapContext], device: BlockDevice?, newBlock: Bool, changes: [KeymapChange])
    /// Switches host logging until the policy expires or the daemon restarts.
    case daemonLogging(LoggingPolicy)
    /// Every project under the daemon's roots, in their folders.
    case workspacesTree
    /// One list of the workspace's tracker's open items that no worker is for yet, for a creation route tab.
    case trackerIssues(workspace: String, list: TrackerList)
    /// The open items of the workspace's tracker that `query` finds: the item a reference names, or a text search.
    case trackerSearch(workspace: String, query: String)
    /// Favorites and recent projects.
    case projectsList
    /// Adds a project to the host's favorites, or removes it: replies with the projects as they are now.
    case projectFavorite(project: String, favorite: Bool)
    /// A project's workers.
    case projectWorkers(project: String)
    /// A page of a project's stopped sessions.
    case projectSessions(project: String, before: UInt64?, limit: Int?)
    /// A project chosen for a new session: its trust question first, else what the flow does next.
    case projectOpen(project: String)
    /// Saves a prompt box's text under its draft id: creates, saves, or (empty) deletes the draft. `at` is when it was
    /// typed (Unix ms).
    case draftSave(key: String, target: DraftTarget, text: String, at: UInt64)
    /// Changes what a new session's draft is for.
    case draftRetarget(key: String, target: DraftTarget)
    /// Adds an image to a draft as `image` (this client's id for it), creating the draft for `target` when needed. Sent
    /// again with the same id, it adds nothing.
    case draftAttach(key: String, image: String, target: DraftTarget, mimeType: String, data: Data, at: UInt64)
    /// Removes one image from a draft.
    case draftDetach(key: String, image: String)
    /// One image of a draft, with its data.
    case draftImage(key: String, image: String)
    /// Creates a session from a saved new-session draft.
    case sessionCreate(draft: String)
    /// Runs a failed session's steps again; `approve` answers a new worker's protected-files question.
    case sessionRetry(SessionKey, approve: String?)
    /// Resumes a stopped session.
    case sessionResume(SessionKey)
    /// Resumes a project's pi session file that no record has.
    case sessionResumeFile(project: String, file: String)
    /// Discards a draft or a failed first run; cancels a failed resume.
    case sessionDiscard(SessionKey)
    case sessionRename(SessionKey, title: String)
    /// The models a session can use, and what it starts with.
    case modelsList(ModelsFor)
    /// A failed first run's model and thinking level: its retry launches with them.
    case sessionChoose(SessionKey, ModelChoice)
    /// The model a live session's pi answers with from its next turn.
    case sessionSetModel(SessionKey, ModelRef)
    /// The thinking level a live session's pi uses from its next turn.
    case sessionSetThinking(SessionKey, ThinkingLevel)
    /// Deletes a session for good: its record and pi's file.
    case sessionDelete(SessionKey)
    /// Deletes a project's pi session file that no record has.
    case sessionDeleteFile(project: String, file: String)
    /// What deleting a worker would do.
    case workerDeleteCheck(path: String)
    /// Deletes a worker the user confirmed, with the check's `seen`.
    case workerDelete(path: String, seen: JSON, deleteSessions: Bool)
    /// The user's answer to a create that came back `trustNeeded`, for the grants they were shown.
    case trustDecide(workspace: String, decision: TrustDecision, grants: [String])
    case sessionStop(SessionKey)
    /// Watches a session: a snapshot, or with `from` (a copy of its view) a catch-up.
    case sessionWatch(SessionKey, from: ResumePoint?, limit: Int?)
    case sessionUnwatch(SessionKey)
    case conversationHistory(SessionKey, before: ItemID, limit: Int?)
    case sessionToolOutput(SessionKey, callID: String)
    /// One image's data, by the id in its reference block.
    case sessionImage(SessionKey, image: ImageID)
    /// A pending file review's diff, highlighted, by the dialog's id.
    case sessionFileReview(SessionKey, dialog: String)
    /// An `edit` or `write` call's diff, highlighted, by its call id.
    case sessionToolDiff(SessionKey, callID: String)
    /// `code` highlighted as `language` (a fence's name); plain without one the core knows.
    case codeHighlight(language: String?, code: String)
    /// `messageID` is this client's id for the message: the daemon passes a message to pi once however often it's sent
    /// with the same id, so a send whose reply was lost can be repeated safely.
    /// A message; `draft` is the prompt box's draft, whose images go with it.
    case sessionSend(SessionKey, messageID: String, text: String, mode: SendMode, draft: String?)
    case sessionAbort(SessionKey)
    /// A change to a queued message (the state's `queue`).
    case queue(SessionKey, QueueChange)
    case sessionAnswer(SessionKey, requestID: String, answer: DialogAnswer)
    case sessionDecide(SessionKey, question: String, decision: Decision)
    /// The secrets the live sessions' fnox proxies use.
    case credentialsList
    /// Clears `secrets` from fnox's daemon and restarts the sessions that use them; `wait` once the user agreed to wait
    /// for busy ones.
    case credentialsRefresh(CredentialSecrets, wait: Bool)
    /// Cancels the refresh that waits.
    case credentialsCancel

    /// Whether the reply can be large (an image's data): such a reply holds the connection's probe back while it
    /// arrives (`Liveness.largeReply`).
    var hasLargeReply: Bool {
        switch self {
        case .sessionImage, .draftImage: true
        case .sessionsList, .sessionsSubscribe, .daemonState, .settingsSet, .keyboardEdit, .daemonLogging,
            .workspacesTree, .trackerIssues, .trackerSearch, .projectsList, .projectFavorite, .projectWorkers,
            .projectSessions, .projectOpen, .draftSave, .draftRetarget, .draftAttach, .draftDetach, .sessionCreate,
            .sessionRetry, .sessionResume, .sessionResumeFile, .sessionDiscard, .sessionRename, .modelsList,
            .sessionChoose, .sessionSetModel, .sessionSetThinking, .sessionDelete, .sessionDeleteFile,
            .workerDeleteCheck,
            .workerDelete, .trustDecide, .sessionStop, .sessionWatch, .sessionUnwatch, .conversationHistory,
            .sessionToolOutput, .sessionFileReview, .sessionToolDiff, .codeHighlight, .sessionSend, .sessionAbort,
            .queue,
            .sessionAnswer, .sessionDecide, .credentialsList, .credentialsRefresh, .credentialsCancel:
            false
        }
    }

    /// The request as a JSON object with `id`.
    public func json(id: String) -> JSON {
        var fields: [String: JSON] = ["id": .string(id)]
        func session(_ key: SessionKey) { fields["session"] = .integer(Int64(key)) }
        switch self {
        case .sessionsList:
            fields["type"] = .string("sessions.list")
        case .daemonState:
            fields["type"] = .string("daemon.state")
        case .settingsSet(let scope, let key, let value, let target):
            fields["type"] = .string("settings.set")
            fields["scope"] = .string(scope.rawValue)
            fields["key"] = .string(key)
            fields["value"] = value
            switch target {
            case .file(let local): if let local { fields["local"] = .bool(local) }
            case .section(let section): fields["section"] = .string(section.rawValue)
            }
        case .keyboardEdit(let context, let device, let newBlock, let changes):
            fields["type"] = .string("keyboard.edit")
            fields["context"] = .array(context.map { .string($0.rawValue) })
            if let device { fields["device"] = .string(device.rawValue) }
            if newBlock { fields["new_block"] = .bool(true) }
            fields["changes"] = .array(
                changes.map { change in
                    func json(_ action: KeyAction) -> JSON {
                        switch action {
                        case .action(let action): .string(action.rawValue)
                        case .off: .bool(false)
                        }
                    }
                    let binding: JSON =
                        switch change.value {
                        case .some(.every(let action)): json(action)
                        case .some(.perKind(let kinds)):
                            .object(Dictionary(uniqueKeysWithValues: kinds.map { ($0.key.rawValue, json($0.value)) }))
                        case nil: .null
                        }
                    return .object(["sequence": .string(change.sequence.description), "binding": binding])
                })
        case .daemonLogging(let policy):
            fields["type"] = .string("daemon.logging")
            // Encoding a plain Codable enum can't fail.
            fields["policy"] = try! JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(policy))
        case .sessionsSubscribe:
            fields["type"] = .string("sessions.subscribe")
        case .workspacesTree:
            fields["type"] = .string("workspaces.tree")
        case .trackerIssues(let workspace, let list):
            fields["type"] = .string("tracker.issues")
            fields["workspace"] = .string(workspace)
            fields["list"] = .string(list.rawValue)
        case .trackerSearch(let workspace, let query):
            fields["type"] = .string("tracker.search")
            fields["workspace"] = .string(workspace)
            fields["query"] = .string(query)
        case .projectsList:
            fields["type"] = .string("projects.list")
        case .projectFavorite(let project, let favorite):
            fields["type"] = .string("project.favorite")
            fields["project"] = .string(project)
            fields["favorite"] = .bool(favorite)
        case .projectWorkers(let project):
            fields["type"] = .string("project.workers")
            fields["project"] = .string(project)
        case .projectSessions(let project, let before, let limit):
            fields["type"] = .string("project.sessions")
            fields["project"] = .string(project)
            if let before { fields["before"] = .integer(Int64(before)) }
            if let limit { fields["limit"] = .integer(Int64(limit)) }
        case .projectOpen(let project):
            fields["type"] = .string("project.open")
            fields["project"] = .string(project)
        case .draftSave(let key, let target, let text, let at):
            fields["type"] = .string("draft.save")
            fields["draft"] = .string(key)
            fields["target"] = target.json
            fields["text"] = .string(text)
            fields["at"] = .integer(Int64(at))
        case .draftAttach(let key, let image, let target, let mimeType, let data, let at):
            fields["type"] = .string("draft.attach")
            fields["draft"] = .string(key)
            fields["image"] = .string(image)
            fields["target"] = target.json
            fields["mime_type"] = .string(mimeType)
            fields["data"] = .string(data.base64EncodedString())
            fields["at"] = .integer(Int64(at))
        case .draftDetach(let key, let image):
            fields["type"] = .string("draft.detach")
            fields["draft"] = .string(key)
            fields["image"] = .string(image)
        case .draftImage(let key, let image):
            fields["type"] = .string("draft.image")
            fields["draft"] = .string(key)
            fields["image"] = .string(image)
        case .draftRetarget(let key, let target):
            fields["type"] = .string("draft.retarget")
            fields["draft"] = .string(key)
            fields["target"] = target.json
        case .sessionCreate(let draft):
            fields["type"] = .string("session.create")
            fields["draft"] = .string(draft)
        case .sessionRetry(let key, let approve):
            fields["type"] = .string("session.retry")
            session(key)
            if let approve { fields["approve"] = .string(approve) }
        case .sessionResume(let key):
            fields["type"] = .string("session.resume")
            session(key)
        case .sessionResumeFile(let project, let file):
            fields["type"] = .string("session.resume")
            fields["project"] = .string(project)
            fields["file"] = .string(file)
        case .sessionDiscard(let key):
            fields["type"] = .string("session.discard")
            session(key)
        case .sessionRename(let key, let title):
            fields["type"] = .string("session.rename")
            session(key)
            fields["title"] = .string(title)
        case .modelsList(let target):
            fields["type"] = .string("models.list")
            switch target {
            case .session(let key): session(key)
            case .target(let target): fields["target"] = target.json
            }
        case .sessionChoose(let key, let choice):
            fields["type"] = .string("session.choose")
            session(key)
            if case .object(let chosen) = choice.json {
                for (name, value) in chosen { fields[name] = value }
            }
        case .sessionSetModel(let key, let model):
            fields["type"] = .string("session.set_model")
            session(key)
            fields["model"] = .object(["provider": .string(model.provider), "id": .string(model.id)])
        case .sessionSetThinking(let key, let level):
            fields["type"] = .string("session.set_thinking")
            session(key)
            fields["level"] = .string(level.rawValue)
        case .sessionDelete(let key):
            fields["type"] = .string("session.delete")
            session(key)
        case .sessionDeleteFile(let project, let file):
            fields["type"] = .string("session.delete")
            fields["project"] = .string(project)
            fields["file"] = .string(file)
        case .workerDeleteCheck(let path):
            fields["type"] = .string("worker.delete_check")
            fields["path"] = .string(path)
        case .workerDelete(let path, let seen, let deleteSessions):
            fields["type"] = .string("worker.delete")
            fields["path"] = .string(path)
            fields["seen"] = seen
            fields["delete_sessions"] = .bool(deleteSessions)
        case .trustDecide(let workspace, let decision, let grants):
            fields["type"] = .string("trust.decide")
            fields["workspace"] = .string(workspace)
            fields["decision"] = .string(decision.rawValue)
            fields["grants"] = .array(grants.map { .string($0) })
        case .sessionStop(let key):
            fields["type"] = .string("session.stop")
            session(key)
        case .sessionWatch(let key, let from, let limit):
            fields["type"] = .string("session.watch")
            session(key)
            if let from {
                fields["from"] = .object(["view": .integer(Int64(from.view)), "seq": .integer(Int64(from.seq))])
            }
            if let limit { fields["limit"] = .integer(Int64(limit)) }
        case .sessionUnwatch(let key):
            fields["type"] = .string("session.unwatch")
            session(key)
        case .conversationHistory(let key, let before, let limit):
            fields["type"] = .string("conversation.history")
            session(key)
            fields["before"] = .integer(Int64(before))
            if let limit { fields["limit"] = .integer(Int64(limit)) }
        case .sessionToolOutput(let key, let callID):
            fields["type"] = .string("session.tool_output")
            session(key)
            fields["call_id"] = .string(callID)
        case .sessionImage(let key, let image):
            fields["type"] = .string("session.image")
            session(key)
            fields["image"] = .integer(Int64(image))
        case .sessionFileReview(let key, let dialog):
            fields["type"] = .string("session.file_review")
            session(key)
            fields["dialog"] = .string(dialog)
        case .sessionToolDiff(let key, let callID):
            fields["type"] = .string("session.tool_diff")
            session(key)
            fields["call_id"] = .string(callID)
        case .codeHighlight(let language, let code):
            fields["type"] = .string("code.highlight")
            if let language { fields["language"] = .string(language) }
            fields["code"] = .string(code)
        case .sessionSend(let key, let messageID, let text, let mode, let draft):
            fields["type"] = .string("session.send")
            session(key)
            fields["message_id"] = .string(messageID)
            fields["text"] = .string(text)
            fields["mode"] = .string(mode.rawValue)
            if let draft { fields["draft"] = .string(draft) }
        case .sessionAbort(let key):
            fields["type"] = .string("session.abort")
            session(key)
        case .queue(let key, let change):
            session(key)
            switch change {
            case .remove(let message):
                fields["type"] = .string("queue.remove")
                fields["message"] = .integer(Int64(message))
            case .switchLane(let message):
                fields["type"] = .string("queue.switch")
                fields["message"] = .integer(Int64(message))
            case .sendNow(let message):
                fields["type"] = .string("queue.send")
                fields["message"] = .integer(Int64(message))
            case .edit(let message, let draft):
                fields["type"] = .string("queue.edit")
                fields["message"] = .integer(Int64(message))
                fields["draft"] = .string(draft)
            case .cancelEdit(let draft):
                fields["type"] = .string("queue.cancel_edit")
                fields["draft"] = .string(draft)
            }
        case .sessionAnswer(let key, let requestID, let answer):
            fields["type"] = .string("session.answer")
            session(key)
            fields["request_id"] = .string(requestID)
            fields["answer"] = answer.json
        case .sessionDecide(let key, let question, let decision):
            fields["type"] = .string("session.decide")
            session(key)
            fields["question"] = .string(question)
            fields["answer"] = decision.json
        case .credentialsList:
            fields["type"] = .string("credentials.list")
        case .credentialsRefresh(let secrets, let wait):
            fields["type"] = .string("credentials.refresh")
            fields["secrets"] = secrets.json
            fields["wait"] = .bool(wait)
        case .credentialsCancel:
            fields["type"] = .string("credentials.cancel")
        }
        return .object(fields)
    }
}

/// The hello that opens a `view` connection from a client on `device`.
public func viewHello(client: String, device: ClientDevice) -> JSON {
    .object([
        "protocol": .string("view"), "version": .integer(Int64(protocolVersion)), "client": .string(client),
        "device": .string(device.rawValue),
    ])
}
