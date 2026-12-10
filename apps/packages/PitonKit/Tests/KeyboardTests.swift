import Foundation
import Testing

@testable import PitonKit

private func chord(_ text: String) throws -> KeyChord { try KeyChord(parsing: text) }
private func seq(_ text: String) throws -> KeySequence { try KeySequence(parsing: text) }

private func wire(
    _ context: [String], device: String? = nil, overrides: Bool = false,
    _ bindings: [(String, KeymapBlockWire.BindingWire)]
) -> KeymapBlockWire {
    KeymapBlockWire(context: context, device: device, overrides: overrides, bindings: bindings)
}

/// A window block.
private func wire(
    device: String? = nil, overrides: Bool = false, _ bindings: [(String, KeymapBlockWire.BindingWire)]
) -> KeymapBlockWire {
    wire([], device: device, overrides: overrides, bindings)
}

private let window: [KeymapContext] = [.app]
private let list: [KeymapContext] = [.app, .sessionList]
private let conversation: [KeymapContext] = [.app, .conversation]

/// The names `[keyboard]` takes are the daemon's (fixture written by `fixtures` in cli/src/session/view.rs).
@Test func namesMatchTheDaemon() throws {
    let url = try #require(
        Bundle.module.url(forResource: "keyboard.json", withExtension: nil, subdirectory: "Fixtures"))
    struct Names: Decodable {
        let contexts: [String]
        let actions: [String]
        let modifiers: [String]
        let keys: [String]
    }
    let names = try JSONDecoder().decode(Names.self, from: Data(contentsOf: url))
    #expect(names.contexts == KeymapContext.allCases.filter { $0 != .app }.map(\.rawValue))
    #expect(names.actions == AppAction.allCases.map(\.rawValue))
    #expect(names.modifiers == Modifier.allCases.map(\.rawValue))
    #expect(names.keys == Key.allCases.map(\.rawValue))
}

@Test func chordsAndSequencesParse() throws {
    #expect(try chord("command+shift+k").description == "shift+command+k")
    #expect(try chord("Command+Shift+K").description == "shift+command+k")
    #expect(try chord("f12").description == "f12")
    #expect(try seq("command+j   u").description == "command+j u")
    #expect(throws: ChordError.empty) { try chord("") }
    #expect(throws: ChordError.unknownName("cmd")) { try chord("cmd+k") }
    #expect(throws: ChordError.repeatedModifier(.command)) { try chord("command+command+k") }
    #expect(throws: ChordError.missingKey) { try chord("shift+command") }
    #expect(throws: ChordError.keyNotLast("k")) { try chord("k+command") }
    #expect(throws: ChordError.emptySequence) { try seq("  ") }
    #expect(try chord("shift+command+delete").display() == "⇧⌘⌫")
    #expect(Key(usCharacter: "{") == .leftBracket)
}

/// The prompt box's keys run inside a box, a live session's (in its conversation) as a new session's, and nowhere else.
@Test func thePromptBoxKeysRunInABox() throws {
    let keymap = Keymap(file: [], device: .mac)
    let inBox: [KeymapContext] = [.app, .conversation, .prompt]
    let resolve = { (path: [KeymapContext], sequence: String) in
        keymap.resolve(try seq(sequence), on: path)
    }
    #expect(try resolve(inBox, "shift+command+m") == .action(.changeModel))
    #expect(try resolve(inBox, "shift+command+t") == .action(.changeThinking))
    #expect(try resolve(inBox, "shift+command+a") == .action(.attachImages))
    #expect(try resolve(conversation, "shift+command+m") != .action(.changeModel), "not outside the box")
    #expect(KeymapContext.prompt.path == inBox)
}

