import Foundation
import Testing

@testable import PitonKit

/// The daemon's `context` lines (`Fixtures/context.json`, written by its tests): a full context and an empty one.
@Test func decodesTheDaemonsContextLines() throws {
    let url = try #require(Bundle.module.url(forResource: "context.json", withExtension: nil, subdirectory: "Fixtures"))
    let lines = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any] ?? []
    let decoded = try lines.map { line in
        try JSONDecoder().decode(Incoming.self, from: JSONSerialization.data(withJSONObject: line))
    }
    guard case .context(let full) = decoded[0], case .context(let empty) = decoded[1] else {
        Issue.record("not context lines")
        return
    }
    #expect(full.session == 7)
    let context = full.context
    let current = context.work?.current
    #expect(current?.item.reference == "#514")
    #expect(current?.item.status == "In Progress")
    #expect(current?.pullRequests.map(\.number) == [560, 563])
    #expect(current?.pullRequests.last?.checks == .passing)
    #expect(current?.children.map(\.progress) == [.done, .open])
    #expect(current?.children.first?.pullRequest?.state == .merged, "a child carries its latest PR")
    #expect(context.work?.branch == .working(name: "514-context", target: "main"))
    #expect(
        context.work?.history?.items.map(\.state) == [
            .finished(status: "Done", changedAt: 1_793_000_000_000),
            .open(status: "In Review"), .current,
        ])
    #expect(context.work?.history?.items.first?.pullRequests.map(\.number) == [501], "an item carries its PRs")
    #expect(context.work?.history.map { [$0.tasks, $0.pullRequests] } == [3, 1])
    #expect(context.diff?.added == 412)
    #expect(context.diff?.listed.first?.path == "src/a.rs")
    #expect(context.context?.percent == 41.2)
    #expect(context.context?.zone == .normal, "the host's zone, decoded")
    #expect(context.limits?.fiveHour == .reset(at: 1_793_359_800))
    #expect(context.limits?.weekly == .used(percent: 81, resetsAt: 1_793_588_400, zone: .warning))
    #expect(context.limits?.scope != nil)
    #expect(context.environment.mode == .sandbox(profile: "standard", presets: ["swift", "rust"]))
    #expect(
        context.environment.clients == [
            .app(device: "mac", name: "Studio"), .app(device: "iphone", name: nil), .attached,
        ])
    #expect(context.environment.fnox == .on(secrets: ["CLAUDE_CODE_OAUTH_TOKEN"]))
    #expect(context.problems.first?.role == "forge")
    #expect(empty.context.work == nil && empty.context.limits == nil && empty.context.problems.isEmpty)
    #expect(empty.context.environment.mode == .host)
}

private func state(panels: JSON, extended: JSON) throws -> DaemonState {
    func setting(_ key: String, _ value: JSON) -> JSON {
        .object([
            "key": .string(key), "scope": .string("client"), "value": value,
            "location": .object(["kind": .string("devices"), "sections": .object([:]), "section": .null]),
            "value_type": .object(["kind": .string("choice_list"), "options": .array([])]),
            "applies": .object(["kind": .string("live")]), "editable": .bool(true),
        ])
    }
    let json: JSON = .object([
        "version": .string("0.1.0 (abc)"), "host_id": .string("h"), "keep_awake": .bool(true), "awake": .bool(false),
        "sessions": .integer(0),
        "logging": .object(["policy": .object(["mode": .string("info")]), "default": .string("info")]),
        "settings_error": .null, "credential_refresh": .object(["state": .string("none")]),
        "keyboard_shortcuts": .array([]),
        "theme": .object(["error": .string("no theme"), "contrast": .array([]), "themes": .array([])]),
        "settings": .array([
            setting(ContextPreferences.panelsKey, panels), setting(ContextPreferences.extendedKey, extended),
        ]),
    ])
    return try json.decode(DaemonState.self)
}

@Test func theContextBoxesAreTheHostsThenTheCacheThenAll() throws {
    let suite = "piton.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let context = ContextPreferences(defaults: defaults)
    #expect(context.panels(nil) == ContextBox.allCases)
    #expect(context.extended(nil).isEmpty)

    let set = try state(
        panels: .array([.string("limits"), .string("work"), .string("future"), .string("limits")]),
        extended: .array([.string("diff")]))
    #expect(context.panels(set) == [.limits, .work], "in order, each once, unknown names skipped")
    #expect(context.extended(set) == [.diff])
    context.cache(set)
    #expect(context.panels(nil) == [.limits, .work])
    #expect(context.extended(nil) == [.diff])

    let unset = try state(panels: .null, extended: .null)
    #expect(context.panels(unset) == ContextBox.allCases)
    #expect(context.extended(unset).isEmpty)
}

@Test func settingsSwitchesABoxsStartingModeInTheExtendedList() {
    #expect(ContextPreferences.toggled(.work, in: []) == .array([.string("work")]))
    #expect(ContextPreferences.toggled(.work, in: [.work, .diff]) == .array([.string("diff")]))
    #expect(
        ContextPreferences.toggled(.environment, in: [.diff])
            == .array([.string("diff"), .string("environment")]),
        "the boxes' order")
}

