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
        // The notice changes by itself at its deadline (connecting's grace, recovery's end).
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
                switch problem {
                case .connecting: PitonEdgeLight(role: .accent, height: theme.markerWidth)
                case .reconnecting: PitonEdgeLight(role: .warning, height: theme.markerWidth)
                case .unresponsive: Pulse(color: theme.warning.fg)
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
                role: role(problem), title: problem.title(for: store.endpoint), due: due(problem),
                open: { details = true }, close: { notice = notice.next(.closeChip) }
            )
            .popover(isPresented: $details) {
                LinkDetails(store: store, problem: problem) { details = false }
                    .presentationCompactAdaptation(.popover)
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        case .recovered:
            LinkChip(role: .success, title: "Connected", due: nil, open: nil, close: nil)
                .transition(.opacity)
        }
    }

    private func role(_ problem: LinkNotice.Problem) -> Role {
        switch problem {
        case .connecting: .accent
        case .unresponsive, .reconnecting: .warning
        case .offline: .danger
        }
    }

    private func due(_ problem: LinkNotice.Problem) -> ContinuousClock.Instant? {
        switch problem {
        case .reconnecting(let at): at
        case .connecting, .unresponsive, .offline: nil
        }
    }
}

/// The chip: a dot in the state's color, the words, a countdown to the next attempt when one is due, and ✕. A tap on
/// it opens the details.
private struct LinkChip: View {
    let role: Role
    let title: String
    let due: ContinuousClock.Instant?
    let open: (() -> Void)?
    let close: (() -> Void)?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s) {
            PitonStatusDot(color: role.colors(theme).fg, label: title)
            Text(title).font(theme.typography.content(.footnote)).foregroundStyle(theme.text)
            if let due {
                // Each second, the seconds left; none while the attempt runs.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let left = Int((ContinuousClock.now.duration(to: due) / .seconds(1)).rounded(.up))
                    if left > 0 {
                        Text("\(left) s").font(theme.typography.data(.caption)).foregroundStyle(theme.dim)
                            .monospacedDigit()
                    }
                }
            }
            if let close {
                Button("Close", systemImage: "xmark", action: close)
                    .buttonStyle(PitonButton(.glyph, role: .quiet, size: .s))
                    .labelStyle(.iconOnly)
                    .help("Hide until the connection changes")
            }
        }
        .padding(.leading, theme.space.m)
        .padding(.trailing, close == nil ? theme.space.m : theme.space.xs)
        .padding(.vertical, theme.space.xs)
        .pitonShape(.l, fill: theme.color("overlay.background"), border: theme.hairline)
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        .contentShape(Rectangle())
        .onTapGesture { open?() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(open == nil ? [] : .isButton)
        .accessibilityHint(open == nil ? "" : "Shows the connection's details")
    }
}

/// The line while the daemon doesn't answer: steady, fading in and out.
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
                PitonStatusDot(color: color, label: problem.title(for: store.endpoint))
                Text(problem.title(for: store.endpoint)).font(theme.typography.content(.headline))
                    .foregroundStyle(theme.text)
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

    private var color: Color {
        switch problem {
        case .connecting: theme.accent.fg
        case .unresponsive, .reconnecting: theme.warning.fg
        case .offline: theme.danger.fg
        }
    }

    private var facts: [String] {
        var facts = ["Host: \(store.endpoint.label)"]
        switch store.link {
        case .retrying(let error, let attempt, _):
            facts.append("Attempt \(attempt) failed: \(error)")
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