/// Esc closes the Inspector in its context, and only there; a kind inside it can take Esc in its own block.
@Test func escClosesTheInspector() throws {
    let keymap = Keymap(file: [], device: .mac)
    #expect(keymap.resolve(try seq("escape"), on: KeymapContext.inspector.path) == .action(.closeInspector))
    #expect(keymap.resolve(try seq("escape"), on: conversation) != .action(.closeInspector))
    #expect(KeymapContext.inspector.path == [.app, .inspector])
    #expect(AppAction.closeInspector.context == .inspector)
    // ⌘W is the window menu's on the Mac: no binding takes it (the window closes the Inspector before the keymap).
    #expect(ClientDevice.mac.reservedChords.contains(try chord("command+w")))
}

@Test func theDaemonsBlocksDecode() throws {
    let url = try #require(Bundle.module.url(forResource: "daemon.json", withExtension: nil, subdirectory: "Fixtures"))
    let message = try JSONDecoder().decode(JSON.self, from: Data(contentsOf: url))
    let state = try #require(message["state"]).decode(DaemonState.self)
    #expect(state.keyboardShortcuts.count == 2)
    let (first, unknown) = state.keyboardShortcuts[0].parsed()
    #expect(unknown.isEmpty)
    #expect(first?.bindings.contains { $0.0 == (try? seq("command+p")) && $0.1 == .off } == true)
    let second = try #require(state.keyboardShortcuts[1].parsed().block)
    #expect(second.context == [.sessionList] && second.device == .ipad && second.overrides)
    #expect(second.bindings.contains { $0.0 == (try? seq("command+j x")) && $0.1 == .action(.stopSession) })
}

/// Every default runs in its context, isn't reserved or a plain key where text is typed, and clashes with nothing, on
/// every device; every action is bound by default but Refresh Credentials, which clears secrets and restarts sessions
/// and has no key unless the user binds one.
@Test func theDefaultsAreValid() {
    for device in ClientDevice.allCases {
        let keymap = Keymap(file: [], device: device)
        for path in [window, list, conversation, KeymapContext.prompt.path, KeymapContext.inspector.path] {
            let clean = keymap.resolved(on: path).allSatisfy { $0.issues.isEmpty }
            #expect(clean, "\(device) \(path)")
        }
    }
    let bound = Set(
        Keymap.defaults.flatMap(\.bindings).compactMap { binding -> AppAction? in
            if case .action(let action) = binding.1 { return action }
            return nil
        })
    // Copy Inspected's default is ⌘C, the Edit menu's: reserved, so the window answers it, not a binding.
    #expect(bound == Set(AppAction.allCases).subtracting([.refreshCredentials, .copyInspected]))
}

@Test func precedenceIsDepthThenDeviceThenOrder() throws {
    let keymap = Keymap(
        file: [
            wire([("command+k", .action("command_palette")), ("command+p", .off)]),
            wire(device: "ipad", [("command+k", .action("new_session"))]),
            wire(["session_list"], [("command+k", .action("stop_session"))]),
            wire([("command+k", .action("stop_session"))]),
        ], device: .mac)
    // On the Mac the iPad block is gone; the later window block wins over the earlier one.
    #expect(keymap.resolve(try seq("command+k"), on: window) == .action(.stopSession))
    // The session list's own binding is deeper.
    #expect(keymap.resolve(try seq("command+k"), on: list) == .action(.stopSession))
    #expect(keymap.resolve(try seq("command+p"), on: window) == .off)
    let ipad = Keymap(file: keymap.file, device: .ipad)
    // A device block beats a later block without one.
    #expect(ipad.resolve(try seq("command+k"), on: window) == .action(.newSession))
    #expect(ipad.menuChord(for: .newSession, on: window) == (try chord("command+n")))
}

@Test func aDeeperFalseOrOverrideChangesTheMenu() throws {
    let keymap = Keymap(
        file: [
            wire(["conversation"], [("command+p", .off)]),
            wire(["conversation"], overrides: true, [("command+n", .action("command_palette"))]),
        ], device: .mac)
    #expect(keymap.menuChord(for: .commandPalette, on: window) == (try chord("command+p")))
    #expect(keymap.menuChord(for: .commandPalette, on: conversation) == (try chord("command+n")))
    #expect(keymap.menuChord(for: .newSession, on: conversation) == nil)
    #expect(keymap.resolve(try seq("command+p"), on: conversation) == .off)
}

