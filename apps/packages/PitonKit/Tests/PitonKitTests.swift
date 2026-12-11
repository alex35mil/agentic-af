import Foundation
import Testing

@testable import PitonKit

// The fixtures are written by the daemon's tests (`fixtures` in cli/src/session/view.rs). A protocol change the Swift types
// don't follow fails here.

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

private func lines(_ name: String) throws -> [Data] {
    try String(decoding: fixture(name), as: UTF8.self)
        .split(separator: "\n")
        .map { Data($0.utf8) }
}

private let decoder = JSONDecoder()

@Test func protocolVersionMatchesDaemon() {
    #expect(protocolVersion == 1)
}

@Test func decodesSnapshots() throws {
    let empty = try decoder.decode(Incoming.self, from: fixture("snapshot-empty.json"))
    guard case .snapshot(let e) = empty else {
        Issue.record("not a snapshot")
        return
    }
    #expect(e.items.isEmpty)
    #expect(e.state == nil)

    let line = try decoder.decode(Incoming.self, from: fixture("snapshot.json"))
    guard case .snapshot(let snapshot) = line else {
        Issue.record("not a snapshot")
        return
    }
    #expect(snapshot.session == 7)
    // The tool turn, a steer pi delivered, a retry's notice, and the run's line.
    #expect(snapshot.items.count == 6)
    guard case .user(let steered) = snapshot.items[3], case .run(let line) = snapshot.items[5] else {
        Issue.record("no steer and run line")
        return
    }
    #expect(steered.delivery == .steer)
    #expect(line.outcome == .aborted)
    #expect(line.text == "Aborted")
    let state = try #require(snapshot.state)
    #expect(state.status == .needsInput)
    #expect(state.mode == .sandbox)
    #expect(state.title == "run it")
    // pi's model with the levels it supports (`minimal` turned off by its map), and the session's level.
    #expect(state.model?.ref == ModelRef(provider: "anthropic", id: "claude-sonnet-4"))
    #expect(state.model?.name == "Claude Sonnet 4")
    #expect(state.model?.thinking == [.off, .low, .medium, .high])
    #expect(state.thinkingLevel == .high)
    #expect(state.dialogs.first?.method == .select)
    #expect(state.dialogs.first?.options == ["Allow", "Block"])
    #expect(state.dialogs.first?.timeout == 30000)
    let question = try #require(state.questions.first)
    #expect(question.kind == .command)
    #expect(question.asker == .agent)
    #expect(question.runtime == .sandbox)
    #expect(question.suggestedPattern == "sh *")
    #expect(question.wording.text(.host).contains("no sandbox"))
    #expect(question.writableVars.map(\.source) == ["/Users/me/Projects/app/mise.toml", nil])
    #expect(question.writableVars.last?.names == ["PATH"])
    // pi compacts as the run goes on.
    #expect(state.compaction == ActiveCompaction(reason: .threshold))
}

/// A compaction's summary carries its tokens: before and after for one the core saw end, before only for an older one; a
/// branch summary has none. Encoding gives back what was decoded.
@Test func decodesCompactionSummaries() throws {
    let snapshot = try decodeSnapshot("snapshot-compacted.json")
    let summaries = snapshot.items.compactMap { item -> SummaryItem? in
        if case .summary(let summary) = item { summary } else { nil }
    }
    #expect(
        summaries.map(\.kind) == [
            .compaction(CompactionTokens(before: 90000, after: nil)),
            .compaction(CompactionTokens(before: 150_000, after: 32000)),
            .branch,
        ])
    #expect(summaries[1].text == "We fixed the login.")
    #expect(snapshot.state?.compaction == nil)
    for summary in summaries {
        let again = try decoder.decode(SummaryItem.self, from: JSONEncoder().encode(summary))
        #expect(again == summary)
    }
}

@Test func changesRebuildTheSnapshot() throws {
    var model = SessionModel(session: 7)
    try model.apply(try decodeSnapshot("snapshot-empty.json"))
    var sawReset = false
    var verbs: [String?] = []
    for data in try lines("changes.jsonl") {
        guard case .change(let change) = try decoder.decode(Incoming.self, from: data) else {
            Issue.record("not a change")
            return
        }
        if case .state(let state) = change.change { verbs.append(state.run?.verb) }
        if case .reset = change.change {
            sawReset = true
            #expect(model.items.count == 6, "before the reset, changes alone rebuilt every item")
            let snapshot = try decodeSnapshot("snapshot.json")
            #expect(model.items == snapshot.items, "changes applied in order equal the snapshot")
            #expect(model.state == snapshot.state)
        }
        try model.apply(change)
    }
    #expect(sawReset)
    #expect(verbs.first == "Cooking spaghetti", "the state names the run's verb while it works")
    #expect(model.resumePoint == nil, "after a reset it waits for a snapshot")
    #expect(model.items.isEmpty)
}

/// A copy that has the turn up to its first delta, caught up in one step, equals the snapshot after the turn.
@Test func aCatchUpBringsACopyCurrent() throws {
    var model = SessionModel(session: 7)
    let empty = try decodeSnapshot("snapshot-empty.json")
    try model.apply(empty)
    #expect(model.resumePoint == ResumePoint(view: 1_700_000_000_000_000, seq: 0))
    for data in try lines("changes.jsonl") {
        guard case .change(let change) = try decoder.decode(Incoming.self, from: data) else { return }
        try model.apply(change)
        if case .delta = change.change { break }
    }
    let kept = model
    guard case .catchUp(let catchUp) = try decoder.decode(Incoming.self, from: fixture("catch-up.json")) else {
        Issue.record("not a catch-up")
        return
    }
    try model.apply(catchUp)
    let after = try decodeSnapshot("snapshot-turn.json")
    #expect(model.items == after.items)
    #expect(model.state == after.state)
    #expect(model.seq == after.seq)
    #expect(model.resumePoint == ResumePoint(view: after.view, seq: after.seq))

    // Another view's catch-up, or one behind the copy, is refused: the connection resyncs.
    var other = kept
    let foreign = CatchUp(session: 7, view: 1, seq: catchUp.seq, items: [], state: nil)
    #expect(throws: SessionModel.ApplyError.wrongCatchUp(view: 1, seq: catchUp.seq)) { try other.apply(foreign) }
    var current = model
    let behind = CatchUp(session: 7, view: after.view, seq: 1, items: [], state: nil)
    #expect(throws: SessionModel.ApplyError.wrongCatchUp(view: after.view, seq: 1)) { try current.apply(behind) }
}

