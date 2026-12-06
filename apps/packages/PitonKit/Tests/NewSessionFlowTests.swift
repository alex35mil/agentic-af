import Foundation
import Testing

@testable import PitonKit

/// A project the fake host opens, its next step `next`.
private func opened(_ path: String, next: String, checkout: String? = nil) throws -> ProjectOpen {
    var nextJSON: [String: JSON] = ["step": .string(next)]
    if let checkout { nextJSON["checkout"] = .string(checkout) }
    return try JSON.object([
        "state": .string("ready"),
        "project": .object([
            "path": .string(path), "name": .string(URL(fileURLWithPath: path).lastPathComponent),
            "workflows": .string("ready"), "tracker": .string("available"), "next": .object(nextJSON),
        ]),
    ]).decode(ProjectOpen.self)
}

private func trustNeeded(_ path: String) throws -> ProjectOpen {
    try JSON.object([
        "state": .string("trust_needed"),
        "needed": .object([
            "source": .string(path), "grants": .array([.string("sandbox.presets \"rust\"")]), "added": .array([]),
            "resources": .object(["pi": .array([]), "mcp_servers": .array([])]),
        ]),
    ]).decode(ProjectOpen.self)
}

@MainActor
private final class Opened {
    var chosen: [ChosenPrompt] = []
    /// Each prompt as its session and text, the way most checks read it.
    var prompts: [(NewSession, String)] { chosen.map { ($0.session, $0.text) } }
    var decided: [TrustDecision] = []
}

@MainActor
private func steps(
    _ answer: @escaping @MainActor (String) throws -> ProjectOpen, _ log: Opened, startsOnProjects: Bool = true
) -> NewSessionFlow {
    NewSessionFlow(
        host: .init(
            open: { try answer($0) },
            decideTrust: { _, decision, _ in log.decided.append(decision) },
            workers: { _ in [] }),
        selected: "/p/app", startsOnProjects: startsOnProjects, open: { log.chosen.append($0) })
}

@Test @MainActor func continueGoesWhereTheHostSays() async throws {
    let log = Opened()
    let toTracker = steps({ try opened($0, next: "tracker") }, log)
    await toTracker.go(.next)
    guard case .tracker(let project)? = toTracker.step else {
        Issue.record("not the tracker step: \(String(describing: toTracker.step))")
        return
    }
    #expect(project.path == "/p/app")
    // An item's prompt opens in a new worker; Esc (back) returns to the projects with the project still selected.
    #expect(toTracker.back())
    #expect(toTracker.steps == [.project] && toTracker.selected == "/p/app")
    #expect(!toTracker.back(), "on the projects, back is the flow's close")

    let toSource = steps({ try opened($0, next: "prompt", checkout: "source") }, log)
    await toSource.go(.next)
    #expect(log.prompts.last?.0.checkout == .source)
    // ⌘↩ asks for a new worker whatever the host's next step is.
    await toSource.go(.prompt(.newWorker))
    #expect(log.prompts.last?.0.checkout == .newWorker)
}

/// New Empty Session: the host's prompt checkout when Continue would open a prompt, a new worker when it would list the
/// tracker; never the tracker step.
@Test @MainActor func anEmptyPromptOpensWhereContinueWouldPrompt() async throws {
    let log = Opened()
    let source = steps({ try opened($0, next: "prompt", checkout: "source") }, log)
    await source.go(.emptyPrompt)
    #expect(log.prompts.last?.0.checkout == .source && log.prompts.last?.1 == "")
    let tracked = steps({ try opened($0, next: "tracker") }, log)
    await tracked.go(.emptyPrompt)
    #expect(tracked.steps == [.project])
    #expect(log.prompts.last?.0.checkout == .newWorker && log.prompts.count == 2)
}

@Test @MainActor func trustIsAskedBeforeAnythingElse() async throws {
    let log = Opened()
    var trusted = false
    let flow = steps({ trusted ? try opened($0, next: "tracker") : try trustNeeded($0) }, log)
    await flow.go(.next)
    guard case .trust(let project, _)? = flow.step else {
        Issue.record("not the trust question: \(flow.step)")
        return
    }
    #expect(project == "/p/app")
    #expect(log.prompts.isEmpty, "no prompt before the decision")
    // Cancelled: back to the projects, nothing decided.
    await flow.answered(nil)
    #expect(flow.steps == [.project] && log.decided.isEmpty)
    // Decided: the flow goes on where it was going.
    await flow.go(.next)
    trusted = true
    await flow.answered(.trusted)
    #expect(log.decided == [.trusted])
    if case .tracker? = flow.step {} else { Issue.record("not on to the tracker: \(String(describing: flow.step))") }
}

