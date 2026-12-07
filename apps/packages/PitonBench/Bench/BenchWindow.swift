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

    /// The conversation's scroll view: the tallest content in the window (the session list and the prompt box are short
    /// next to a long conversation).
    func conversationScroller() -> NSScrollView? {
        guard let content = window.contentView else { return nil }
        return Self.descendants(of: content).compactMap { $0 as? NSScrollView }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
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

    func cost(since start: Usage) -> Cost {
        let wall = start.wall.duration(to: self.wall)
        let elapsed = Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18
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