/// A catch-up replaces the items the copy has, appends the newer ones, and skips older ones it never loaded.
@Test func aCatchUpSkipsItemsOlderThanTheCopysWindow() throws {
    var model = SessionModel(session: 7)
    let snapshot = try decodeSnapshot("snapshot-turn.json")
    let items = snapshot.items
    // The copy has only the last two items (a window), as one opened on a long conversation has.
    let window = Snapshot(
        session: 7, view: snapshot.view, seq: snapshot.seq, items: Array(items.suffix(2)), hasMore: true,
        state: snapshot.state)
    try model.apply(window)
    let catchUp = CatchUp(
        session: 7, view: snapshot.view, seq: snapshot.seq + 3, items: [items[0], items[items.count - 1]],
        state: snapshot.state)
    try model.apply(catchUp)
    #expect(model.items == Array(items.suffix(2)), "the older item isn't added out of order")
    #expect(model.seq == snapshot.seq + 3)
}

@Test func streamingDeltasAccumulate() throws {
    var model = SessionModel(session: 7)
    try model.apply(try decodeSnapshot("snapshot-empty.json"))
    for data in try lines("changes.jsonl").prefix(5) {
        guard case .change(let change) = try decoder.decode(Incoming.self, from: data) else { return }
        try model.apply(change)
    }
    guard case .assistant(let message) = model.items.last else {
        Issue.record("no assistant item")
        return
    }
    #expect(message.streaming)
    #expect(message.content.first?["text"]?.string == "Running")
}

@Test func imageNotesAreStripped() {
    let note =
        "[Image: original 3604x2440, displayed at 2000x1354. Multiply coordinates by 1.80 to map to original image.]"
    #expect(ImageNotes.strip("look at this\n\n\(note)\n\(note)") == "look at this")
    #expect(ImageNotes.strip("[Image converted from image/heic to image/png.]\n\(note)") == "")
    #expect(ImageNotes.strip("Read image file [image/png]\n\(note)") == "Read image file [image/png]")
    #expect(ImageNotes.strip("see [Image: original 1x1] here") == "see [Image: original 1x1] here")
    #expect(ImageNotes.strip("  untouched  ") == "  untouched  ")
}

@Test func imagesFitTheirNaturalSizeOrTheBounds() {
    let bounds = CGSize(width: 1000, height: 800)
    // A Retina screenshot on a Retina screen: half its pixels, not shrunk further.
    #expect(
        ImageFit.size(pixels: CGSize(width: 1200, height: 800), scale: 2, within: bounds)
            == CGSize(width: 600, height: 400))
    // Larger than the bounds: fitted, proportions kept.
    #expect(
        ImageFit.size(pixels: CGSize(width: 4000, height: 2000), scale: 2, within: bounds)
            == CGSize(width: 1000, height: 500))
    #expect(
        ImageFit.size(pixels: CGSize(width: 1000, height: 3200), scale: 2, within: bounds)
            == CGSize(width: 250, height: 800))
    #expect(ImageFit.size(pixels: .zero, scale: 2, within: bounds) == .zero)
}

@Test func imageWindowsSitJustAboveCenterButNoHigherThanAFullOne() {
    func anchor(_ height: CGFloat) -> CGFloat { ImageFit.verticalAnchor(height: height, available: 1000) }
    // The largest window (80%): its top at 10%, exactly centered.
    #expect(abs(anchor(800) - 0.5) < 0.0001)
    // A small one: 40% of the free space above it, so a little above center.
    #expect(abs(anchor(200) - 0.4) < 0.0001)
    // A large one would sit above 10% at 40% (top at 88): its top is held at 10%.
    #expect(abs(anchor(780) - 100.0 / 220) < 0.0001)
    // No room to move: centered.
    #expect(ImageFit.verticalAnchor(height: 1000, available: 1000) == 0.5)
}

/// A message's text joins its text blocks, leaving thinking out.
@Test func textJoinsTheTextBlocks() throws {
    let json =
        #"{"id":1,"content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"x"},"#
        + #"{"type":"text","text":"x"}],"streaming":false}"#
    #expect(try decoder.decode(AssistantItem.self, from: Data(json.utf8)).text == "x\n\nx")
}

@Test func toolsLinkToTheirMessage() throws {
    let snapshot = try decodeSnapshot("snapshot.json")
    var model = SessionModel(session: 7)
    try model.apply(snapshot)
    guard case .assistant(let message) = model.items[1] else {
        Issue.record("item 1 isn't the assistant message")
        return
    }
    let tools = model.tools(of: message.id)
    #expect(tools.count == 1)
    #expect(tools.first?.name == "bash")
    #expect(tools.first?.status == .done)
    #expect(tools.first?.preview == "a\nb")
    #expect(tools.first?.kind == .bash(command: "ls"))
}

@Test func gapsAreDetected() throws {
    var model = SessionModel(session: 7)
    try model.apply(try decodeSnapshot("snapshot-empty.json"))
    let all = try lines("changes.jsonl")
    guard case .change(let second) = try decoder.decode(Incoming.self, from: all[1]) else { return }
    #expect(throws: SessionModel.ApplyError.gap(expected: 1, got: 2)) { try model.apply(second) }
}

@Test func conversationHistoryPrepends() throws {
    let page = try decoder.decode(ConversationHistory.self, from: fixture("conversation-history.json"))
    #expect(page.items.count == 2)
    #expect(!page.hasMore)
    var model = SessionModel(session: 7)
    let snapshot = try decodeSnapshot("snapshot.json")
    try model.apply(snapshot)
    model.prepend(page)
    #expect(model.items.count == snapshot.items.count, "known items aren't duplicated")
}

@Test func decodesSetupReport() throws {
    let report = try decoder.decode(SetupReport.self, from: fixture("setup.json"))
    #expect(report.format == SetupReport.format)
    #expect(report.steps.map(\.step) == [.prerequisites, .cli, .daemon, .remoteAccess, .state])
    #expect(report.steps[0].status == .ok(detail: "pi: /opt/bin/pi"))
    guard case .missing(let problems, .apply) = report.steps[1].status else {
        Issue.record("cli isn't missing with an apply fix")
        return
    }
    #expect(problems.count == 1)
    #expect(
        report.steps[2].status
            == .missing(problems: ["the daemon isn't running"], fix: .app(summary: "Start Piton at login")))
    #expect(
        report.steps[3].status
            == .missing(problems: ["tailscale isn't running"], fix: .manual(instructions: ["Start Tailscale"])))
    #expect(report.steps[4].status == .failed(message: "disk full"))
    #expect(!report.isComplete)
}