@Test func contextsMatchInOrderNotAdjacent() {
    let block = KeymapBlock(context: [.conversation], bindings: [])
    #expect(block.depth(on: conversation) == 1)
    #expect(block.depth(on: list) == nil)
    #expect(KeymapBlock(bindings: []).depth(on: list) == 0)
}

@Test func issuesAreReported() throws {
    let keymap = Keymap(
        file: [
            wire([("j", .action("new_session")), ("command+c", .action("stop_session"))]),
            wire(["conversation"], [("command+k", .action("change_model"))]),
            wire(["session_list"], [("command+n", .action("next_session")), ("x", .action("stop_session"))]),
        ], device: .mac)
    func issues(_ sequence: String, _ path: [KeymapContext]) throws -> [KeymapIssue] {
        let wanted = try seq(sequence)
        return keymap.resolved(on: path).filter { $0.binding.sequence == wanted }.flatMap(\.issues)
    }
    #expect(try issues("j", window) == [.plainKey])
    #expect(try issues("command+c", window) == [.reserved])
    #expect(try issues("command+k", conversation) == [.outsideContext])
    // A user binding taking a default's key in a deeper context, without `override`: bound, with a warning.
    #expect(try issues("command+n", list) == [.unmarkedOverride(.newSession)])
    #expect(keymap.resolve(try seq("command+n"), on: list) == .action(.nextSession))
    // A plain key is fine where nothing types.
    #expect(try issues("x", list).isEmpty)
    #expect(keymap.resolve(try seq("j"), on: window) == .unbound)
}

@Test func aPrefixAndAnExactBindingClash() throws {
    let keymap = Keymap(
        file: [wire([("command+j", .action("new_session")), ("command+j u", .action("stop_session"))])],
        device: .mac)
    let entries = keymap.resolved(on: window)
    let lost = entries.filter { $0.issues.contains { if case .prefixClash = $0 { true } else { false } } }
    #expect(lost.count == 1)
    // The later one (the sequence) keeps it.
    #expect(keymap.resolve(try seq("command+j"), on: window) == .prefix)
}

@Test func theMatcherRunsWaitsAndCancels() throws {
    let keymap = Keymap(
        file: [
            wire(["conversation"], [("command+j u", .action("stop_session")), ("command+j h", .action("new_session"))])
        ],
        device: .mac)
    var matcher = SequenceMatcher()
    #expect(matcher.press(try chord("command+n"), keymap: keymap, path: window) == .run(.newSession))
    #expect(matcher.press(try chord("k"), keymap: keymap, path: window) == .passThrough)
    // A prefix waits, then completes.
    #expect(
        matcher.press(try chord("command+j"), keymap: keymap, path: conversation) == .pending([try chord("command+j")]))
    #expect(matcher.press(try chord("u"), keymap: keymap, path: conversation) == .run(.stopSession))
    // Esc cancels.
    _ = matcher.press(try chord("command+j"), keymap: keymap, path: conversation)
    #expect(matcher.press(KeyChord(.escape), keymap: keymap, path: conversation) == .cancelled)
    #expect(matcher.state == .idle)
    // A key that matches nothing cancels and is dropped, the same with any key typed while pending (iOS).
    _ = matcher.press(try chord("command+j"), keymap: keymap, path: conversation)
    #expect(matcher.press(try chord("z"), keymap: keymap, path: conversation) == .cancelled)
    _ = matcher.press(try chord("command+j"), keymap: keymap, path: conversation)
    #expect(matcher.press(try chord("command+n"), keymap: keymap, path: conversation) == .cancelled)
    // A focus change cancels.
    _ = matcher.press(try chord("command+j"), keymap: keymap, path: conversation)
    matcher.cancel()
    #expect(matcher.state == .idle)
    // Outside the conversation ⌘J isn't a prefix.
    #expect(matcher.press(try chord("command+j"), keymap: keymap, path: list) == .passThrough)
    // A winning false is swallowed, not passed on.
    let off = Keymap(file: [wire([("command+p", .off)])], device: .mac)
    #expect(matcher.press(try chord("command+p"), keymap: off, path: window) == .off)
}

