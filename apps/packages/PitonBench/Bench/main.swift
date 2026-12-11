import AppKit
import Foundation
import PitonBenchFixture
import PitonKit

// piton-bench: what showing a long conversation costs the Mac app (docs/development.md, "Measuring the conversation").
// It opens the app's window on a fixed conversation that a fake daemon serves (`FakeDaemon`, `LongConversation`), takes
// it through each `Phase`, and reports the process's CPU and the main thread's busy time in each, as the median of
// several runs. Each run is a fresh process, so every run starts from the same state.
//
//   piton-bench [--runs N] [--json PATH] [--commit REV] [--screenshots DIR] [--items N] [--paging entries|items]
//               [--phase NAME]...
//
// `--phase` measures only the named phases (repeat it for several), with the phases each builds on run unmeasured first.
//
// `--paging items` cuts windows and pages by raw items, as the daemon did before #624, for before numbers.
//
// `--screenshots` saves the window as each phase starts and ends measuring (the first run's), to check what was measured.
//
// `mise run apps:bench` builds it (release) and runs it.

/// What the conversation does while it's measured, in this order.
enum Phase: String, CaseIterable {
    /// Every item finished, nothing changes.
    case idle
    /// The last agent message thinking: only the run line's spinner animates, saying "· thinking".
    case thinking
    /// A tool call running, with nothing arriving: the run line's spinner, the block's edge light, and its timer tick.
    case working
    /// Text deltas at 30 a second into a new agent message, then a tool call starting, with its output's preview
    /// growing 10 times a second. The conversation follows its end.
    case streaming
    /// The user's wheel scrolls the conversation 6,000 points up at 60 Hz, then back down to its end.
    case scrolling
    /// The connection drops; while the app is away the conversation goes on for 2,000 changes (turns streaming text and
    /// running tools), then the app reconnects and catches up. Measured until it has every change, and 1 s after.
    case returning
    /// ⌥↑ to a short second session and ⌥↓ back to the conversation, five times. Measured from each switch back until
    /// the conversation shows.
    case switching
    /// The user's wheel scrolls to the top of the conversation, where older history loads: four pages, each one landing
    /// while the conversation is at rest. Measured over the whole phase; also how far each landing moved what was shown.
    case loading
    /// ⌥↑ twice, to a busy session opened for the first time: 300 items of turns, then one run of 300 tool calls. Measured
    /// from the second key until the conversation shows, and the `conversation.history` requests it made by 3 s after.
    case opening
    /// Back to the conversation, then four times: the wheel scrolls it up (800, 3,000, 8,000, 20,000 points), ⌥↑ to the short
    /// session and ⌥↓ back. Also how far what shows on return moved from what showed when left, the largest of the four.
    case restoring
}

extension Phase {
    /// The phases this one builds on: what they leave behind (an item it changes, the session on screen) is where it
    /// starts.
    var requires: [Phase] {
        switch self {
        case .idle, .thinking, .returning, .switching, .loading, .opening: []
        case .working: [.thinking]
        case .streaming: [.thinking, .working]
        case .scrolling: [.thinking, .working, .streaming]
        // It starts from the busy session the opening phase leaves on screen.
        case .restoring: [.opening]
        }
    }

    /// Every phase to run for `measured`, in the bench's order: each one and what it requires.
    static func run(measuring measured: [Phase]) -> [Phase] {
        let needed = Set(measured.flatMap { [$0] + $0.requires })
        return allCases.filter(needed.contains)
    }
}

/// How long the conversation settles before a phase is measured, and how long it's measured.
let settle = Duration.seconds(2)
let measured = 5.0

/// One run: the window, the daemon, and every phase, measured in order.
@MainActor
struct Run {
    let mainThread: thread_act_t
    let items: Int
    let paging: Paging
    /// The conversation's prompt box holds a few lines (`--draft`), as a user mid-message has it.
    let draft: Bool
    /// The phases to measure.
    let phases: [Phase]
    let screenshots: URL?