/// The look before the host has ever sent a theme is the daemon's built-in theme, token for token.
/// The bundled built-in theme (written by the daemon's tests) loads: both palettes and the tokens every view reads.
@Test func builtInThemeLoads() throws {
    let theme = ResolvedTheme.builtIn
    #expect(theme.theme == "piton")
    #expect(theme.dark.id == "graphite" && theme.light.id == "light")
    #expect(theme.tokens["shape.corner"] == .name("round"))
    #expect(theme.tokens["row.radius"] == .number(2))
    #expect(theme.dark.colors["row.selected.background"] == "#FFFFFF14")
}

@Test func decodesDaemonState() throws {
    guard case .daemon(let state) = try decoder.decode(Incoming.self, from: fixture("daemon.json")) else {
        Issue.record("not a daemon line")
        return
    }
    #expect(state.version == "0.1.0 (abc1234567)")
    #expect(state.hostID == "0123456789abcdef0123456789abcdef")
    #expect(state.settingsError == nil)
    #expect(state.setting(.host, "keep_awake")?.placement == .local)
    let roots = try #require(state.setting(.host, "roots"))
    #expect(roots.location == .file(placement: .shared))
    #expect(roots.valueType == .textList && roots.value == .array([.string("~/Projects")]))
    #expect(state.setting(.host, "debugging.log_level")?.valueType == .choice(options: ["info", "debug"]))
    #expect(state.setting(.host, "debugging.log_level")?.placement == nil)
    #expect(state.setting(.host, "approval_timeout")?.valueType == .duration(never: true))
    #expect(state.setting(.host, "approval_timeout")?.value == .string("never"))
    #expect(state.setting(.host, "stop.kill_after")?.valueType == .duration(never: false))
    let port = try #require(state.setting(.host, "integrations.tailscale.port"))
    #expect(port.applies == .restart(pending: true))
    #expect(roots.applies == .live)
    #expect(state.setting(.host, "socket")?.editable == false)
    // Client settings are per device section: every section the file sets, and the one in effect here.
    #expect(
        state.setting(.client, ClientPreference.textFont.key)?.location
            == .devices(sections: [.default: .string("Inter"), .ipad: .string("Berkeley Mono")], section: .default))
    #expect(state.setting(.client, ClientPreference.codeFont.key)?.location == .devices(sections: [:], section: nil))
    #expect(state.setting(.client, ClientPreference.codeFont.key)?.value == .null)
    // The theme the host resolved for this device: Midnight for dark, and every theme for the pickers.
    let theme = try #require(state.theme.resolved)
    #expect(theme.theme == "piton" && theme.mode == .system)
    #expect(theme.dark.id == "midnight" && theme.dark.appearance == .dark)
    #expect(theme.dark.colors["color.surface.base"] == "#0B0C0E")
    #expect(theme.tokens["font.body.size"] == .number(16))
    #expect(theme.tokens["font.mono.family"] == .families(["system-mono"]))
    #expect(theme.tokens["control.icon.weight"] == .name("semibold"))
    #expect(theme.tokens["shape.corner"] == .name("round"))
    #expect(state.theme.error == nil)
    #expect(state.theme.contrast == ["Night: labels and hints reads at 3.1:1 (needs 4.5:1)"])
    #expect(state.theme.themes.map(\.id) == ["neon", "piton"])
    #expect(ThemeColor(hex: "#FFFFFF21")?.alpha == 33.0 / 255)
    #expect(state.setting(.project, "workers.skip")?.value == .array([.string(".build")]))
    // An integration enabled but not installed carries its warning; other settings have none.
    #expect(state.setting(.host, "integrations.tailscale.enabled")?.warning?.contains("tailscale") == true)
    #expect(state.setting(.host, "keep_awake")?.warning == nil)
    #expect(SettingScope.host.fileName(.local) == "config.host.local.toml")
    #expect(state.keepAwake && state.awake && state.sessions == 2)
    #expect(
        state.logging
            == HostLogging(policy: .debug(expiration: .until(unixMS: 1234)), default: .info))
    #expect(
        state.credentialRefresh
            == .waiting(
                secrets: .named(["GITHUB_TOKEN"]),
                sessions: [CredentialSession(session: 2, title: "Fix login", status: .working)]))
}

/// The credential refresh's wire shapes, as the daemon's tests write them.
@Test func decodesCredentialRefresh() throws {
    let json = try decoder.decode(JSON.self, from: fixture("credentials.json"))
    let listing = try #require(json["list"]).decode(CredentialListing.self)
    guard case .ready(let secrets, let sessions) = listing else {
        Issue.record("not ready: \(listing)")
        return
    }
    #expect(secrets == [CredentialInUse(secret: "GITHUB_TOKEN", sessions: [1, 2])])
    #expect(sessions.map(\.status) == [.idle, .needsInput])
    #expect(try #require(json["off"]).decode(CredentialListing.self) == .fnoxOff)
    #expect(
        try #require(json["busy"]).decode(CredentialReply.self)
            == .busy([CredentialSession(session: 2, title: nil, status: .working)]))
    #expect(
        try #require(json["done"]).decode(CredentialReply.self)
            == .done(CredentialOutcome(restarted: [1], failed: [.init(session: 2, message: "launch: pi exited")])))
    #expect(
        try #require(json["ended"]).decode(CredentialRefresh.self)
            == .ended(CredentialOutcome(restarted: [1, 2], failed: [])))
    #expect(try #require(json["restarting"]).decode(CredentialRefresh.self) == .restarting)
    #expect(try #require(json["canceled"]).decode(CredentialRefresh.self) == .canceled)
    #expect(try #require(json["none"]).decode(CredentialRefresh.self) == .none)
}