@Test func aWriteIsCheckedForTheDevicesItCovers() throws {
    let keymap = Keymap(file: [wire(device: "mac", [("command+k", .action("command_palette"))])], device: .mac)
    // ⌘K in the window is checked against the contexts inside it: every selector's ⌘K (a row's actions) is there on
    // every device.
    #expect(
        keymap.check(try seq("command+k"), for: .newSession, in: .app, device: .ipad)
            == .conflict(.selectorActions, .selector, .ipad))
    #expect(
        keymap.check(try seq("command+k"), for: .newSession, in: .app, device: .mac)
            == .conflict(.commandPalette, .app, .mac))
    // ⌘J is free on the iPad.
    #expect(keymap.check(try seq("command+j"), for: .newSession, in: .app, device: .ipad) == .ok)
    #expect(
        keymap.check(try seq("command+p"), for: .newSession, in: .app, device: .ipad)
            == .conflict(.commandPalette, .app, .ipad))
    // ⌘E is reserved on the Mac only.
    #expect(keymap.check(try seq("command+e"), for: .newSession, in: .app, device: .ipad) == .ok)
    #expect(keymap.check(try seq("command+e"), for: .newSession, in: .app, device: nil) == .reserved(.mac))
    #expect(keymap.check(try seq("k"), for: .newSession, in: .app, device: nil) == .plainKey)
    #expect(keymap.check(try seq("j"), for: .nextSession, in: .sessionList, device: nil) == .ok)
    #expect(keymap.check(try seq("command+k"), for: .changeModel, in: .app, device: nil) == .outsideContext)
    // A prefix of another binding conflicts too, and siblings don't.
    #expect(
        keymap.check(try seq("command+n x"), for: .stopSession, in: .app, device: .mac)
            == .conflict(.newSession, .app, .mac))
    #expect(keymap.check(try seq("x"), for: .stopSession, in: .sessionList, device: nil) == .ok)
    // A binding added in the window is checked against deeper contexts too.
    let deeper = Keymap(file: [wire(["session_list"], [("command+j x", .action("stop_session"))])], device: .mac)
    #expect(
        deeper.check(try seq("command+j"), for: .newSession, in: .app, device: nil)
            == .conflict(.stopSession, .sessionList, .mac))
}

/// Removing a shortcut writes where the removal wins: Settings' own block loses the key; anything else gets `false` in
/// the binding's own context, for devices at least as specific as its block's.
@Test func aRemovalWins() throws {
    let file = [
        wire(device: "ipad", [("shift+command+n", .action("new_session"))]),
        wire(["session_list"], [("x", .action("stop_session"))]),
    ]
    let ipad = Keymap(file: file, device: .ipad)
    func binding(_ sequence: String, _ path: [KeymapContext]) throws -> ActiveBinding {
        let wanted = try seq(sequence)
        return try #require(ipad.active(on: path).first { $0.sequence == wanted })
    }
    // The iPad block's own key, removed with Applies to "every device": deleted from that block (ipad), not a `false`
    // in a block for every device, which would lose.
    let own = ipad.removal(of: try binding("shift+command+n", window), applyingTo: nil)
    #expect(own.device == .ipad && own.context == .app && own.change.binding == nil)
    // A deeper context's binding is removed in that context.
    let deeper = ipad.removal(of: try binding("x", list), applyingTo: nil)
    #expect(deeper.context == .sessionList && deeper.change.binding == nil)
    // A default is turned off, and the `false` wins once written.
    let builtIn = ipad.removal(of: try binding("command+p", window), applyingTo: .mobile)
    #expect(builtIn.change.binding == .off && builtIn.device == .mobile)
    let after = Keymap(file: file + [wire(device: "mobile", [("command+p", .off)])], device: .ipad)
    #expect(after.resolve(try seq("command+p"), on: window) == .off)
    // A binding from an `override` block after Settings' own block: the `false` goes in a new block at the end.
    let overridden = [
        wire(["conversation"], [("command+k", .action("stop_session"))]),
        wire(["conversation"], overrides: true, [("command+n", .action("command_palette"))]),
    ]
    let mac = Keymap(file: overridden, device: .mac)
    let fromOverride = try #require(
        mac.active(on: conversation).first { $0.sequence == (try? seq("command+n")) })
    let removal = mac.removal(of: fromOverride, applyingTo: nil)
    #expect(removal.change.binding == .off && removal.appendBlock && removal.context == .conversation)
    let removed = Keymap(file: overridden + [wire(["conversation"], [("command+n", .off)])], device: .mac)
    #expect(removed.resolve(try seq("command+n"), on: conversation) == .off)
}

