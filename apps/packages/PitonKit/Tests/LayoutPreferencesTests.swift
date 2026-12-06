import Foundation
import Testing

@testable import PitonKit

private func setting(_ key: String, _ value: JSON, kind: String) -> JSON {
    .object([
        "key": .string(key),
        "scope": .string("client"),
        "value": value,
        "location": .object([
            "kind": .string("devices"), "sections": .object(["mac": value]), "section": .string("mac"),
        ]),
        "value_type": .object(["kind": .string(kind)]),
        "applies": .object(["kind": .string("live")]),
        "editable": .bool(true),
    ])
}

private func state(width: JSON, cards: JSON = .null) throws -> DaemonState {
    let json: JSON = .object([
        "version": .string("0.1.0 (abc)"),
        "host_id": .string("h"),
        "keep_awake": .bool(true),
        "awake": .bool(false),
        "sessions": .integer(0),
        "logging": .object(["policy": .object(["mode": .string("info")]), "default": .string("info")]),
        "settings_error": .null,
        "credential_refresh": .object(["state": .string("none")]),
        "keyboard_shortcuts": .array([]),
        "theme": .object(["error": .string("no theme"), "contrast": .array([]), "themes": .array([])]),
        "settings": .array([
            setting(LayoutPreferences.columnMaxWidthKey, width, kind: "integer"),
            setting(LayoutPreferences.sessionCardsKey, cards, kind: "text"),
        ]),
    ])
    return try json.decode(DaemonState.self)
}

@Test func theColumnWidthIsTheHostsThenTheCacheThenTheDefault() throws {
    let suite = "piton.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let layout = LayoutPreferences(defaults: defaults)
    let fallback = LayoutPreferences.defaultColumnMaxWidth

    // Offline before any host: the default.
    #expect(layout.columnMaxWidth(nil) == fallback)

    let set = try state(width: .integer(1200))
    #expect(layout.columnMaxWidth(set) == 1200)
    // Offline after: the host's last value.
    layout.cache(set)
    #expect(layout.columnMaxWidth(nil) == 1200)

    // The host unset it: the default, online and offline.
    let unset = try state(width: .null)
    #expect(layout.columnMaxWidth(unset) == fallback)
    layout.cache(unset)
    #expect(layout.columnMaxWidth(nil) == fallback)
}

@Test func clientPreferencesCacheTheLayoutToo() throws {
    let suite = "piton.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    ClientPreferences(defaults: defaults).cache(try state(width: .integer(960)))
    #expect(LayoutPreferences(defaults: defaults).columnMaxWidth(nil) == 960)
}

@Test func theSessionCardsAreTheHostsThenTheCacheThenNormal() throws {
    let suite = "piton.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let layout = LayoutPreferences(defaults: defaults)

    #expect(layout.sessionCards(nil) == .normal)
    let compact = try state(width: .null, cards: .string("compact"))
    #expect(layout.sessionCards(compact) == .compact)
    layout.cache(compact)
    #expect(layout.sessionCards(nil) == .compact)

    let unset = try state(width: .null)
    #expect(layout.sessionCards(unset) == .normal)
    layout.cache(unset)
    #expect(layout.sessionCards(nil) == .normal)
}