    func measure() async throws -> Measurement {
        let conversation = LongConversation(count: items, older: Script.older)
        let daemon = try FakeDaemon(
            sessions: [
                BenchSession(
                    key: LongConversation.session, title: LongConversation.title,
                    items: conversation.older + conversation.items, paging: paging, window: conversation.items.count,
                    draft: draft ? LongConversation.draft : nil),
                BenchSession(key: Script.other, title: "Another session", items: LongConversation(count: 3).items),
                BenchSession(key: Script.busy, title: "A busy session", items: LongConversation.busy(), paging: paging),
            ]
                + Script.reading.map { key in
                    BenchSession(
                        key: key, title: "Reading \(key)", items: conversation.items, paging: paging,
                        window: conversation.items.count)
                })
        let store = Store(
            endpoint: .remote(url: try await daemon.start()), client: "piton-bench", device: .mac, unsent: .memory)
        store.start()
        let window = BenchWindow(store: store, session: LongConversation.session)
        await daemon.watched()
        // The opening conversation shows within 1 s of its snapshot; its items measure themselves meanwhile.
        try await Task.sleep(for: .seconds(3))
        let script = Script(base: conversation.nextID)
        var measurement = Measurement()
        for phase in Phase.run(measuring: phases) {
            // A switch makes a new scroll view: the phase takes the one on screen.
            guard let scroller = window.conversationScroller() else { throw BenchError.noConversation }
            script.enter(phase, daemon)
            try await Task.sleep(for: settle)
            // A prerequisite of a measured phase runs for what it leaves behind, unmeasured.
            guard phases.contains(phase) else {
                _ = try await script.run(phase, daemon, store, window, scroller, mainThread)
                continue
            }
            window.screenshot(to: screenshots, "\(phase.rawValue)-start")
            let start = Usage.now(main: mainThread)
            let outcome = try await script.run(phase, daemon, store, window, scroller, mainThread)
            measurement.costs[phase.rawValue] = Usage.now(main: mainThread).cost(since: start)
            switch outcome {
            case .measured: break
            case .returned(let returns): measurement.returns[phase.rawValue] = returns
            case .landed(let moved): measurement.landings[phase.rawValue] = moved
            case .opened(let opening): measurement.openings[phase.rawValue] = opening
            case .restored(let moved, let seconds):
                measurement.landings[phase.rawValue] = moved
                measurement.restores[phase.rawValue] = seconds
            }
            // A display that slept meanwhile drew nothing: the phase measured less than it costs.
            guard window.window.occlusionState.contains(.visible), CGDisplayIsAsleep(CGMainDisplayID()) == 0 else {
                throw BenchError.notDrawn(phase.rawValue)
            }
            if phase == .scrolling {
                FileHandle.standardError.write(
                    Data("piton-bench: scrolled back to y=\(Int(scroller.contentView.bounds.origin.y))\n".utf8))
            }
            window.screenshot(to: screenshots, "\(phase.rawValue)-end")
        }
        return measurement
    }
}

/// What one run measured: each phase's cost, how long the return phases took to show the conversation, and how far
/// loading earlier history moved what was shown.
struct Measurement: Codable {
    var costs: [String: Cost] = [:]
    var returns: [String: Return] = [:]
    var landings: [String: Double] = [:]
    var openings: [String: Opening] = [:]
    /// Seconds from the key until a return to a reading spot showed, the median of a phase's returns.
    var restores: [String: Double] = [:]
}

/// A session opened for the first time: how long until it showed, and how many history pages it asked for.
struct Opening: Codable {
    var seconds: Double
    /// `conversation.history` requests from the key until 3 s after it showed.
    var pages: Double
}

/// What a phase measured besides its cost.
enum Outcome {
    case measured
    case returned(Return)
    /// Points the conversation's shown content moved as a page of older items landed, the largest of the phase's pages;
    /// the conversation's visible height when it moved out of view.
    case landed(Double)
    case opened(Opening)
    /// The largest shift of a phase's returns to a reading spot, and the median seconds from the key until it showed.
    case restored(moved: Double, seconds: Double)
}

/// A return to the conversation: how long it took to show it current, and how far short of its end it first showed.
struct Return: Codable {
    /// Seconds from the return (the resume reaching the daemon, the switch's key) until the conversation shows current;
    /// the median of a phase's returns.
    var seconds: Double
    /// Points between where the conversation first showed and its end, the largest of a phase's returns.
    var short: Double
    /// Millions of instructions the process retired over the same time, the median of a phase's returns.
    var instructions: Double
}

