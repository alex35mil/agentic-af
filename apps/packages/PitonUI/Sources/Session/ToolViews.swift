import PitonKit
import SwiftUI

/// A view a tool declared in its result (`ToolView`): the one switch over the views. A call's own view is drawn in place
/// of its kind, as a card; a script's call's is drawn under that call's row in the script's block, which already names it.
struct DeclaredToolView: View {
    /// Where the view is drawn.
    enum Placement {
        /// In place of a call's kind: a card headed by its status and its tool.
        case call(ToolDisplay)
        /// Under a script's call's row, which shows its status and tool.
        case nested
    }

    let placement: Placement
    let view: ToolView

    var body: some View {
        switch view {
        case .review(let findings, let signoff):
            ReviewView(placement: placement, findings: findings, signoff: signoff)
        }
    }
}

/// A review's report: its signoff and counts, then each finding, expandable to all it says. A call's own is a card.
private struct ReviewView: View {
    let placement: DeclaredToolView.Placement
    let findings: [ReviewFinding]
    let signoff: ReviewSignoff
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        switch placement {
        case .call(let call):
            VStack(alignment: .leading, spacing: theme.space.s) {
                ToolStatusLabel(status: call.item.status)
                summary(name: call.item.name)
                report
            }
            .pitonCard(border: signoffRole.colors(theme).fg.opacity(0.4), marker: signoffRole.colors(theme).fg)
        case .nested:
            VStack(alignment: .leading, spacing: theme.space.s) {
                summary(name: nil)
                report
            }
        }
    }

    @ViewBuilder private var report: some View {
        if findings.isEmpty {
            Text("No findings.").font(typography.content(.callout)).foregroundStyle(theme.secondary)
        }
        ForEach(findings, id: \.id) { finding in
            FindingRow(finding: finding)
        }
    }

    /// The signoff and counts, after the tool's name when nothing above names it.
    private func summary(name: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let name {
                Text(name).font(typography.data(.callout)).foregroundStyle(theme.text)
            }
            PitonBadge(signoff == .approved ? "Approved" : "Blocked", role: signoffRole)
            Text(counts).font(typography.data(.caption)).foregroundStyle(theme.secondary)
        }
    }

    private var signoffRole: Role {
        switch signoff {
        case .approved: .success
        case .blocked: .danger
        }
    }

    private var counts: String {
        let blocking = findings.count { $0.severity == .blocking }
        let notes = findings.count - blocking
        var parts: [String] = []
        if blocking > 0 { parts.append("\(blocking) blocking") }
        if notes > 0 { parts.append("\(notes) \(notes == 1 ? "note" : "notes")") }
        return parts.isEmpty ? "no findings" : parts.joined(separator: " · ")
    }
}

/// One finding: its severity, id, and title; expanded, what it says.
private struct FindingRow: View {
    let finding: ReviewFinding
    @State private var expanded = false
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    PitonBadge(severityLabel, role: severityRole)
                    Text(finding.id).font(typography.data(.caption)).foregroundStyle(theme.dim)
                    Text(finding.title)
                        .font(typography.content(.callout))
                        .foregroundStyle(theme.text)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    // Beside the finding's title: two thirds of its size.
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: typography.points(.callout) * 2 / 3))
                        .foregroundStyle(theme.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    field("Problem", finding.problem)
                    field("Use case", finding.useCase)
                    field("Impact", finding.impact)
                    field("Resolution", finding.resolution)
                    if let decision = finding.userDecision {
                        field("Your decision", decision)
                    }
                }
                .padding(.leading, theme.space.m)
            }
        }
    }

    private func field(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            SectionLabel(label)
            Text(text)
                .font(typography.content(.callout))
                .foregroundStyle(theme.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var severityLabel: String {
        switch finding.severity {
        case .blocking: "Blocking"
        case .note: "Note"
        }
    }

    private var severityRole: Role {
        switch finding.severity {
        case .blocking: .danger
        case .note: .quiet
        }
    }
}