/// A flow that skipped ahead to the project on screen (⌥⌘N) has that project's step as its root: Esc there closes it,
/// never showing the projects it skipped.
@Test @MainActor func aFlowThatSkippedTheProjectsClosesFromItsFirstStep() async throws {
    let log = Opened()
    let flow = steps({ try opened($0, next: "tracker") }, log, startsOnProjects: false)
    #expect(flow.steps.isEmpty, "nothing shown while the project opens")
    await flow.go(.next)
    guard case .tracker? = flow.step else {
        Issue.record("not the tracker step: \(String(describing: flow.step))")
        return
    }
    #expect(!flow.back(), "the root: Esc closes the flow")
    // Change Project: the projects over the tracker step; back returns to it.
    flow.changeProject()
    #expect(flow.step == .project && flow.steps.count == 2)
    // Another project chosen there: its tracker over the projects; back goes the way the user came.
    flow.selected = "/p/site"
    await flow.go(.next)
    guard case .tracker(let site)? = flow.step else {
        Issue.record("not the second tracker step: \(String(describing: flow.step))")
        return
    }
    #expect(site.path == "/p/site")
    #expect(flow.back() && flow.step == .project)
    #expect(flow.back())
    if case .tracker(let app)? = flow.step { #expect(app.path == "/p/app") } else { Issue.record("not back on app") }
    #expect(!flow.back())
}

/// Cancelling the trust question of a flow that skipped the projects leaves nothing to show: the flow closes, the
/// projects never appear.
@Test @MainActor func cancellingTrustOnASkippedToProjectClosesTheFlow() async throws {
    let log = Opened()
    let flow = steps({ try trustNeeded($0) }, log, startsOnProjects: false)
    await flow.go(.next)
    guard case .trust? = flow.step else {
        Issue.record("not the trust question: \(String(describing: flow.step))")
        return
    }
    await flow.answered(nil)
    #expect(flow.steps.isEmpty, "no step left: the flow closes")
    #expect(log.chosen.isEmpty && log.decided.isEmpty)
}

/// The workers step as a flow's root (it skipped ahead to the project on screen): Esc there closes the flow.
@Test @MainActor func aWorkersRootClosesTheFlow() async throws {
    let log = Opened()
    let flow = steps({ try opened($0, next: "tracker") }, log, startsOnProjects: false)
    await flow.go(.existingWorker)
    guard case .workers? = flow.step else {
        Issue.record("not the workers step: \(String(describing: flow.step))")
        return
    }
    #expect(!flow.back(), "the root: Esc closes the flow")
    #expect(flow.steps.count == 1)
}

/// A flow that skipped the projects and failed to open its project shows the failure on the projects.
@Test @MainActor func aFailedOpeningShowsTheProjects() async throws {
    let log = Opened()
    struct Refused: Error {}
    let flow = steps({ _ in throw Refused() }, log, startsOnProjects: false)
    await flow.go(.next)
    #expect(flow.steps == [.project] && flow.error != nil)
}

@Test @MainActor func anItemOpensItsPromptInANewWorker() async throws {
    let log = Opened()
    let flow = steps({ try opened($0, next: "tracker") }, log)
    await flow.go(.next)
    let item = try JSON.object([
        "id": .string("github:o/r#12"), "reference": .string("#12"), "title": .string("Fix login"),
        "url": .string("u"), "kind": .object(["kind": .string("unclassified")]),
        "status": .object(["state": .string("unset")]), "created_at": .string("t"),
        "prompt": .string("#12 Fix login "),
    ]).decode(TrackerItem.self)
    flow.chose(item: item, sending: .now)
    let (session, text) = try #require(log.prompts.last)
    #expect(session.checkout == .newWorker)
    #expect(session.item?.reference == "#12")
    #expect(text == "#12 Fix login ", "the host's prompt, as is")
    #expect(log.chosen.last?.sending == .now, "Start sends it at once")
    // Edit Prompt: the same prompt, sent when the user submits it.
    flow.chose(item: item, sending: .afterEditing)
    #expect(log.chosen.last?.sending == .afterEditing && log.chosen.last?.text == "#12 Fix login ")
    // An empty prompt is never sent at once: there's nothing to send.
    flow.emptyPrompt()
    #expect(log.chosen.last?.sending == .afterEditing)
}

/// On the tracker step, a new session in an item's worker: an empty prompt in that worker.
@Test @MainActor func aNewSessionInAnItemsWorker() async throws {
    let log = Opened()
    let flow = steps({ try opened($0, next: "tracker") }, log)
    await flow.go(.next)
    flow.newSession(inWorker: "12-fix-login")
    let (session, text) = try #require(log.prompts.last)
    #expect(session.checkout == .worker("12-fix-login") && session.item == nil && text == "")
}

/// On the tracker step, an empty session instead of an item: where New Empty Session puts it (a new worker, since the
/// project lists a tracker).
@Test @MainActor func anEmptySessionFromTheTrackerStep() async throws {
    let log = Opened()
    let flow = steps({ try opened($0, next: "tracker") }, log)
    await flow.go(.next)
    flow.emptyPrompt()
    let (session, text) = try #require(log.prompts.last)
    #expect(session.checkout == .newWorker && session.item == nil && text == "")
}

/// The flow closed (Esc) while the host was still answering an opening: nothing opens, and no question is asked.
@Test @MainActor func closingWhileAnOpeningIsInFlightOpensNothing() async throws {
    let log = Opened()
    var flow: NewSessionFlow!
    flow = NewSessionFlow(
        host: .init(
            open: { path in
                // The user closes the flow while the host is answering.
                flow.close()
                return try opened(path, next: "prompt", checkout: "source")
            },
            decideTrust: { _, _, _ in }, workers: { _ in [] }),
        selected: "/p/app", open: { log.chosen.append($0) })
    await flow.go(.next)
    #expect(log.chosen.isEmpty, "no prompt after the close")
    #expect(flow.steps == [.project])
    // A trust question arriving late isn't asked either.
    var asking: NewSessionFlow!
    asking = NewSessionFlow(
        host: .init(
            open: { path in
                asking.close()
                return try trustNeeded(path)
            },
            decideTrust: { _, _, _ in }, workers: { _ in [] }),
        selected: "/p/app", open: { log.chosen.append($0) })
    await asking.go(.next)
    #expect(asking.steps == [.project])
}