@Test func groupsSessionsByProjectWithClonesAfterTheSource() throws {
    /// A session in `project`, its checkout `checkout` (`nil`: the source checkout, else a worker's name), in `state`.
    func session(_ key: SessionKey, _ project: String, _ worker: String?, _ state: [String: JSON]) throws
        -> SessionEntry
    {
        var fields: [String: JSON] = [
            "key": .integer(Int64(key)), "project": .string(project), "mode": .string("sandbox"),
            "updated_at": .integer(Int64(key)),
            "checkout": worker.map { .object(["kind": .string("worker"), "name": .string($0)]) }
                ?? .object(["kind": .string("source")]),
        ]
        fields.merge(state) { _, new in new }
        return try JSON.object(fields).decode(SessionEntry.self)
    }
    let live = { (status: String) -> [String: JSON] in
        ["state": .string("live"), "status": .string(status), "active_at": .integer(0), "clients": .integer(0)]
    }
    let groups = Store.group(
        [
            try session(1, "/p/app", nil, live("idle")),
            try session(2, "/p/app", "fix", live("idle")),
            try session(3, "/p/app", "add", ["state": .string("stopped")]),
            // A project named like a workers folder is still a project, not a worker of `site`: the daemon decides.
            try session(4, "/p/site.workers", nil, live("needs_input")),
            try session(5, "/p/app", nil, live("working")),
            try session(6, "/p/app", nil, ["state": .string("stopped")]),
        ],
        drafts: [
            try JSON.object([
                "key": .string("d1"), "text": .string("later"), "updated_at": .integer(9),
                "target": .object([
                    "kind": .string("new_session"), "project": .string("/p/new"),
                    "checkout": .object(["kind": .string("new_worker")]), "mode": .string("sandbox"),
                ]),
            ]).decode(Draft.self)
        ])
    #expect(
        groups.map(\.name) == ["app", "new", "site.workers"],
        "by name, whatever their states; a project with only a draft is listed too")
    let app = groups[0]
    #expect(app.checkouts.map(\.checkout) == [.source, .worker(name: "add"), .worker(name: "fix")])
    #expect(app.checkouts[0].sessions.map(\.key) == [6, 5, 1], "newest first, whatever their states")
    #expect(app.sessionCount == 5)
    #expect(
        app.rows.map(\.id) == app.checkouts.flatMap(\.sessions).map { "session:\($0.key)" }, "no groups: one row each")
    #expect(app.waiting == ProjectGroup.Waiting())
    #expect(groups[2].waiting == ProjectGroup.Waiting(needsInput: 1, failed: 0), "a session needing input")
    #expect(groups[1].drafts.map(\.text) == ["later"])
    #expect(groups[1].sessionCount == 1)
    // States changing move nothing: the same sessions, every one now needing input or stopped, keep their places.
    // A daemon group (Epic #10 with its own session 1 and a child session 2 in worker "fix") gathers where its first
    // session is; the sessions it doesn't name stay rows of their own.
    // A daemon group: Epic #10 (its own session 1) with a Task's session 2 and parent Task #20 (session 3) holding its
    // subtask's session 4, nested. It gathers where its first session is; each session appears once.
    let task = SessionGroup(
        parent: .init(id: "github:me/app#20", reference: "#20", title: "API", kind: .task), session: 3,
        children: [.session(4)])
    let epic = SessionGroup(
        parent: .init(id: "github:me/app#10", reference: "#10", title: "Rollout", kind: .epic), session: 1,
        children: [.session(2), .group(task)])
    let grouped = Store.group(
        [
            try session(1, "/p/app", nil, live("idle")),
            try session(2, "/p/app", "fix", live("idle")),
            try session(3, "/p/app", "api", live("idle")),
            try session(4, "/p/app", "api", live("idle")),
            try session(5, "/p/app", nil, live("working")),
        ], groups: [epic])[0]
    #expect(grouped.rows.map(\.id) == ["session:5", "group:github:me/app#10"])
    #expect(grouped.rows[1].sessions.map(\.key) == [1, 2, 3, 4], "each once: own first, then children, nested")
    guard case .group(let drawn) = grouped.rows[1], case .group(let nested) = drawn.children[1] else {
        Issue.record("expected the parent Task's group nested in the Epic's")
        return
    }
    #expect(nested.session?.key == 3)
    #expect(nested.children.map(\.id) == ["session:4"])
    // Only session 4 shown (the rest filtered out): the nested group stays, as a header over it.
    let onlySubtask = drawn.filtered { $0.key == 4 }
    #expect(onlySubtask?.sessions.map(\.key) == [4])
    #expect(drawn.filtered { _ in false } == nil)
    #expect(grouped.sessionCount == 5)

    let later = Store.group([
        try session(1, "/p/app", nil, live("needs_input")),
        try session(5, "/p/app", nil, ["state": .string("stopped")]),
        try session(6, "/p/app", nil, live("working")),
        try session(4, "/p/site.workers", nil, live("idle")),
        try session(7, "/p/zed", nil, live("needs_input")),
        try session(
            8, "/p/zed", nil,
            [
                "state": .string("failed"), "run": .string("first"), "step": .string("launch"),
                "error": .object(["kind": .string("launch")]), "message": .string("no pi"),
            ]),
    ])
    #expect(later[2].waiting == ProjectGroup.Waiting(needsInput: 1, failed: 1), "each reason counted apart")
    #expect(later.map(\.name) == ["app", "site.workers", "zed"])
    #expect(later[0].checkouts[0].sessions.map(\.key) == [6, 5, 1])
    #expect(later[0].waiting.needsInput == 1)
    #expect(later[0].waiting.failed == 0)

    // The session picker: needing input, drafts, working, then idle; the latest
    // activity first in each (a session's last status change, a draft's last edit, whatever their keys); stopped and
    // stopping sessions aren't offered, nor an existing session's prompt draft.
    let active = { (status: String, at: Int64) -> [String: JSON] in
        ["state": .string("live"), "status": .string(status), "active_at": .integer(at), "clients": .integer(0)]
    }
    let draft = { (key: String, at: Int64) throws -> Draft in
        try JSON.object([
            "key": .string(key), "text": .string("later"), "updated_at": .integer(at),
            "target": .object([
                "kind": .string("new_session"), "project": .string("/p/new"),
                "checkout": .object(["kind": .string("new_worker")]), "mode": .string("sandbox"),
            ]),
        ]).decode(Draft.self)
    }
    let boxDraft = try JSON.object([
        "key": .string("box"), "text": .string("typing"), "updated_at": .integer(999),
        "target": .object(["kind": .string("session"), "session": .integer(1)]),
    ]).decode(Draft.self)
    let picked = Store.switchable(
        [
            try session(1, "/p/app", nil, active("idle", 10)),
            try session(2, "/p/app", nil, active("working", 5)),
            try session(3, "/p/app", nil, ["state": .string("stopped")]),
            try session(4, "/p/site", nil, active("needs_input", 50)),
            try session(5, "/p/app", nil, active("stopping", 90)),
            // Idle like session 1 and older by key, but active later: listed before it.
            try session(0, "/p/app", nil, active("idle", 20)),
            try session(9, "/p/zed", nil, active("needs_input", 40)),
        ],
        drafts: [try draft("d1", 7), try draft("d2", 8), boxDraft])
    #expect(
        picked.map(\.id) == [
            "session:4", "session:9", "draft:d2", "draft:d1", "session:2", "session:0", "session:1",
        ])
    #expect(picked[2].project == "/p/new", "a draft's project is its new session's")
}

