import PitonKit
import SwiftUI

/// Work › History inside the Work box: the items the session took up, in order, as one flat list. Collapsed, one row
/// (`#514 · +2 follow-ups`, the main item and how many came after it); extended, a row per item, the current one lit
/// with a `Now` chip, a finished one with its PR's state and when it changed, an open one with its Status. A click on a
/// row opens its issue.
struct WorkHistoryRows: View {
    let history: SessionContext.WorkHistory
    let extended: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        if let main = history.items.first {
            PitonBoxDivider()
            if extended {
                PitonBoxRow("History", systemImage: "clock.arrow.circlepath")
                ForEach(Array(history.items.enumerated()), id: \.offset) { _, item in
                    row(item)
                }
            } else {
                let followUps = history.items.count - 1
                PitonBoxRow(
                    Self.name(main), detail: followUps == 1 ? "+1 follow-up" : "+\(followUps) follow-ups",
                    systemImage: "clock.arrow.circlepath", link: main.url)
            }
        }
    }

    private func row(_ item: SessionContext.HistoryItem) -> some View {
        PitonBoxRow(
            Self.name(item), detail: item.reference == nil ? nil : item.title, link: item.url, indent: true
        ) {
            switch item.state {
            case .current:
                PitonChip("Now", role: .accent)
            case .open(let status):
                if let status { PitonChip(status) }
            case .finished(let status, let pull, let changedAt):
                HStack(spacing: theme.space.s) {
                    if let changedAt { Text(Self.time(changedAt)).font(.caption).monospacedDigit() }
                    if let pull {
                        PitonChip(pull.label, role: pull.role)
                    } else if let status {
                        PitonChip(status)
                    }
                }
            }
        }
    }

    /// The item's reference, else its title (a Linear Project).
    private static func name(_ item: SessionContext.HistoryItem) -> String {
        item.reference ?? item.title
    }

    /// When it last changed: the time today, the date before.
    private static func time(_ ms: UInt64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month(.abbreviated).day())
    }
}