/// The changes each phase makes, after the conversation's items. Ids follow the conversation's: `base` is the first free one.
struct Script {
    let base: Int
    /// The agent message that thinks, then responds with a tool call.
    var thinker: Int { base }
    /// The thinker's tool call.
    var firstTool: Int { base + 1 }
    /// The agent message that streams, then calls a tool.
    var streamer: Int { base + 2 }
    var secondTool: Int { base + 3 }
    let thinking = "Let me look at how the conversation lays out its items before changing them."
    let first = LongConversation.ToolCall.bash(id: "bench-1", lines: 40)
    let second = LongConversation.ToolCall.bash(id: "bench-2", lines: 40)

    /// The short second session the switching phase goes to: listed above the conversation (keys order the list, newest
    /// first), so ⌥↑ goes to it and ⌥↓ back.
    static let other: SessionKey = LongConversation.session + 1
    /// The busy session the opening phase opens: listed above the short one.
    static let busy: SessionKey = LongConversation.session + 2
    /// How far up the restoring phase leaves each of its sessions, in points. Every return finds the app keeping the
    /// session's history; a return after it was let go isn't measured here.
    static let distances = [800, 3000, 8000, 20000]
    /// The restoring phase's sessions, one per distance, listed above the busy one in order.
    static let reading: [SessionKey] = distances.indices.map { busy + 1 + SessionKey($0) }
    /// Older items before the conversation's window, for the loading phase: enough for its four pages by entries (about
    /// 125 items each in this conversation) or by items (50).
    static let older = 1000
    /// The pages the loading phase lands.
    static let pages = 4

    /// What starts the phase: changes made before it settles, which aren't measured.
    func enter(_ phase: Phase, _ daemon: FakeDaemon) {
        switch phase {
        case .idle, .returning, .switching, .opening, .restoring:
            break
        case .loading:
            daemon.holdHistory()
        case .thinking:
            daemon.apply([
                append(
                    LongConversation.assistant(id: thinker, thinking: thinking, text: nil, calls: [], streaming: true))
            ])
            daemon.set(status: .working, doing: .object(["type": .string("thinking")]))
        case .working:
            daemon.apply([
                replace(
                    LongConversation.assistant(
                        id: thinker, thinking: thinking, text: "Running the tests.", calls: [first], streaming: true)),
                append(first.item(id: firstTool, message: thinker, status: .running(preview: lines(first.output, 5)))),
            ])
            daemon.set(status: .working, doing: .object(["type": .string("tool"), "name": .string("bash")]))
        case .streaming:
            daemon.apply([
                replace(first.item(id: firstTool, message: thinker, status: .finished)),
                replace(
                    LongConversation.assistant(
                        id: thinker, thinking: thinking, text: "Running the tests.", calls: [first], streaming: false)),
                append(LongConversation.assistant(id: streamer, text: "", calls: [], streaming: true)),
            ])
        case .scrolling:
            daemon.apply([replace(second.item(id: secondTool, message: streamer, status: .finished))])
            daemon.set(status: .idle)
        }
    }