@Test func switchingABoxsModeChangesItInThatSessionAlone() {
    var modes = ContextBoxModes()
    #expect(modes.extended(.work, in: 1, defaults: [.diff]) == false, "the setting's mode until switched")
    #expect(modes.extended(.diff, in: 1, defaults: [.diff]))
    modes.toggle(.work, in: 1, defaults: [.diff])
    modes.toggle(.diff, in: 1, defaults: [.diff])
    #expect(modes.extended(.work, in: 1, defaults: [.diff]))
    #expect(modes.extended(.diff, in: 1, defaults: [.diff]) == false)
    #expect(modes.extended(.work, in: 2, defaults: [.diff]) == false, "another session keeps the setting's")
    #expect(modes.extended(.diff, in: 2, defaults: [.diff]))
    // A switched box keeps its session's mode when the setting changes; the others follow the setting.
    #expect(modes.extended(.work, in: 1, defaults: []))
    #expect(modes.extended(.environment, in: 1, defaults: [.environment]))
    modes.toggle(.work, in: 1, defaults: [])
    #expect(modes.extended(.work, in: 1, defaults: [.work]) == false, "switched back, it's the session's still")
}

/// A session's context with only `work` and `diff` set, as the daemon sends it.
private func context(work: JSON = .null, diff: JSON = .null) throws -> SessionContext {
    try JSON.object([
        "work": work, "diff": diff,
        "environment": .object([
            "mode": .object(["kind": .string("host")]), "clients": .array([]),
            "fnox": .object(["state": .string("off")]),
        ]),
    ]).decode(SessionContext.self)
}

/// A Work slice: the current item (with its plan, pull requests, and children), its branch row, and History.
private func work(
    plan: JSON = .null, pulls: [JSON] = [], children: [String] = [], current: Bool = true, history: Bool = false
) -> JSON {
    .object([
        "current": current
            ? .object([
                "item": .object(["title": .string("Fix it")]), "plan": plan, "pull_requests": .array(pulls),
                "children": .array(
                    children.map { .object(["title": .string("Child"), "progress": .string($0)]) }),
            ]) : .null,
        "branch": .object(["kind": .string("base"), "name": .string("main")]),
        "history": history
            ? .object([
                "items": .array([
                    .object(["title": .string("First"), "state": .string("open")]),
                    .object(["title": .string("Fix it"), "state": .string("current")]),
                ]),
                "tasks": .integer(2), "pull_requests": .integer(0),
            ]) : .null,
    ])
}

private func pull(_ number: Int, state: String?, checks: String? = nil) -> JSON {
    .object([
        "number": .integer(Int64(number)), "url": .string("https://example.com/\(number)"),
        "state": state.map(JSON.string) ?? .null, "checks": checks.map(JSON.string) ?? .null,
    ])
}

private func diff(listed: Int, files: Int, uncommitted: Int = 0, ahead: Int = 0, behind: Int = 0) -> JSON {
    .object([
        "base": .string("main"), "added": .integer(1), "removed": .integer(0), "files": .integer(Int64(files)),
        "uncommitted": .integer(Int64(uncommitted)), "ahead": .integer(Int64(ahead)),
        "behind": .integer(Int64(behind)),
        "listed": .array(
            (0..<listed).map { .object(["path": .string("f\($0)"), "added": .integer(1), "removed": .integer(0)]) }),
    ])
}

@Test func aBoxExtendsOnlyWhenItsExtendedFormShowsMore() throws {
    let bare = try context(work: work(pulls: [pull(1, state: "open")]), diff: diff(listed: 0, files: 0))
    #expect(!ContextBox.work.extends(in: bare), "one PR without checks, no plan: nothing more")
    #expect(!ContextBox.diff.extends(in: bare), "no files, no footer: nothing more")
    #expect(!ContextBox.limits.extends(in: bare), "Limits has no extended form")
    #expect(ContextBox.context.extends(in: bare) && ContextBox.environment.extends(in: bare), "always another form")
    #expect(!ContextBox.work.extends(in: try context()), "no work at all")

    #expect(ContextBox.work.extends(in: try context(work: work(plan: .string("https://example.com/plan")))))
    #expect(ContextBox.work.extends(in: try context(work: work(pulls: [pull(1, state: "open", checks: "passing")]))))
    let merged = try context(work: work(pulls: [pull(1, state: "open"), pull(2, state: "merged")]))
    #expect(!ContextBox.work.extends(in: merged), "every PR of the current item listed already, merged or not")
    let finished = try context(work: work(children: ["open", "done", "canceled"]))
    #expect(ContextBox.work.extends(in: finished), "finished children the default form leaves out")
    #expect(finished.work?.current?.collapsedChildren.map(\.progress) == [.open])
    #expect(!ContextBox.work.extends(in: try context(work: work(children: ["open", "open"]))), "every child listed")
    #expect(ContextBox.work.extends(in: try context(work: work(history: true))), "History's every item")
    #expect(!ContextBox.work.extends(in: try context(work: work(current: false))), "only the branch row")

    #expect(ContextBox.diff.extends(in: try context(diff: diff(listed: 2, files: 2))), "its files")
    #expect(ContextBox.diff.extends(in: try context(diff: diff(listed: 0, files: 0, uncommitted: 1))), "its footer")
    #expect(ContextBox.diff.extends(in: try context(diff: diff(listed: 0, files: 0, ahead: 2))), "commits ahead")
}