/// Esc and ⌘W close the topmost modal, then the one below it; with none open they close nothing (⌘W then reaches the
/// window).
@MainActor @Test func escAndCommandWCloseTheTopmostModal() throws {
    #expect(ModalStack.closes(KeyChord(.escape)))
    #expect(ModalStack.closes(try chord("command+w")))
    #expect(!ModalStack.closes(try chord("shift+command+w")))
    #expect(!ModalStack.closes(try chord("w")))
    let stack = ModalStack()
    var closed: [String] = []
    let sheet = UUID()
    let question = UUID()
    stack.push(sheet) { closed.append("sheet") }
    stack.push(question) {
        closed.append("question")
        stack.remove(question)
    }
    #expect(stack.closeTop())
    #expect(closed == ["question"])
    #expect(stack.closeTop())
    #expect(closed == ["question", "sheet"])
    stack.remove(sheet)
    #expect(stack.isEmpty)
    #expect(!stack.closeTop())
}

@Test func availabilityFollowsThePath() {
    #expect(
        AppAction.available(on: window, device: .mac) == [
            .newSession, .newEmptySession, .newSessionFromTracker, .newSessionFromRecent, .renameSession, .stopSession,
            .refreshCredentials,
            .commandPalette, .switchSession, .nextSession, .previousSession,
        ])
    #expect(AppAction.available(on: [.app, .conversation, .prompt], device: .mac).contains(.changeModel))
    #expect(!AppAction.available(on: list, device: .mac).contains(.changeModel))
}

@Test func unknownNamesAreLeftOutAndListed() {
    let keymap = Keymap(
        file: [wire(["diff_review"], [("x", .action("new_session"))]), wire([("command+k", .action("fly"))])],
        device: .mac)
    #expect(keymap.unknown == ["context diff_review", "command+k = fly"])
    #expect(keymap.layers.count == Keymap.defaults.count + 1)
}

@Test func fuzzyMatchingRanksWordStartsAndRuns() {
    let titles = ["Previous Session", "Stop Session", "New Session", "Next Session"]
    #expect(FuzzyMatch.score("xyz", in: "New Session") == nil)
    #expect(FuzzyMatch.rank(titles, query: "ns", title: { $0 }).first == "New Session")
    #expect(FuzzyMatch.rank(titles, query: "session", title: { $0 }) == titles)
}

@Test func theCacheKeepsTheHostsBlocks() throws {
    let suite = "piton.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let url = try #require(Bundle.module.url(forResource: "daemon.json", withExtension: nil, subdirectory: "Fixtures"))
    let state = try #require(try JSONDecoder().decode(JSON.self, from: Data(contentsOf: url))["state"])
        .decode(DaemonState.self)
    let cache = KeymapCache(defaults: defaults)
    #expect(cache.blocks().isEmpty)
    cache.cache(state)
    #expect(cache.blocks() == state.keyboardShortcuts)
}

