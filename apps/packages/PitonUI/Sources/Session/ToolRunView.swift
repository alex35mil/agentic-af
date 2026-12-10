import PitonKit
import SwiftUI

/// A run of consecutive tool calls as one block (`ToolRun`), on two lines: the header (how many calls, how many failed),
/// then where it stands (`ToolRunProgress`). Running: the current call's tool and what it's working on, its time
/// ticking, and a light sweeping along the block's bottom edge. Finished: what its calls did ("Read 4 files · Ran 3
/// commands · Edited view.rs"), muted, and its calls' total time at the right edge; stopped by an abort: the same, after
/// "Stopped ·", in the warning color. Each call's time is in its row. Expanded, one row per call (`ToolCallRow`), each opening to its
/// full view, in a container that scrolls once it's taller than most of the conversation. Its expanded state is the
/// view's own, so it stays while calls join the block (which keeps its id).
struct ToolRunView: View {
    let run: ToolRun
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @State private var expanded = false
    @Environment(\.theme) private var theme
    @Environment(\.conversationHeight) private var conversationHeight

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s) {
            header
            if expanded {
                FittedScroll(min: 0, max: conversationHeight.map { $0 * 0.6 } ?? .infinity) {
                    VStack(alignment: .leading, spacing: theme.space.xs) {
                        ForEach(run.calls) { call in
                            ToolCallRow(call: call, store: store, session: session, images: images)
                        }
                    }
                }
            } else {
                status
            }
        }
        .pitonCard(border: marker.opacity(0.4), marker: marker)
        .overlay(alignment: .bottom) {
            if case .running = run.progress { PitonEdgeLight() }
        }
    }

    /// The marker's color: the accent while a call runs, muted once it's done (failures show in the badge), the warning
    /// color when it was stopped.
    private var marker: Color {
        switch run.progress {
        case .running: theme.accent.fg
        case .finished: theme.dim
        case .stopped: theme.warning.fg
        }
    }

    private var header: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: theme.space.s) {
                SectionLabel("Tool calls")
                PitonBadge("\(run.calls.count)")
                    .accessibilityLabel("\(run.calls.count) tool calls")
                if run.failed > 0 {
                    PitonBadge("\(run.failed)", role: .danger)
                        .accessibilityLabel("\(run.failed) failed")
                }
                Spacer(minLength: 0)
                // Beside the `TOOL CALLS` label: its size.
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: theme.typography.points(.label)))
                    .foregroundStyle(theme.dim)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardHeading()
    }

    /// The second line, collapsed: the call running, or how it ended. A tap expands the block.
    @ViewBuilder private var status: some View {
        Button {
            expanded = true
        } label: {
            Group {
                switch run.progress {
                case .running(let started):
                    // The time at the block's right edge, under the chevron, so it stays put while the command's length
                    // varies.
                    HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
                        ToolLine(call: run.current)
                        Spacer(minLength: theme.space.s)
                        if let started { Elapsed(since: started) }
                    }
                case .finished(let summary):
                    ended(summary.text, color: theme.dim, duration: summary.duration)
                case .stopped(let summary):
                    ended(
                        (["Stopped"] + summary.clauses).joined(separator: " · "), color: theme.warning.fg,
                        duration: summary.duration)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// An ended block's line: what its calls did, and at the right edge, where the running time was, the time they took
    /// together, level with the line's last row when it wraps.
    private func ended(_ text: String, color: Color, duration: Int64?) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: theme.space.s) {
            Text(text)
                .font(theme.typography.content(.footnote))
                .foregroundStyle(color)
                .lineLimit(2)
            Spacer(minLength: theme.space.s)
            if let duration {
                Text(Durations.precise(milliseconds: duration))
                    .font(theme.typography.data(.caption))
                    .foregroundStyle(theme.dim)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }
}

/// A call's tool and what it works on (a command, a path), on one line, cut in the middle when long.
struct ToolLine: View {
    let call: ToolDisplay
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
            Text(call.item.name).font(typography.data(.footnote)).foregroundStyle(theme.text)
            if let payload = call.item.kind.headline {
                Text(payload)
                    .font(typography.data(.footnote))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// A running call's time since `since` (Unix ms), ticking each second. Only this text redraws.
private struct Elapsed: View {
    let since: Int64
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = Int64(context.date.timeIntervalSince1970 * 1000)
            Text(Durations.human(milliseconds: now - since))
                .font(typography.data(.caption))
                .foregroundStyle(theme.dim)
                .monospacedDigit()
                .fixedSize()
        }
    }
}

/// One call in an expanded block: a status dot, the tool, what it works on, and its result and time. A tap opens its
/// full view (`ToolCallView`), drawn by its kind.
private struct ToolCallRow: View {
    let call: ToolDisplay
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @State private var open = false
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            Button {
                open.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s) {
                    Circle()
                        .fill(call.item.status.color(theme))
                        .frame(width: theme.space.xs * 1.5, height: theme.space.xs * 1.5)
                        .accessibilityLabel(call.item.status.label)
                    ToolLine(call: call)
                    Spacer(minLength: theme.space.s)
                    result
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ToolCallView(call: call, store: store, session: session, images: images)
            }
        }
    }

    /// Its result and time: \"exit 2 \u{b7} 9s\", \"42 lines\", the time alone, or what's ticking.
    @ViewBuilder private var result: some View {
        let item = call.item
        switch item.status {
        case .pending, .running:
            if let started = item.startedAt { Elapsed(since: started) }
        case .done, .error, .rejected, .aborted:
            let time = item.durationMS.map { Durations.precise(milliseconds: $0) }
            let words = [item.summary, time].compactMap { $0 }.joined(separator: " \u{b7} ")
            if !words.isEmpty {
                Text(words)
                    .font(typography.data(.caption))
                    .foregroundStyle(item.status == .error ? theme.danger.fg : theme.dim)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }
}

extension EnvironmentValues {
    /// The conversation's visible height, from its scroll view; nil until it's known. An expanded tool block takes
    /// at most part of it.
    @Entry var conversationHeight: CGFloat?
}
