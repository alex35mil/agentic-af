import AppKit
import Darwin
import PitonKit
import PitonUI
import SwiftUI

/// The app's window on the bench's session: `RootView`, as the Mac app's `WindowGroup` shows it (its minimum size, the
/// store's theme), with its toolbar and title bridged into the window. Dark, and kept in front so it's never occluded.
@MainActor
final class BenchWindow {
    let window: NSWindow

    init(store: Store, session: SessionKey) {
        let root = RootView(store: store, initialSession: session)
            .frame(minWidth: 720, minHeight: 480)
            .pitonTheme(store.theme)
        let hosting = NSHostingView(rootView: root)
        hosting.sceneBridgingOptions = .all
        window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 1000, height: 900),
            styleMask: [.titled, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
    }

    /// The conversation's scroll view: the one that takes the most of the window (it fills the detail area). Not the
    /// tallest content: a conversation opened on one tool block is shorter than the session list.
    func conversationScroller() -> NSScrollView? {
        guard let content = window.contentView else { return nil }
        return Self.descendants(of: content).compactMap { $0 as? NSScrollView }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// A key with ⌥, as the user presses it in the window: through the app's event queue, so the keymap's key monitor
    /// takes it (⌥↑ and ⌥↓ switch sessions).
    func press(_ key: SwitchKey) {
        guard
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .option,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: key.rawValue)
        else { preconditionFailure("NSEvent couldn't make a key event") }
        NSApp.postEvent(event, atStart: false)
    }

    enum SwitchKey: UInt16 {
        case up = 126
        case down = 125
    }

    /// Waits until the window shows another conversation than `previous` (a switch makes a new scroll view), visible
    /// (not hidden while it opens). Returns its scroll view, when it first showed, and how far it then moved in the
    /// second after: the points it first showed short of where it settled. Throws after 10 s.
    func waitShown(after previous: NSScrollView, phase: String) async throws
        -> (scroller: NSScrollView, at: ContinuousClock.Instant, short: Double)
    {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            if let scroller = conversationScroller(), scroller !== previous, drawsText(scroller) {
                let at = ContinuousClock.now
                let first = scroller.contentView.bounds.origin.y
                try await Task.sleep(for: .seconds(1))
                return (scroller, at, abs(scroller.contentView.bounds.origin.y - first))
            }
            guard ContinuousClock.now < deadline else { throw BenchError.notShown(phase) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Whether the window draws the conversation in `scroller`'s area: an opening conversation is hidden by SwiftUI's
    /// opacity, which no AppKit view or layer property shows, so this looks at the pixels. Text is light on the dark
    /// canvas; the canvas and its grid lines are dark: some light pixels means the conversation shows.
    private func drawsText(_ scroller: NSScrollView) -> Bool {
        guard let content = window.contentView else { return false }
        let area = scroller.convert(scroller.bounds, to: content)
        guard area.width > 0, area.height > 0, let bitmap = content.bitmapImageRepForCachingDisplay(in: area) else {
            return false
        }
        content.cacheDisplay(in: area, to: bitmap)
        var light = 0
        var total = 0
        // Every 4th pixel each way: enough to find text.
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                total += 1
                guard let color = bitmap.colorAt(x: x, y: y), color.brightnessComponent > 0.6 else { continue }
                light += 1
            }
        }
        return total > 0 && Double(light) / Double(total) > 0.002
    }

    /// The user's wheel over `scroller`: one gesture of `frames` events at 60 Hz, `delta` points each (positive scrolls
    /// toward the conversation's start). The scroll view reports its phases, so the conversation sees the user scrolling.
    func scroll(_ scroller: NSScrollView, delta: Int32, frames: Int) async {
        scroller.scrollWheel(with: Self.wheel(0, phase: .began))
        for _ in 0..<frames {
            scroller.scrollWheel(with: Self.wheel(delta, phase: .changed))
            try? await Task.sleep(for: .milliseconds(16))
        }
        scroller.scrollWheel(with: Self.wheel(0, phase: .ended))
    }

