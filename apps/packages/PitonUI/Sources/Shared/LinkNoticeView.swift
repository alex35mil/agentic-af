import PitonKit
import SwiftUI

extension View {
    /// The store's link over every screen this view holds (`LinkNotice`): a line along its top edge, under the status
    /// bar, and a chip under it with the words. Both float over the content and take no room, so nothing moves when
    /// they come and go. An app's root applies it once per window.
    public func linkNotice(_ store: Store) -> some View {
        overlay(alignment: .top) { LinkNoticeView(store: store) }
    }
}

/// The line, the chip, and the details the chip opens. The decisions are `LinkNotice`'s: this view draws its state and
/// sends it events.
struct LinkNoticeView: View {
    let store: Store
    @State private var notice: LinkNotice = .hidden
    @State private var details = false
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: theme.space.s) {
            line
            chip
        }
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.2), value: notice)
        .onChange(of: store.link, initial: true) { _, link in
            notice = notice.next(.link(link, now: .now))
        }
        // The notice changes by itself at its deadline (connecting's grace, recovery's end). The countdown to the next
        // try redraws each second without one: the chip's words read the clock.
        .task(id: notice.deadline) {
            guard let deadline = notice.deadline else { return }
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            notice = notice.next(.tick(now: .now))
        }
    }

    @ViewBuilder private var line: some View {
        switch notice {
        case .hidden, .pending, .recovered:
            Color.clear.frame(height: theme.markerWidth)
        case .showing(let problem, _):
            Group {
                // A sweep while a connection is being opened; a pulse while waiting (on the daemon, or for the next try).
                switch problem {
                case .connecting: PitonEdgeLight(role: .accent, height: theme.markerWidth)
                case .retrying: PitonEdgeLight(role: .warning, height: theme.markerWidth)
                case .unresponsive, .waiting: Pulse(color: theme.warning.fg)
                case .offline: Rectangle().fill(theme.danger.fg)
                }
            }
            .frame(height: theme.markerWidth)
            // A taller target than the line itself: the chip comes back.
            .contentShape(Rectangle().inset(by: -theme.space.m))
            .onTapGesture { notice = notice.next(.tapLine) }
            .accessibilityElement()
            .accessibilityLabel(problem.title(for: store.endpoint))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Shows the connection's details")
            .transition(.opacity)
        }
    }

    @ViewBuilder private var chip: some View {
        switch notice {
        case .hidden, .pending, .showing(_, chip: .closed):
            EmptyView()
        case .showing(let problem, chip: .open):
            LinkChip(
                role: role(problem), title: { problem.title(for: store.endpoint, now: $0) }, ticks: ticks(problem),
                open: { details = true }, close: { notice = notice.next(.closeChip) }
            )
            .popover(isPresented: $details) {
                LinkDetails(store: store, problem: problem) { details = false }
                    .presentationCompactAdaptation(.popover)
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        case .recovered:
            LinkChip(role: .success, title: { _ in "Connected" }, ticks: false, open: nil, close: nil)
                .transition(.opacity)
        }
    }

    private func role(_ problem: LinkNotice.Problem) -> Role {
        switch problem {
        case .connecting: .accent
        case .unresponsive, .waiting, .retrying: .warning
        case .offline: .danger
        }
    }

    /// Whether the words change with the clock: a countdown to the next try.
    private func ticks(_ problem: LinkNotice.Problem) -> Bool {
        switch problem {
        case .waiting(.counted): true
        case .waiting(.short), .connecting, .unresponsive, .retrying, .offline: false
        }
    }
}

