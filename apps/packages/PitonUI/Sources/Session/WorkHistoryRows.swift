import PitonKit
import SwiftUI

/// Work › History at the end of the Work widget: the items the session took up, in order, as one flat list, each with its
/// pull requests under it. Collapsed, one row (`History  3 tasks / 4 PRs`, each counted once); extended, a row per item,
/// the current one lit with a `Now` chip, a finished one with when it finished and its Status, an open one with its
/// Status, and under each its pull requests with their state. A click on an item opens its issue, on a pull request
/// the pull request.
struct WorkHistoryRows: View {
    let history: SessionContext.WorkHistory
    let extended: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        PitonWidgetDivider()
        if extended {
            PitonWidgetRow("History", systemImage: "clock.arrow.circlepath")
            ForEach(Array(history.items.enumerated()), id: \.offset) { _, item in
                row(item)
                ForEach(item.pullRequests) { pull in
                    // Under its item: indented, then its symbol, so its number lines up past the item's.
                    PitonWidgetRow("#\(pull.number)", systemImage: "arrow.triangle.pull", link: pull.url, indent: true)
                    {
                        if let state = pull.state { PitonChip(state.label, role: state.role) }
                    }
                }
            }
        } else {
            PitonWidgetRow("History", systemImage: "clock.arrow.circlepath") {
                Text(Self.counts(history)).font(theme.typography.data(.widget(.value))).monospacedDigit()
                    .foregroundStyle(theme.secondary)
            }
        }
    }

    private func row(_ item: SessionContext.HistoryItem) -> some View {
        PitonWidgetRow(
            Self.name(item), detail: item.reference == nil ? nil : item.title, link: item.url, indent: true
        ) {
            switch item.state {
            case .current:
                PitonChip("Now", role: .accent)
            case .open(let status):
                if let status { PitonChip(status) }
            case .finished(let status, let changedAt):
                HStack(spacing: theme.space.s) {
                    if let changedAt {
                        Text(Self.time(changedAt)).font(theme.typography.data(.widget(.value))).monospacedDigit()
                    }
                    if let status { PitonChip(status) }
                }
            }
        }
    }

    /// `3 tasks / 4 PRs`, singular for one.
    static func counts(_ history: SessionContext.WorkHistory) -> String {
        let tasks = history.tasks == 1 ? "1 task" : "\(history.tasks) tasks"
        let pulls = history.pullRequests == 1 ? "1 PR" : "\(history.pullRequests) PRs"
        return "\(tasks) / \(pulls)"
    }

    /// The item's reference, else its title (a Linear Project).
    private static func name(_ item: SessionContext.HistoryItem) -> String {
        item.reference ?? item.title
    }

    /// When it finished: the time today, the date before.
    private static func time(_ ms: UInt64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month(.abbreviated).day())
    }
}