    /// The measured part of the phase; a return phase says how its returns went.
    @MainActor
    func run(
        _ phase: Phase, _ daemon: FakeDaemon, _ store: Store, _ window: BenchWindow, _ scroller: NSScrollView,
        _ mainThread: thread_act_t
    ) async throws -> Outcome {
        switch phase {
        case .idle, .thinking, .working:
            try await Task.sleep(for: .seconds(measured))
            return .measured
        case .streaming:
            daemon.stream(streaming())
            try await Task.sleep(for: .seconds(measured))
            return .measured
        case .scrolling:
            let from = scroller.contentView.bounds.origin.y
            await window.scroll(scroller, delta: 40, frames: 150)
            let top = scroller.contentView.bounds.origin.y
            await window.scroll(scroller, delta: -40, frames: 150)
            // A wheel that didn't move the conversation measured nothing: fail rather than report it.
            guard from - top > 3000 else { throw BenchError.didNotScroll(from: Int(from), to: Int(top)) }
            return .measured
        case .loading:
            var moved: Double = 0
            for _ in 0..<Self.pages {
                // Up until a page is asked for: the conversation asks near its top. A conversation that doesn't load
                // by itself (a "Load earlier" button) gets the request the button would make, once at the top.
                let deadline = ContinuousClock.now + .seconds(20)
                while await daemon.heldHistory() == 0 {
                    guard ContinuousClock.now < deadline else { throw BenchError.noHistoryRequest }
                    await window.scroll(scroller, delta: 200, frames: 20)
                    try await Task.sleep(for: .milliseconds(300))
                    if scroller.contentView.bounds.origin.y + scroller.contentInsets.top < 1,
                        await daemon.heldHistory() == 0
                    {
                        Task { await store.loadEarlier(LongConversation.session) }
                        try await Task.sleep(for: .milliseconds(200))
                    }
                }
                // At rest, then the page lands: what was shown should stay where it was.
                try await Task.sleep(for: .milliseconds(600))
                let before = window.rows(scroller)
                daemon.releaseHistory()
                try await Task.sleep(for: .milliseconds(800))
                moved = max(moved, window.shift(from: before, to: window.rows(scroller)))
            }
            return .landed(moved)
        case .returning:
            let before = Usage.now(main: mainThread)
            let target = await daemon.drop(then: away())
            let session = LongConversation.session
            let deadline = ContinuousClock.now + .seconds(60)
            while store.models[session]?.seq != target {
                guard ContinuousClock.now < deadline else { throw BenchError.notCaughtUp(phase.rawValue) }
                try await Task.sleep(for: .milliseconds(5))
            }
            let caughtUp = Usage.now(main: mainThread)
            guard let resumed = await daemon.lastResume() else { throw BenchError.notCaughtUp(phase.rawValue) }
            let first = scroller.contentView.bounds.origin.y
            // What drawing the caught-up conversation costs too.
            try await Task.sleep(for: .seconds(1))
            let short = abs(window.conversationScroller().map { $0.contentView.bounds.origin.y - first } ?? 0)
            return .returned(
                Return(
                    seconds: resumed.seconds(to: caughtUp.wall), short: short,
                    instructions: caughtUp.instructions(since: before)))
        case .switching:
            var seconds: [Double] = []
            var instructions: [Double] = []
            var short: Double = 0
            var current = scroller
            for _ in 0..<5 {
                window.press(.up)
                current = try await window.waitShown(after: current, phase: phase.rawValue).scroller
                try await Task.sleep(for: .milliseconds(500))
                let pressed = Usage.now(main: mainThread)
                window.press(.down)
                let shown = try await window.waitShown(after: current, phase: phase.rawValue)
                current = shown.scroller
                seconds.append(pressed.wall.seconds(to: shown.at))
                instructions.append(Usage.now(main: mainThread).instructions(since: pressed))
                short = max(short, shown.short)
                try await Task.sleep(for: .milliseconds(500))
            }
            return .returned(
                Return(
                    seconds: seconds.sorted()[seconds.count / 2], short: short,
                    instructions: instructions.sorted()[instructions.count / 2]))
        case .opening:
            window.press(.up)
            let other = try await window.waitShown(after: scroller, phase: phase.rawValue).scroller
            try await Task.sleep(for: .milliseconds(500))
            let pressed = ContinuousClock.now
            window.press(.up)
            let shown = try await window.waitShown(after: other, phase: phase.rawValue)
            // Auto-load fills the screen meanwhile; waitShown already waited 1 s of it.
            try await Task.sleep(for: .seconds(2))
            return .opened(
                Opening(
                    seconds: pressed.seconds(to: shown.at),
                    pages: Double(await daemon.historyRequests(Self.busy))))
        case .restoring:
            // Each distance in a session of its own, opened fresh (`Script.reading`): one the earlier phases scrolled
            // through has its rows measured, and a return to it lands whatever the opening does. From the busy session
            // (the opening phase's), ⌥↑ to the first; ⌥↓ to the one below and ⌥↑ back is the return.
            var current = scroller
            var moved: Double = 0
            var seconds: [Double] = []
            for up in Self.distances {
                window.press(.up)
                current = try await window.waitShown(after: current, phase: phase.rawValue).scroller
                try await Task.sleep(for: .seconds(1))
                var left = up
                while left > 0 {
                    let step = min(left, 1200)
                    await window.scroll(current, delta: 40, frames: step / 40)
                    left -= step
                    try await Task.sleep(for: .milliseconds(400))
                }
                try await Task.sleep(for: .seconds(1))
                let before = window.rows(current)
                window.press(.down)
                current = try await window.waitShown(after: current, phase: phase.rawValue).scroller
                try await Task.sleep(for: .milliseconds(400))
                let pressed = ContinuousClock.now
                window.press(.up)
                let back = try await window.waitShown(after: current, phase: phase.rawValue)
                current = back.scroller
                seconds.append(pressed.seconds(to: back.at))
                moved = max(moved, window.shift(from: before, to: window.rows(current)))
            }
            return .restored(moved: moved, seconds: seconds.sorted()[seconds.count / 2])
        }
    }