@Test func decodesSessionsAndReplies() throws {
    guard case .sessions(let list) = try decoder.decode(Incoming.self, from: fixture("sessions.json")) else {
        Issue.record("not a session list")
        return
    }
    let sessions = list.sessions
    // Every state: live (with a composer draft), one waiting for its new worker for a tracker item, creating, a failed
    // new worker with its protected files, a stopped one in a worker, and a failed resume.
    #expect(sessions.map(\.key) == [7, 8, 9, 10, 11, 12])
    let live = sessions[0]
    #expect(live.live?.status == .working)
    #expect(live.live?.piFile == "/Users/me/.config/pi/agent/sessions/--app--/s.jsonl")
    #expect(live.title == "Fix login")
    #expect(live.checkout == .worker(name: "fix-login"))
    #expect(live.project == "/Users/me/Projects/app")
    #expect(live.draft?.text == "and then")
    #expect(live.messageAt == 1_700_000_000_500, "when its conversation last moved")
    #expect(sessions[1].messageAt == nil, "none before its first message")
    #expect(sessions[1].state == .creating(run: .first, step: .title))
    #expect(sessions[1].draft?.text == "/task #12 Fix login ")
    #expect(sessions[1].checkout == .newWorker)
    // A session not created yet: a draft.
    #expect(list.drafts.map(\.key) == ["new-1"])
    #expect(
        list.drafts[0].target
            == NewSession(
                project: "/Users/me/Projects/app", checkout: .newWorker, mode: .sandbox,
                item: SessionItem(id: "github:me/app#12", reference: "#12", title: "Fix login")
            ).target)
    // A draft's images are listed with it.
    #expect(list.drafts[0].images == [DraftImage(id: "0f3a", mimeType: "image/png", size: 2048)])
    #expect(sessions[1].draft?.images == [])
    // A first run's chosen model and level until it launches; nothing chosen is pi's defaults.
    #expect(sessions[1].choice == .defaults)
    #expect(
        sessions[2].choice
            == ModelChoice(model: ModelRef(provider: "anthropic", id: "claude-sonnet-4"), thinking: .high))
    #expect(sessions[1].workspace == nil)
    #expect(sessions[1].item == SessionItem(id: "github:me/app#12", reference: "#12", title: "Fix login"))
    // The daemon's groups: session 8 (#12) under its Epic #10, whose own session is 7.
    #expect(list.groups.count == 1)
    #expect(list.groups[0].parent.kind == .epic)
    #expect(list.groups[0].parent.reference == "#10")
    #expect(list.groups[0].session == 7)
    #expect(list.groups[0].keys == [7, 8, 9, 10], "its Task, and a parent Task's group with its subtask, nested")
    guard case .group(let nested) = list.groups[0].children[1] else {
        Issue.record("expected a nested group")
        return
    }
    #expect(nested.parent.kind == .task)
    #expect(sessions[2].state == .creating(run: .first, step: .launch))
    #expect(sessions[2].checkout == .source)
    #expect(sessions[3].draft?.text == "go")
    guard case .failed(.first, .worker, .worker(let files?), let message) = sessions[3].state else {
        Issue.record("a failed new worker: \(sessions[3].state)")
        return
    }
    #expect(files.files == [".pi/settings.json"])
    #expect(files.target == String(repeating: "a", count: 40))
    #expect(message.contains("protected files"))
    #expect(sessions[4].state == .stopped)
    #expect(sessions[4].checkout == .worker(name: "done"))
    guard case .failed(.resume, .launch, .timedOut, _) = sessions[5].state else {
        Issue.record("a failed resume: \(sessions[5].state)")
        return
    }

    let projects = try decoder.decode(Projects.self, from: fixture("projects.json"))
    #expect(projects.favorites.map(\.name) == ["app"])
    #expect(projects.favorites[0].unavailable == nil)
    #expect(projects.recent[0].unavailable?.contains("configured root") == true)
    let history = try decoder.decode(ProjectHistory.self, from: fixture("project-sessions.json"))
    #expect(history.hasMore)
    #expect(
        history.sessions == [
            .session(key: 11, title: "Fix login", checkout: .worker(name: "fix-login"), updatedAt: 5),
            .archived(key: 14, title: "Old work", worker: "old-work", updatedAt: 4),
            .file(
                file: "/Users/me/.config/pi/agent/sessions/--app--/old.jsonl", title: nil, checkout: .source,
                updatedAt: 3),
        ])
    let check = try decoder.decode(WorkerDeleteCheck.self, from: fixture("worker-delete-check.json"))
    #expect(check.worker.name == "fix-login")
    #expect(check.sessions.map(\.fate) == [.stops, .archived, .removed])
    #expect(check.leftovers.first == "Uncommitted changes:")
    #expect(check.seen["sessions"] == .array([.integer(7), .integer(11), .integer(15)]))
    let workers = try #require(
        try JSONDecoder().decode(JSON.self, from: fixture("project-workers.json"))["workers"]?.decode(
            [ProjectWorker].self))
    #expect(workers.map(\.name) == ["fix-login"])
    #expect(workers[0].itemID == "github:me/app#12")

    let replies = try lines("replies.jsonl").map { try decoder.decode(Incoming.self, from: $0) }
    #expect(replies[0] == .reply(.ok(id: .string("r1"), data: .object([:]))))
    guard case .reply(.ok(.number(2), let data)) = replies[1] else {
        Issue.record("reply 2")
        return
    }
    #expect(data["session"]?["key"] == .integer(8))
    #expect(replies[2] == .reply(.failed(id: .string("r3"), error: "no live session 9")))
    #expect(
        replies[3] == .reply(.failed(id: .string("r4"), error: "that question was already answered or expired")))
}

