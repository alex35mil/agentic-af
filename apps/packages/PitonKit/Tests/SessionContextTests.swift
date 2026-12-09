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
            .finished(status: "Done", pullRequest: .merged, changedAt: 1_793_000_000_000),
            .open(status: "In Review"), .current,
        ])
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