@Test func anEditRequestCarriesItsChanges() throws {
    let request = Request.keyboardEdit(
        context: [.sessionList], device: .ipad, newBlock: true,
        changes: [
            KeymapChange(try seq("j"), .action(.nextSession)), KeymapChange(try seq("x"), .off),
            KeymapChange(try seq("k"), nil),
        ])
    let json = request.json(id: "1")
    #expect(json["type"] == .string("keyboard.edit"))
    #expect(json["context"] == .array([.string("session_list")]))
    #expect(json["device"] == .string("ipad"))
    #expect(json["new_block"] == .bool(true))
    #expect(json["changes"]?[2]?["binding"] == .null)
    #expect(json["changes"]?[1]?["binding"] == .bool(false))
}

/// The new-session project row's action beyond the slots, an existing worker, is bound in every selector (it runs only
/// where the selected row has it); Esc isn't a binding (the selector's own: menu, step, close).
@Test func theExistingWorkerKeyResolvesInSelectors() throws {
    let path = KeymapContext.selector.path
    for device in ClientDevice.allCases {
        let keymap = Keymap(file: [], device: device)
        #expect(
            keymap.resolve(try seq("option+command+return"), on: path) == .action(.newSessionExistingWorker),
            "on \(device)")
        #expect(keymap.resolve(try seq("escape"), on: path) == .unbound)
    }
}

/// The prompt box sends on ↩ (a steer while the agent works) and follows up on ⌥↩, by default; ↩ binds nowhere else a
/// field types, and other plain keys stay refused in the box.
@Test func returnSendsFromTheBox() throws {
    let keymap = Keymap(file: [], device: .mac)
    let prompt: [KeymapContext] = [.app, .conversation, .prompt]
    #expect(keymap.resolve(try seq("return"), on: prompt) == .action(.steer))
    #expect(keymap.resolve(try seq("option+return"), on: prompt) == .action(.followUp))
    #expect(keymap.resolve(try seq("shift+return"), on: prompt) == .unbound, "⇧↩ breaks the line")
    #expect(keymap.resolved(on: prompt).flatMap(\.issues).isEmpty)
    #expect(
        keymap.check(try seq("return"), for: .followUp, in: .prompt, device: nil) == .conflict(.steer, .prompt, .mac))
    #expect(keymap.check(try seq("k"), for: .steer, in: .prompt, device: nil) == .plainKey)
    #expect(keymap.check(try seq("return"), for: .newSession, in: .conversation, device: nil) == .plainKey)
}

/// ↑ in the prompt box edits the queued message closest to it, by default; it's the one action whose key goes on to the
/// box (the caret) when it can't run.
@Test func upEditsTheLastQueuedMessage() throws {
    let keymap = Keymap(file: [], device: .mac)
    let prompt: [KeymapContext] = [.app, .conversation, .prompt]
    #expect(keymap.resolve(try seq("up"), on: prompt) == .action(.editQueued))
    #expect(keymap.resolve(try seq("up"), on: [.app, .conversation]) == .unbound, "only in the box")
    #expect(keymap.resolved(on: prompt).flatMap(\.issues).isEmpty)
    #expect(keymap.check(try seq("down"), for: .editQueued, in: .prompt, device: nil) == .ok)
    // Another action on ↑ in the box would take the caret's key: refused.
    #expect(keymap.check(try seq("up"), for: .changeModel, in: .prompt, device: nil) == .plainKey)
    #expect(AppAction.allCases.filter(\.passesThroughWhenUnavailable) == [.editQueued, .cancelEdit])
}

/// Esc in the prompt box cancels editing a queued message, by default; when no message is open, it goes on to the box.
@Test func escapeCancelsEditingAQueuedMessage() throws {
    let keymap = Keymap(file: [], device: .mac)
    let prompt: [KeymapContext] = [.app, .conversation, .prompt]
    #expect(keymap.resolve(try seq("escape"), on: prompt) == .action(.cancelEdit))
    #expect(keymap.resolve(try seq("escape"), on: [.app, .conversation]) == .unbound, "only in the box")
    #expect(keymap.resolved(on: prompt).flatMap(\.issues).isEmpty)
}