@Test func unknownVariantsFailLoudly() {
    let line = Data(#"{"type":"change","session":1,"seq":1,"change":{"op":"teleport"}}"#.utf8)
    #expect(throws: (any Error).self) { try decoder.decode(Incoming.self, from: line) }
}

@Test func requestsEncodeTheWireShape() throws {
    let encoded = try JSONEncoder().encode(
        Request.sessionAnswer(7, requestID: "d1", answer: .value("Allow")).json(id: "x"))
    let back = try decoder.decode(JSON.self, from: encoded)
    #expect(back["type"]?.string == "session.answer")
    #expect(back["session"] == .integer(7))
    #expect(String(decoding: encoded, as: UTF8.self).contains(#""session":7"#), "integers encode without a fraction")
    #expect(back["answer"]?["value"]?.string == "Allow")
    let decide = Request.sessionDecide(7, question: "q1", decision: .once(.host)).json(id: "z")
    #expect(decide["type"]?.string == "session.decide")
    #expect(decide["question"]?.string == "q1")
    #expect(decide["answer"]?["once"]?.string == "host")
    let session = Request.sessionDecide(7, question: "q1", decision: .session(.sandbox)).json(id: "z")
    #expect(session["answer"]?["session"]?.string == "sandbox")
    #expect(Request.sessionDecide(7, question: "q1", decision: .deny).json(id: "z")["answer"]?.string == "deny")
    let always = Request.sessionDecide(7, question: "q1", decision: .always(.sandbox, scope: .global, pattern: "git *"))
        .json(id: "z")["answer"]?["always"]
    #expect(always?["runtime"]?.string == "sandbox")
    #expect(always?["scope"]?.string == "global")
    #expect(always?["pattern"]?.string == "git *")
    let send = Request.sessionSend(7, messageID: "m1", text: "hi", mode: .followUp, draft: nil).json(id: "y")
    #expect(send["mode"]?.string == "follow_up")
    #expect(send["message_id"]?.string == "m1")
    #expect(send["draft"] == nil)
    #expect(
        Request.sessionSend(7, messageID: "m2", text: "", mode: .prompt, draft: "d9").json(id: "y")["draft"]?.string
            == "d9")
    let attach = Request.draftAttach(
        key: "d1", image: "i9", target: .session(7), mimeType: "image/png", data: Data([1, 2, 3]), at: 4
    ).json(id: "a")
    #expect(attach["type"]?.string == "draft.attach")
    #expect(attach["image"]?.string == "i9")
    #expect(attach["data"]?.string == "AQID")
    #expect(attach["mime_type"]?.string == "image/png")
    #expect(Request.draftDetach(key: "d1", image: "i1").json(id: "a")["image"]?.string == "i1")
    #expect(Request.draftImage(key: "d1", image: "i1").json(id: "a")["type"]?.string == "draft.image")
    let target = NewSession(
        project: "/p/app", checkout: .worker("fix"), mode: .host,
        item: SessionItem(id: "github:o/r#1", reference: "#1", title: "T")
    ).target
    let save = Request.draftSave(key: "d1", target: target, text: "go", at: 5).json(id: "s")
    #expect(save["type"]?.string == "draft.save")
    #expect(save["draft"]?.string == "d1")
    #expect(save["at"] == .integer(5))
    #expect(save["target"]?["kind"]?.string == "new_session")
    #expect(save["target"]?["checkout"] == .object(["kind": .string("worker"), "name": .string("fix")]))
    #expect(save["target"]?["mode"]?.string == "host")
    #expect(save["target"]?["item"]?["reference"]?.string == "#1")
    #expect(save["target"]?["choice"] == nil, "nothing chosen: pi's defaults")
    // A chosen model and level travel with the target, and back.
    var chosen = NewSession(project: "/p/app")
    chosen.choice = ModelChoice(model: ModelRef(provider: "faux", id: "faux-2"), thinking: .low)
    let choice = Request.draftRetarget(key: "d1", target: chosen.target).json(id: "r")["target"]?["choice"]
    #expect(choice?["model"]?["id"]?.string == "faux-2")
    #expect(choice?["thinking"]?.string == "low")
    #expect(
        try JSON.object([
            "kind": .string("new_session"), "project": .string("/p/app"),
            "checkout": .object(["kind": .string("new_worker")]), "mode": .string("sandbox"), "choice": choice ?? .null,
        ]).decode(DraftTarget.self) == chosen.target)
    // Model requests: listing for a session or a target, a failed run's choice, a live session's model and level.
    #expect(Request.modelsList(.session(3)).json(id: "m")["session"] == .integer(3))
    #expect(Request.modelsList(.target(chosen.target)).json(id: "m")["target"]?["kind"]?.string == "new_session")
    let choose = Request.sessionChoose(3, ModelChoice(thinking: .high)).json(id: "m")
    #expect(choose["type"]?.string == "session.choose")
    #expect(choose["thinking"]?.string == "high" && choose["model"] == nil)
    let setModel = Request.sessionSetModel(3, ModelRef(provider: "faux", id: "faux-1")).json(id: "m")
    #expect(setModel["model"] == .object(["provider": .string("faux"), "id": .string("faux-1")]))
    #expect(setModel["id"]?.string == "m", "the request's id, not the model's")
    #expect(Request.sessionSetThinking(3, .xhigh).json(id: "m")["level"]?.string == "xhigh")
    #expect(
        Request.draftSave(key: "d2", target: .session(7), text: "x", at: 1).json(id: "s")["target"]
            == .object(["kind": .string("session"), "session": .integer(7)]))
    let refresh = Request.credentialsRefresh(.named(["GH"]), wait: true).json(id: "c")
    #expect(refresh["type"]?.string == "credentials.refresh")
    #expect(refresh["secrets"] == .object(["kind": .string("named"), "names": .array([.string("GH")])]))
    #expect(refresh["wait"] == .bool(true))
    #expect(Request.credentialsRefresh(.all, wait: false).json(id: "c")["secrets"] == .object(["kind": .string("all")]))
    #expect(Request.credentialsList.json(id: "c")["type"]?.string == "credentials.list")
    #expect(Request.credentialsCancel.json(id: "c")["type"]?.string == "credentials.cancel")
    let create = Request.sessionCreate(draft: "d1").json(id: "c")
    #expect(create["type"]?.string == "session.create")
    #expect(create["draft"]?.string == "d1")
    #expect(Request.projectOpen(project: "/p").json(id: "o")["type"]?.string == "project.open")
    #expect(
        Request.draftRetarget(key: "d1", target: NewSession(project: "/p").target).json(id: "r")["target"]?[
            "checkout"] == .object(["kind": .string("new_worker")]))
    let retry = Request.sessionRetry(3, approve: "abc").json(id: "r")
    #expect(retry["type"]?.string == "session.retry")
    #expect(retry["approve"]?.string == "abc")
    #expect(Request.sessionResume(3).json(id: "r")["type"]?.string == "session.resume")
    let file = Request.sessionResumeFile(project: "/p", file: "/s.jsonl").json(id: "r")
    #expect(file["type"]?.string == "session.resume" && file["session"] == nil && file["file"]?.string == "/s.jsonl")
    #expect(Request.sessionRename(3, title: "x").json(id: "r")["title"]?.string == "x")
    #expect(Request.projectSessions(project: "/p", before: 20, limit: nil).json(id: "r")["before"] == .integer(20))
    let trust = Request.trustDecide(workspace: "/r", decision: .declined, grants: ["a", "b"]).json(id: "t")
    #expect(trust["type"]?.string == "trust.decide")
    #expect(trust["decision"]?.string == "declined")
    #expect(trust["grants"] == .array([.string("a"), .string("b")]))
}

