import AppKit
import Foundation
import PitonBenchFixture
import PitonKit

// piton-bench: what showing a long conversation costs the Mac app (docs/development.md, "Measuring the conversation").
// It opens the app's window on a fixed conversation that a fake daemon serves (`FakeDaemon`, `LongConversation`), takes
// it through each `Phase`, and reports the process's CPU and the main thread's busy time in each, as the median of
// several runs. Each run is a fresh process, so every run starts from the same state.
//
//   piton-bench [--runs N] [--json PATH] [--commit REV] [--screenshots DIR]
//
// `--screenshots` saves the window as each phase starts and ends measuring (the first run's), to check what was measured.
//
// `mise run apps:bench` builds it (release) and runs it.

/// What the conversation does while it's measured, in this order.
enum Phase: String, CaseIterable {
    /// Every item finished, nothing changes.
    case idle
    /// The last agent message thinking: only the thinking indicator animates.
    case thinking
    /// An agent message responding and a tool call running, with nothing arriving: only their spinners animate.
    case working
    /// Text deltas at 30 a second into a new agent message, then a tool call starting, with its output's preview
    /// growing 10 times a second. The conversation follows its end.
    case streaming
    /// The user's wheel scrolls the conversation 6,000 points up at 60 Hz, then back down to its end.
    case scrolling
}

/// How long the conversation settles before a phase is measured, and how long it's measured.
let settle = Duration.seconds(2)
let measured = 5.0

/// One run: the window, the daemon, and every phase, measured in order.
@MainActor
struct Run {
    let mainThread: thread_act_t
    let items: Int
    let screenshots: URL?