    /// What happens while the app is away: 20 turns, each an agent message streaming 60 text deltas, then calling four
    /// tools, each running with its output's preview growing 4 times before it finishes, and the session's state
    /// changing as it works. About 2,000 changes. Ids follow the streaming phase's.
    private func away() -> [JSON] {
        var changes: [JSON] = []
        var id = secondTool + 1
        let deltas = Words.deltas(60)
        for turn in 0..<20 {
            let message = id
            id += 1
            changes.append(append(LongConversation.assistant(id: message, text: "", calls: [], streaming: true)))
            changes += deltas.map { text in
                .object([
                    "op": .string("delta"), "item": .integer(Int64(message)), "index": .integer(0),
                    "field": .string("text"), "text": .string(text),
                ])
            }
            let calls = (0..<4).map { LongConversation.ToolCall.bash(id: "away-\(turn)-\($0)", lines: 40) }
            let text = deltas.joined()
            changes.append(
                replace(LongConversation.assistant(id: message, text: text, calls: calls, streaming: false)))
            for call in calls {
                let tool = id
                id += 1
                changes.append(append(call.item(id: tool, message: message, status: .pending)))
                for step in 1...4 {
                    changes.append(
                        replace(
                            call.item(
                                id: tool, message: message, status: .running(preview: lines(call.output, step * 10)))))
                }
                changes.append(replace(call.item(id: tool, message: message, status: .finished)))
            }
        }
        changes.append(.object(["op": .string("state"), "state": LongConversation.state(status: .idle)]))
        return changes
    }

    /// Half the phase: deltas at 30 a second. The other half: the message calls a tool, which runs with its preview
    /// growing 10 times a second.
    private func streaming() -> [(at: Double, change: JSON)] {
        let half = measured / 2
        let deltas = Words.deltas(Int(half * 30))
        var changes: [(at: Double, change: JSON)] = deltas.enumerated().map { index, text in
            (
                Double(index) / 30,
                .object([
                    "op": .string("delta"), "item": .integer(Int64(streamer)), "index": .integer(0),
                    "field": .string("text"), "text": .string(text),
                ])
            )
        }
        let text = deltas.joined()
        changes += [
            (half, replace(LongConversation.assistant(id: streamer, text: text, calls: [second], streaming: true))),
            (half, append(second.item(id: secondTool, message: streamer, status: .pending))),
            (
                half,
                replace(LongConversation.assistant(id: streamer, text: text, calls: [second], streaming: false))
            ),
        ]
        let updates = Int(half * 10)
        changes += (1...updates).map { update in
            (
                half + Double(update) / 10,
                replace(
                    second.item(
                        id: secondTool, message: streamer,
                        status: .running(preview: lines(second.output, update * 40 / updates))))
            )
        }
        return changes
    }

    private func lines(_ text: String, _ count: Int) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).prefix(count).joined(separator: "\n")
    }

    private func append(_ item: JSON) -> JSON { .object(["op": .string("append"), "item": item]) }
    private func replace(_ item: JSON) -> JSON { .object(["op": .string("replace"), "item": item]) }
}

enum BenchError: Error, CustomStringConvertible {
    case noConversation
    case didNotScroll(from: Int, to: Int)
    case notDrawn(String)
    case runFailed(Int32)
    case badOutput
    case notCaughtUp(String)
    case notShown(String)
    case noHistoryRequest

    var description: String {
        switch self {
        case .noConversation: "the window shows no conversation scroll view"
        case .didNotScroll(let from, let to):
            "the wheel didn't scroll the conversation (y \(from) to \(to)); is the display awake?"
        case .notDrawn(let phase): "the window wasn't on a lit display during \(phase): wake it, then run again"
        case .runFailed(let status): "a run exited with status \(status)"
        case .badOutput: "a run printed no costs"
        case .notCaughtUp(let phase): "the conversation didn't catch up within 60 s during \(phase)"
        case .notShown(let phase): "a switch didn't show its session within 10 s during \(phase)"
        case .noHistoryRequest: "the conversation didn't ask for older history within 20 s of scrolling to its top"
        }
    }
}