/// A start the daemon refused for trust: the question's contents, with the grants not trusted yet marked new.
@Test func decodesTrustNeeded() throws {
    let json = #"""
        {"source":"/r","grants":["sandbox.presets \"rust\"","sandbox.presets \"swift\""],
         "added":["sandbox.presets \"swift\""],"resources":{"pi":[".pi/extensions"],"mcp_servers":["docs"]}}
        """#
    let needed = try JSONDecoder().decode(TrustNeeded.self, from: Data(json.utf8))
    #expect(needed.source == "/r")
    #expect(needed.resources.pi == [".pi/extensions"])
    #expect(needed.resources.mcpServers == ["docs"])
    #expect(needed.isNew(#"sandbox.presets "swift""#))
    #expect(!needed.isNew(#"sandbox.presets "rust""#))
    let firstTime = TrustNeeded(source: "/r", grants: ["a"], added: ["a"], resources: .init(pi: [], mcpServers: []))
    #expect(!firstTime.isNew("a"), "nothing is new when nothing was trusted")
    #expect(CreateOutcome.trustNeeded(needed).created == nil)
    #expect(throws: Connection.RequestError.self) { try CreateOutcome.trustNeeded(needed).session() }
}

@Test func contentBlocksAreTyped() throws {
    let content: JSON = try JSONDecoder().decode(
        JSON.self,
        from: Data(
            #"""
            [{"type":"text","text":"look\n[Image converted from image/heic to image/png.]"},
             {"type":"image","image":3,"mime_type":"image/png"},
             {"type":"thinking","thinking":"hm"},
             {"type":"toolCall","id":"c1","name":"bash","arguments":{"command":"ls"}},
             {"type":"future"}]
            """#.utf8))
    let blocks = ContentBlock.blocks(of: content)
    #expect(blocks.text() == "look", "pi's image notes are dropped")
    #expect(blocks.images.map(\.id) == [3])
    guard case .toolCall(let id, let name, let arguments) = blocks[3] else {
        Issue.record("not a tool call")
        return
    }
    #expect(id == "c1" && name == "bash" && arguments["command"]?.string == "ls")
    guard case .other = blocks[4] else {
        Issue.record("unknown blocks pass through")
        return
    }
    #expect(ContentBlock.blocks(of: .string("plain")).text() == "plain")
}

@Test func imagesArriveAsReferences() throws {
    let snapshot = try decodeSnapshot("snapshot-images.json")
    guard case .user(let user) = snapshot.items.first else {
        Issue.record("not a user item")
        return
    }
    let refs = user.blocks.images
    #expect(refs.map(\.id) == [1])
    #expect(refs.first?.mimeType == "image/png")
    guard case .tool(let tool) = snapshot.items.last else {
        Issue.record("not a tool item")
        return
    }
    #expect(tool.truncated, "an image-only output offers the full output")

    guard case .reply(.ok(_, let data)) = try decoder.decode(Incoming.self, from: fixture("image.json")) else {
        Issue.record("not a reply")
        return
    }
    let image = try data.decode(ImageData.self)
    #expect(image.mimeType == "image/png")
    #expect(image.bytes == Data(base64Encoded: "AAAA"))

    let request = Request.sessionImage(8, image: 1).json(id: "c9")
    #expect(request["type"]?.string == "session.image")
    #expect(request["image"] == .integer(1))
}

private func decodeSnapshot(_ name: String) throws -> Snapshot {
    guard case .snapshot(let snapshot) = try decoder.decode(Incoming.self, from: fixture(name)) else {
        throw UnknownVariant(kind: "fixture", value: name)
    }
    return snapshot
}

@Test func tailnetSessionUsesSystemProxiesAndNoRequestTimeout() {
    let configuration = WebSocketTransport.configuration()
    #expect(configuration.connectionProxyDictionary == nil, "system proxy settings apply, as for any app")
    #expect(configuration.timeoutIntervalForRequest.isInfinite)
    #expect(configuration.timeoutIntervalForResource.isInfinite)
    #expect(!configuration.waitsForConnectivity)
}

@Test func proxyDescriptions() {
    #expect(WebSocketTransport.describeProxies([]) == "none")
    #expect(WebSocketTransport.describeProxies([[kCFProxyTypeKey: kCFProxyTypeNone]]) == "none")
    #expect(
        WebSocketTransport.describeProxies([
            [kCFProxyTypeKey: kCFProxyTypeHTTP, kCFProxyHostNameKey: "proxy.lan", kCFProxyPortNumberKey: 8080],
            [kCFProxyTypeKey: kCFProxyTypeNone],
        ]) == "http:proxy.lan:8080,none")
    #expect(
        WebSocketTransport.describeProxies([
            [
                kCFProxyTypeKey: kCFProxyTypeAutoConfigurationURL,
                kCFProxyAutoConfigurationURLKey: URL(string: "http://wpad/wpad.dat")!,
            ]
        ]) == "pac:http://wpad/wpad.dat")
}

@Test func pingHandlerCalledTwiceResumesOnce() async {
    // URLSession called sendPing's handler twice when a daemon restart dropped the connection mid-ping, which
    // crashed the app (CheckedContinuation resumed twice).
    let alive = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let once = WebSocketTransport.Once(continuation)
        #expect(once.resume(returning: true))
        #expect(!once.resume(returning: false), "only the winning callback should log a ping outcome")
    }
    #expect(alive)
}

@Test func diagnosticsKeepNetworkCodesWithoutSensitiveDetails() {
    let underlying = NSError(
        domain: NSPOSIXErrorDomain, code: 60,
        userInfo: [NSLocalizedDescriptionKey: "secret underlying description"])
    let error = NSError(
        domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
        userInfo: [
            NSLocalizedDescriptionKey: "secret message",
            NSURLErrorFailingURLErrorKey: URL(string: "https://user:password@example.com/private")!,
            NSUnderlyingErrorKey: underlying,
        ])
    #expect(Diagnostics.failure(error) == "NSURLErrorDomain:-1001 <- NSPOSIXErrorDomain:60")
    #expect(Diagnostics.failure(Connection.RequestError.refused("secret daemon reply")) == "daemon_refused")
    #expect(Diagnostics.failure(Connection.RequestError.badReply("secret payload")) == "bad_reply")
    #expect(Diagnostics.failure(Connection.RequestError.notSent) == "not_sent")
    #expect(Diagnostics.failure(Connection.RequestError.unconfirmed) == "unconfirmed")
    #expect(Diagnostics.failure(WebSocketTransport.WebSocketError.refused("secret URL")) == "websocket_open_failed")
    #expect(Diagnostics.failure(WebSocketTransport.WebSocketError.closed) == "websocket_closed")
}

/// A line that didn't decode logs its type and where it failed: array positions and field names, never a value or a key
/// the daemon made up.
@Test func decodeFailuresNameWhereTheyFailedWithoutContent() throws {
    struct Call: Decodable { let actions: [String] }
    struct Line: Decodable {
        let type: String
        let items: [Call]
        let colors: [String: Int]?
    }
    let decode = { (json: String) -> String in
        let line = Data(json.utf8)
        do {
            _ = try JSONDecoder().decode(Line.self, from: line)
            return "decoded"
        } catch {
            return Diagnostics.decoding(error, line: line)
        }
    }
    #expect(
        decode(#"{"type":"snapshot","items":[{"actions":[]},{"secret":"text"}]}"#)
            == "type=snapshot missing items[1].actions")
    #expect(
        decode(#"{"type":"snapshot","items":[{"actions":["a", 7]}]}"#)
            == "type=snapshot type_mismatch items[0].actions[1]")
    #expect(
        decode(#"{"type":"snapshot","items":[],"colors":{"my secret.md":"x"}}"#)
            == "type=snapshot type_mismatch colors.?")
    #expect(decode(#"{"type":"a secret","items":[1]}"#) == "type=? type_mismatch items[0]")
    #expect(decode("not json") == "type=? invalid")
}

@Test func decodesTrackerReplies() throws {
    let replies = try lines("tracker.jsonl")
    guard case .ready(.github?, let items, let problems) = try decoder.decode(TrackerListing.self, from: replies[0])
    else {
        Issue.record("not a ready GitHub listing")
        return
    }
    #expect(problems.isEmpty)
    #expect(items.map(\.reference) == ["#473", "#208", "#9", "#12", "#10", "#77", "#12"])
    // Found by a reference while a worker is for it: the worker named; the rest have none.
    #expect(items[6].worker == "/p/r.workers/12-fix-login")
    #expect(items.prefix(6).allSatisfy { $0.worker == nil })
    // On the board: its board page, read with it; elsewhere none.
    #expect(items[0].boardURL == "https://github.com/users/o/projects/2?pane=issue&itemId=304435234")
    #expect(items[1].boardURL == nil)
    #expect(items[0].prompt == "/task #473 Tracker issues for creation ")
    #expect(items[3].prompt == "#12 Tracker issues for creation ", "unclassified: the agent decides")
    #expect(items[5].kind == .pullRequest)
    #expect(items[5].prompt == "/pr #77 Tracker issues for creation ")
    #expect(items[0].kind == .task(parent: .epic(reference: "#208", title: "Sessions")))
    #expect(items[0].status == .set(name: "In Progress", lifecycle: .inProgress))
    #expect(items[0].priority == "High")
    #expect(items[0].createdAt == "2026-11-30T09:50:59Z")
    #expect(items[1].kind == .epic)
    #expect(items[1].priority == nil)
    #expect(items[2].kind == .task(parent: .none))
    #expect(items[2].status == .unset)
    #expect(items[3].kind == .unclassified)
    #expect(items[4].status == .set(name: "Triage", lifecycle: nil))

    #expect(
        try decoder.decode(TrackerListing.self, from: replies[1])
            == .workflowsOff(path: "/h/.config/piton/config.toml"))
    #expect(try decoder.decode(TrackerListing.self, from: replies[2]) == .noTracker(.absent))
    #expect(
        try decoder.decode(TrackerListing.self, from: replies[3])
            == .noTracker(.disabled(path: "/r/.piton/config.toml")))
    guard case .ready(.linear?, let found, let failed) = try decoder.decode(TrackerListing.self, from: replies[4])
    else {
        Issue.record("not a ready Linear search")
        return
    }
    #expect(failed.count == 1, "the forge failed, the tracker read")
    #expect(found.map(\.reference) == ["ALE-7"])
    guard case .ready(nil, let pulls, _) = try decoder.decode(TrackerListing.self, from: replies[5]) else {
        Issue.record("not a forge-only listing")
        return
    }
    #expect(pulls.map(\.kind) == [.pullRequest])
    #expect(found[0].kind == .task(parent: .epic(reference: nil, title: "Probes")))
    #expect(found[0].status == .set(name: "In Progress", lifecycle: .inReview))
}

@Test func encodesTrackerRequests() {
    let priority = Request.trackerIssues(workspace: "/p/r", list: .priority).json(id: "1")
    #expect(priority["type"]?.string == "tracker.issues")
    #expect(priority["workspace"]?.string == "/p/r")
    #expect(priority["list"]?.string == "priority")
    #expect(Request.trackerIssues(workspace: "/p/r", list: .recent).json(id: "2")["list"]?.string == "recent")
    let search = Request.trackerSearch(workspace: "/p/r", query: "#473").json(id: "3")
    #expect(search["type"]?.string == "tracker.search")
    #expect(search["query"]?.string == "#473")
}

@Test func diagnosticsBoundUnderlyingErrorChains() {
    var error = NSError(domain: NSPOSIXErrorDomain, code: 60)
    for _ in 0..<10 {
        error = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [NSUnderlyingErrorKey: error])
    }
    #expect(Diagnostics.failure(error).components(separatedBy: " <- ").count == 3)
}