    func measure() async throws -> [String: Cost] {
        let conversation = LongConversation(count: items)
        let daemon = try FakeDaemon(conversation: conversation)
        let store = Store(endpoint: .remote(url: try await daemon.start()), client: "piton-bench", device: .mac)
        store.start()
        let window = BenchWindow(store: store, session: LongConversation.session)
        await daemon.watched()
        // The opening conversation shows within 1 s of its snapshot; its items measure themselves meanwhile.
        try await Task.sleep(for: .seconds(3))
        guard let scroller = window.conversationScroller() else { throw BenchError.noConversation }
        let script = Script(base: conversation.nextID)
        var costs: [String: Cost] = [:]
        for phase in Phase.allCases {
            script.enter(phase, daemon)
            try await Task.sleep(for: settle)
            window.screenshot(to: screenshots, "\(phase.rawValue)-start")
            let start = Usage.now(main: mainThread)
            try await script.run(phase, daemon, window, scroller)
            costs[phase.rawValue] = Usage.now(main: mainThread).cost(since: start)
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
        return costs
    }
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

    /// What starts the phase: changes made before it settles, which aren't measured.
    func enter(_ phase: Phase, _ daemon: FakeDaemon) {
        switch phase {
        case .idle:
            break
        case .thinking:
            daemon.apply([
                append(
                    LongConversation.assistant(id: thinker, thinking: thinking, text: nil, calls: [], streaming: true))
            ])
            daemon.set(status: .working)
        case .working:
            daemon.apply([
                replace(
                    LongConversation.assistant(
                        id: thinker, thinking: thinking, text: "Running the tests.", calls: [first], streaming: true)),
                append(first.item(id: firstTool, message: thinker, status: .running(preview: lines(first.output, 5)))),
            ])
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

    /// The measured part of the phase.
    @MainActor
    func run(_ phase: Phase, _ daemon: FakeDaemon, _ window: BenchWindow, _ scroller: NSScrollView) async throws {
        switch phase {
        case .idle, .thinking, .working:
            try await Task.sleep(for: .seconds(measured))
        case .streaming:
            daemon.stream(streaming())
            try await Task.sleep(for: .seconds(measured))
        case .scrolling:
            let from = scroller.contentView.bounds.origin.y
            await window.scroll(scroller, delta: 40, frames: 150)
            let top = scroller.contentView.bounds.origin.y
            await window.scroll(scroller, delta: -40, frames: 150)
            // A wheel that didn't move the conversation measured nothing: fail rather than report it.
            guard from - top > 3000 else { throw BenchError.didNotScroll(from: Int(from), to: Int(top)) }
        }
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

    var description: String {
        switch self {
        case .noConversation: "the window shows no conversation scroll view"
        case .didNotScroll(let from, let to):
            "the wheel didn't scroll the conversation (y \(from) to \(to)); is the display awake?"
        case .notDrawn(let phase): "the window wasn't on a lit display during \(phase): wake it, then run again"
        case .runFailed(let status): "a run exited with status \(status)"
        case .badOutput: "a run printed no costs"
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
    /// One run in this process, its costs printed as JSON: what the parent starts each run as.
    var single = false

    init(_ arguments: [String]) {
        var rest = arguments.makeIterator()
        while let argument = rest.next() {
            switch argument {
            case "--runs": runs = rest.next().flatMap(Int.init).map { max($0, 1) } ?? runs
            case "--json": json = rest.next()
            case "--commit": commit = rest.next() ?? commit
            case "--screenshots": screenshots = rest.next()
            case "--items": items = rest.next().flatMap(Int.init).map { max($0, 10) } ?? items
            case "--run": single = true
            default:
                FileHandle.standardError.write(Data("piton-bench: unknown argument \(argument)\n".utf8))
                exit(2)
            }
        }
    }
}

/// Runs the bench `runs` times, each in its own process, and reports each phase's median.
func report(_ options: Options) throws {
    var runs: [[String: Cost]] = []
    for index in 1...options.runs {
        FileHandle.standardError.write(Data("piton-bench: run \(index)/\(options.runs)…\n".utf8))
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments =
            ["--run", "--items", "\(options.items)"]
            + (index == 1 ? options.screenshots.map { ["--screenshots", $0] } ?? [] : [])
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BenchError.runFailed(process.terminationStatus) }
        guard let costs = try? JSONDecoder().decode([String: Cost].self, from: data) else { throw BenchError.badOutput }
        runs.append(costs)
    }
    let median = { (values: [Double]) -> Double in
        let sorted = values.sorted()
        return sorted.count % 2 == 1
            ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
    var medians: [String: Cost] = [:]
    for phase in Phase.allCases {
        let costs = runs.compactMap { $0[phase.rawValue] }
        medians[phase.rawValue] = Cost(
            cpu: median(costs.map(\.cpu)), main: median(costs.map(\.main)),
            instructions: median(costs.map(\.instructions)))
    }
    let machine =
        "\(sysctl("hw.model")), \(sysctl("machdep.cpu.brand_string")), \(ProcessInfo.processInfo.processorCount) cores"
    print("piton-bench: commit \(options.commit); \(machine); median of \(options.runs) runs")
    print("phase        CPU %   main thread %   M instructions/s")
    for phase in Phase.allCases {
        guard let cost = medians[phase.rawValue] else { continue }
        let name = phase.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        print(String(format: "%@ %7.1f %15.1f %18.0f", name, cost.cpu, cost.main, cost.instructions))
    }
    if let path = options.json {
        struct Report: Encodable {
            let commit: String
            let machine: String
            let runs: Int
            let phases: [String: Cost]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Report(commit: options.commit, machine: machine, runs: options.runs, phases: medians))
            .write(to: URL(fileURLWithPath: path))
    }
}

func sysctl(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: buffer)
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
let run = Run(mainThread: pthread_mach_thread_np(pthread_self()), items: options.items, screenshots: screenshots)
Task { @MainActor in
    do {
        let costs = try await run.measure()
        FileHandle.standardOutput.write(try JSONEncoder().encode(costs))
        ProcessInfo.processInfo.endActivity(activity)
        try? FileManager.default.removeItem(at: logs)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("piton-bench: \(error)\n".utf8))
        exit(1)
    }
}
app.run()