/// The chip: a dot in the state's color, the words, and ✕. Every chip has the same height: the ✕'s hit room reaches past
/// the chip's edges instead of setting it. A tap on it opens the details.
private struct LinkChip: View {
    let role: Role
    /// The words at a time: a countdown reads the clock.
    let title: (ContinuousClock.Instant) -> String
    /// Whether `title` changes each second.
    let ticks: Bool
    let open: (() -> Void)?
    let close: (() -> Void)?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s) {
            PitonStatusDot(color: role.colors(theme).fg, label: title(.now))
            if ticks {
                TimelineView(.periodic(from: .now, by: 1)) { _ in words(title(.now)) }
            } else {
                words(title(.now))
            }
            if let close {
                Button("Close", systemImage: "xmark", action: close)
                    .buttonStyle(PitonButton(.glyph, role: .quiet, size: .s))
                    .labelStyle(.iconOnly)
                    .help("Hide until the connection changes")
                    .glyphEdge([.leading, .trailing, .vertical])
            }
        }
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
        .pitonShape(.l, fill: theme.color("overlay.background"), border: theme.hairline)
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        .contentShape(Rectangle())
        .onTapGesture { open?() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(open == nil ? [] : .isButton)
        .accessibilityHint(open == nil ? "" : "Shows the connection's details")
    }
}

extension LinkChip {
    /// Digits keep their width, so a countdown doesn't make the chip jitter.
    fileprivate func words(_ text: String) -> some View {
        Text(text).font(theme.typography.content(.footnote)).foregroundStyle(theme.text).monospacedDigit()
    }
}

/// The line while waiting (on the daemon, or for the next try): steady, fading in and out.
private struct Pulse: View {
    let color: Color
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Rectangle().fill(color)
            .opacity(dim ? 0.35 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dim = true }
            }
    }
}

/// What the chip opens: the state in a sentence, where the app connects, the attempt and the last error, what waits on
/// this device, and Reconnect now.
private struct LinkDetails: View {
    let store: Store
    let problem: LinkNotice.Problem
    let close: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s) {
            HStack(spacing: theme.space.s) {
                PitonStatusDot(color: color, label: heading)
                Text(heading).font(theme.typography.content(.headline)).foregroundStyle(theme.text)
            }
            Text(problem.explanation(for: store.endpoint))
                .font(theme.typography.content(.callout)).foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: theme.space.xs) {
                ForEach(facts, id: \.self) { fact in
                    Text(fact).font(theme.typography.data(.caption)).foregroundStyle(theme.dim)
                }
            }
            // Only where `wake` acts: waiting to retry (retries now) or a quiet connection (probes, and replaces it when
            // slow). An attempt already running, or no network, has nothing to hurry.
            switch store.link {
            case .retrying, .unresponsive, .connected:
                Button("Reconnect now") {
                    store.wake(.user)
                    close()
                }
                .buttonStyle(PitonButton(.outline, size: .s))
            case .connecting, .offline:
                EmptyView()
            }
        }
        .padding(theme.space.l)
        .frame(width: 300, alignment: .leading)
        .background(theme.color("menu.background"))
    }

    /// The heading names the state without a countdown: the time of the next try is a fact below it.
    private var heading: String {
        switch problem {
        case .waiting: LinkNotice.Problem.retrying.title(for: store.endpoint)
        case .connecting, .unresponsive, .retrying, .offline: problem.title(for: store.endpoint)
        }
    }

    private var color: Color {
        switch problem {
        case .connecting: theme.accent.fg
        case .unresponsive, .waiting, .retrying: theme.warning.fg
        case .offline: theme.danger.fg
        }
    }

    private var facts: [String] {
        var facts = ["Host: \(store.endpoint.label)"]
        switch store.link {
        case .retrying(let error, let attempt, let at):
            facts.append("Attempt \(attempt) failed: \(error)")
            let left = Int((ContinuousClock.now.duration(to: at) / .seconds(1)).rounded(.up))
            facts.append(left > 0 ? "Next try in \(left) s" : "Next try now")
        case .connecting(let attempt) where attempt > 1:
            facts.append("Attempt \(attempt)")
        case .connecting, .connected, .unresponsive, .offline:
            break
        }
        let messages = store.outbox.count
        let images = store.unsentWork.imageCount
        var waiting: [String] = []
        if messages > 0 { waiting.append(messages == 1 ? "1 message" : "\(messages) messages") }
        if images > 0 { waiting.append(images == 1 ? "1 image" : "\(images) images") }
        facts.append(
            waiting.isEmpty
                ? "Nothing waiting on this device" : "Waiting on this device: \(waiting.joined(separator: ", "))")
        return facts
    }
}