    /// What `scroller`'s visible area shows, row by row: the share of light pixels (text) in each pixel row. Two of these
    /// compared (`shift`) say how far the shown content moved.
    func rows(_ scroller: NSScrollView) -> [Double] {
        guard let content = window.contentView else { return [] }
        let area = scroller.convert(scroller.bounds, to: content)
        guard area.width > 0, area.height > 0, let bitmap = content.bitmapImageRepForCachingDisplay(in: area) else {
            return []
        }
        content.cacheDisplay(in: area, to: bitmap)
        return (0..<bitmap.pixelsHigh).map { y in
            var light = 0
            var total = 0
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                total += 1
                if let color = bitmap.colorAt(x: x, y: y), color.brightnessComponent > 0.6 { light += 1 }
            }
            return total > 0 ? Double(light) / Double(total) : 0
        }
    }

    /// How many points the content shown in `before` moved to show `after`: the vertical offset at which the two match
    /// best, over at least half the area; the area's height when nothing matches (the content moved out of view).
    func shift(from before: [Double], to after: [Double]) -> Double {
        let height = min(before.count, after.count)
        guard height > 0 else { return 0 }
        let scale = window.backingScaleFactor
        var best: (offset: Int, error: Double) = (0, .infinity)
        for offset in -(height / 2)...(height / 2) {
            var error = 0.0
            var count = 0
            for y in max(0, -offset)..<min(height, height - offset) {
                error += abs(before[y] - after[y + offset])
                count += 1
            }
            let mean = error / Double(max(count, 1))
            if mean < best.error { best = (offset, mean) }
        }
        // Text covers a few percent of a row; a match whose rows differ that much on average is no match.
        let ink = before.reduce(0, +) / Double(height)
        guard best.error < ink * 0.25 else { return Double(height) / scale }
        return Double(abs(best.offset)) / scale
    }

    /// The window's content as `<name>.png` in `folder`, when there is one: what a phase measured.
    func screenshot(to folder: URL?, _ name: String) {
        guard let url = folder?.appendingPathComponent("\(name).png"), let view = window.contentView,
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func wheel(_ delta: Int32, phase: CGScrollPhase) -> NSEvent {
        guard
            let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0)
        else { preconditionFailure("CGEvent couldn't make a scroll wheel event") }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(delta))
        guard let wheel = NSEvent(cgEvent: event) else { preconditionFailure("NSEvent couldn't take a scroll event") }
        return wheel
    }

    private static func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}

/// What one phase cost: the process's CPU time and the main thread's, over the phase's wall time, as a percentage of
/// one core; and the instructions the process retired per second, in millions. Time depends on the clock speed and the
/// core type the scheduler picked (efficiency or performance), which vary from run to run; instructions don't, so they
/// compare two runs best.
struct Cost: Codable {
    var cpu: Double
    var main: Double
    var instructions: Double
}

/// CPU used so far: the process's time (every thread, the fake daemon's too) and instructions, and the main thread's
/// time.
struct Usage {
    let wall: ContinuousClock.Instant
    let process: Double
    let main: Double
    let instructions: UInt64

    static func now(main thread: thread_act_t) -> Usage {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        var resources = rusage_info_v6()
        _ = withUnsafeMutablePointer(to: &resources) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
        }
        return Usage(
            wall: .now, process: seconds(usage.ru_utime) + seconds(usage.ru_stime),
            main: seconds(info.user_time) + seconds(info.system_time), instructions: resources.ri_instructions)
    }

    /// Millions of instructions the process retired since `start`.
    func instructions(since start: Usage) -> Double {
        Double(instructions - start.instructions) / 1e6
    }

    func cost(since start: Usage) -> Cost {
        let elapsed = start.wall.seconds(to: wall)
        return Cost(
            cpu: (process - start.process) / elapsed * 100, main: (main - start.main) / elapsed * 100,
            instructions: Double(instructions - start.instructions) / elapsed / 1e6)
    }

    private static func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1e6
    }

    private static func seconds(_ time: time_value_t) -> Double {
        Double(time.seconds) + Double(time.microseconds) / 1e6
    }
}

extension ContinuousClock.Instant {
    /// Seconds from this instant to `later`.
    func seconds(to later: ContinuousClock.Instant) -> Double {
        let duration = duration(to: later)
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
