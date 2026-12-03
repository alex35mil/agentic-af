import SwiftUI

/// An indeterminate progress line: a short accent segment sweeping across a hairline, while `active`. It keeps its height
/// when idle (a plain hairline), so what's around it doesn't move. A selector shows it under its field while it waits
/// on the host.
struct PitonProgressBar: View {
    let active: Bool
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let height = Swift.max(theme.borderWidth, 2)
        ZStack(alignment: .leading) {
            Rectangle().fill(theme.hairline).frame(height: theme.borderWidth)
            if active {
                GeometryReader { geometry in
                    if reduceMotion {
                        // No sweep: a steady accent line says the same without motion.
                        Rectangle().fill(theme.accent.fg.opacity(0.6))
                    } else {
                        TimelineView(.animation) { timeline in
                            let width = geometry.size.width
                            let segment = width * 0.3
                            // One sweep every 1.2 s, from fully off the left edge to fully off the right one.
                            let phase =
                                timeline.date.timeIntervalSinceReferenceDate
                                .truncatingRemainder(dividingBy: 1.2) / 1.2
                            Rectangle()
                                .fill(theme.accent.fg)
                                .frame(width: segment)
                                .offset(x: -segment + (width + segment) * phase)
                        }
                    }
                }
                .clipped()
                .transition(.opacity)
            }
        }
        .frame(height: height)
        .animation(.easeInOut(duration: 0.15), value: active)
        .accessibilityElement()
        .accessibilityLabel(active ? "Loading" : "")
        .accessibilityHidden(!active)
    }
}