// MARK: Runs and the report

/// The command line.
struct Options {
    var runs = 3
    var json: String?
    var commit = "unknown"
    var screenshots: String?
    /// The conversation's length: the daemon's largest window by default.
    var items = 200
    /// How the fake daemon cuts windows and pages: by entries (the daemon's), or by items (before #624).
    var paging = Paging.entries
    /// The phases to measure (`--phase`, repeated); every phase by default. Each runs with the phases it requires.
    var phases: [Phase] = []
    /// One run in this process, its costs printed as JSON: what the parent starts each run as.
    var single = false
    /// The conversation's prompt box holds a few lines of text while it's measured.
    var draft = false

    init(_ arguments: [String]) {
        var rest = arguments.makeIterator()
        while let argument = rest.next() {
            switch argument {
            case "--runs": runs = rest.next().flatMap(Int.init).map { max($0, 1) } ?? runs
            case "--json": json = rest.next()
            case "--commit": commit = rest.next() ?? commit
            case "--screenshots": screenshots = rest.next()
            case "--items": items = rest.next().flatMap(Int.init).map { max($0, 10) } ?? items
            case "--phase":
                guard let value = rest.next().flatMap(Phase.init(rawValue:)) else {
                    let names = Phase.allCases.map(\.rawValue).joined(separator: ", ")
                    FileHandle.standardError.write(Data("piton-bench: --phase takes one of \(names)\n".utf8))
                    exit(2)
                }
                phases.append(value)
            case "--paging":
                guard let value = rest.next().flatMap(Paging.init(rawValue:)) else {
                    FileHandle.standardError.write(Data("piton-bench: --paging takes entries or items\n".utf8))
                    exit(2)
                }
                paging = value
            case "--run": single = true
            case "--draft": draft = true
            default:
                FileHandle.standardError.write(Data("piton-bench: unknown argument \(argument)\n".utf8))
                exit(2)
            }
        }
    }
}

/// Runs the bench `runs` times, each in its own process, and reports each phase's median.
func report(_ options: Options) throws {
    var runs: [Measurement] = []
    for index in 1...options.runs {
        FileHandle.standardError.write(Data("piton-bench: run \(index)/\(options.runs)…\n".utf8))
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments =
            ["--run", "--items", "\(options.items)", "--paging", options.paging.rawValue]
            + options.phases.flatMap { ["--phase", $0.rawValue] }
            + (options.draft ? ["--draft"] : [])
            + (index == 1 ? options.screenshots.map { ["--screenshots", $0] } ?? [] : [])
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BenchError.runFailed(process.terminationStatus) }
        guard let measurement = try? JSONDecoder().decode(Measurement.self, from: data) else {
            throw BenchError.badOutput
        }
        runs.append(measurement)
    }
    let median = { (values: [Double]) -> Double in
        let sorted = values.sorted()
        return sorted.count % 2 == 1
            ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
    var medians: [String: Cost] = [:]
    var returns: [String: Return] = [:]
    for phase in Phase.allCases {
        let costs = runs.compactMap { $0.costs[phase.rawValue] }
        // A phase left out (`--phase`) has nothing to report.
        guard !costs.isEmpty else { continue }
        medians[phase.rawValue] = Cost(
            cpu: median(costs.map(\.cpu)), main: median(costs.map(\.main)),
            instructions: median(costs.map(\.instructions)))
        let back = runs.compactMap { $0.returns[phase.rawValue] }
        guard !back.isEmpty else { continue }
        returns[phase.rawValue] = Return(
            seconds: median(back.map(\.seconds)), short: back.map(\.short).max() ?? 0,
            instructions: median(back.map(\.instructions)))
    }
    var landings: [String: Double] = [:]
    var openings: [String: Opening] = [:]
    for phase in Phase.allCases {
        let moved = runs.compactMap { $0.landings[phase.rawValue] }
        if let largest = moved.max() { landings[phase.rawValue] = largest }
        let opened = runs.compactMap { $0.openings[phase.rawValue] }
        guard !opened.isEmpty else { continue }
        openings[phase.rawValue] = Opening(
            seconds: median(opened.map(\.seconds)), pages: median(opened.map(\.pages)))
    }
    var restores: [String: Double] = [:]
    for phase in Phase.allCases {
        let restored = runs.compactMap { $0.restores[phase.rawValue] }
        if !restored.isEmpty { restores[phase.rawValue] = median(restored) }
    }
    let machine =
        "\(sysctl("hw.model")), \(sysctl("machdep.cpu.brand_string")), \(ProcessInfo.processInfo.processorCount) cores"
    print(
        "piton-bench: commit \(options.commit); \(machine); paging by \(options.paging.rawValue); median of \(options.runs) runs"
    )
    print("phase        CPU %   main thread %   M instructions/s")
    for phase in Phase.allCases {
        guard let cost = medians[phase.rawValue] else { continue }
        let name = phase.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        print(String(format: "%@ %7.1f %15.1f %18.0f", name, cost.cpu, cost.main, cost.instructions))
    }
    print("return       seconds   M instructions   points short")
    for phase in Phase.allCases {
        guard let back = returns[phase.rawValue] else { continue }
        let name = phase.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        print(String(format: "%@ %9.2f %16.0f %14.0f", name, back.seconds, back.instructions, back.short))
    }
    print("landing      points moved (largest of every page or return, and run)")
    for phase in Phase.allCases {
        guard let moved = landings[phase.rawValue] else { continue }
        let name = phase.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        print(String(format: "%@ %9.0f", name, moved))
    }
    print("opening      seconds to show   history pages")
    for phase in Phase.allCases {
        guard let opened = openings[phase.rawValue] else { continue }
        let name = phase.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        print(String(format: "%@ %15.2f %15.1f", name, opened.seconds, opened.pages))
    }
    print("restore      seconds to show")
    for phase in Phase.allCases {
        guard let seconds = restores[phase.rawValue] else { continue }
        let name = phase.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        print(String(format: "%@ %15.2f", name, seconds))
    }
    if let path = options.json {
        struct Report: Encodable {
            let commit: String
            let machine: String
            let runs: Int
            let phases: [String: Cost]
            let paging: String
            let returns: [String: Return]
            let landings: [String: Double]
            let openings: [String: Opening]
            let restores: [String: Double]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(
            Report(
                commit: options.commit, machine: machine, runs: options.runs, phases: medians,
                paging: options.paging.rawValue, returns: returns, landings: landings, openings: openings,
                restores: restores)
        )
        .write(to: URL(fileURLWithPath: path))
    }
}

func sysctl(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "unknown" }
    // The value is null-terminated: everything before the first zero.
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

let options = Options(Array(CommandLine.arguments.dropFirst()))
if !options.single {
    do {
        try report(options)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("piton-bench: \(error)\n".utf8))
        exit(1)
    }
}

// One run: the app's logs go to a scratch folder, not the user's.
let logs = FileManager.default.temporaryDirectory.appendingPathComponent("piton-bench-logs-\(getpid())")
setenv("PITON_LOGS_DIR", logs.path, 1)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// No App Nap or timer coalescing while it measures, and the display kept awake: a sleeping display draws nothing, so
// every phase would measure less than it costs (and a wheel scrolls nothing).
let activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "measuring the conversation")
guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else {
    FileHandle.standardError.write(Data("piton-bench: the display is asleep: wake it, then run again\n".utf8))
    exit(1)
}
let screenshots = options.screenshots.map { URL(fileURLWithPath: $0, isDirectory: true) }
if let screenshots { try? FileManager.default.createDirectory(at: screenshots, withIntermediateDirectories: true) }
let run = Run(
    mainThread: pthread_mach_thread_np(pthread_self()), items: options.items, paging: options.paging,
    draft: options.draft, phases: options.phases.isEmpty ? Phase.allCases : options.phases, screenshots: screenshots)
Task { @MainActor in
    do {
        let measurement = try await run.measure()
        FileHandle.standardOutput.write(try JSONEncoder().encode(measurement))
        ProcessInfo.processInfo.endActivity(activity)
        try? FileManager.default.removeItem(at: logs)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("piton-bench: \(error)\n".utf8))
        exit(1)
    }
}
app.run()
