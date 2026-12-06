import PitonKit
import SwiftUI

/// The context panel's boxes, one view each. Each takes its slice of the session's context and whether it's extended;
/// the panel (`ContextPanel`) orders them and hides the ones with nothing to show.

/// The work item, its Phase, its pull requests (one flat, several as a sublist), and its branch; extended, its plan and
/// each pull request's checks.
struct WorkBox: View {
    let work: SessionContext.Work
    let checkedAt: UInt64?
    /// Failed tracker or forge reads: the live facts shown are the last good ones. A warning mark in the header says so.
    let problems: [SessionContext.Problem]
    @Binding var extended: Bool

    var body: some View {
        PitonBox(
            title: "Work", note: checkedAt.map { RelativeAge.ago(since: date($0), now: .now) },
            noteDetails: checkedAt.map { RelativeAge.updated(date($0), now: .now) }, problem: problem,
            extended: $extended
        ) {
            PitonBoxRow(
                work.item.reference ?? work.item.title, detail: work.item.reference == nil ? nil : work.item.title,
                systemImage: "smallcircle.filled.circle", link: work.item.url
            ) {
                if let status = work.item.status { PitonChip(status, role: .accent) }
            }
            if let phase = work.item.phase {
                PitonBoxDivider()
                PitonBoxRow("Phase", systemImage: "circle.lefthalf.filled") { PitonChip(phase) }
            }
            if extended, let plan = work.plan {
                PitonBoxDivider()
                PitonBoxRow("Plan", systemImage: "list.bullet", link: plan) {
                    Image(systemName: "arrow.up.right").font(.caption)
                }
            }
            switch work.pullRequests.count {
            case 0:
                EmptyView()
            case 1:
                PitonBoxDivider()
                pull(work.pullRequests[0], systemImage: "arrow.triangle.pull", indent: false)
            default:
                PitonBoxDivider()
                PitonBoxRow("Pull requests", systemImage: "arrow.triangle.pull") {
                    Text(countLabel).font(.caption).monospacedDigit()
                }
                ForEach(listedPulls) { pull($0, systemImage: nil, indent: true) }
            }
            if let branch = work.branch {
                PitonBoxDivider()
                PitonBoxRow(.flow(from: branch.name, to: branch.target), systemImage: "arrow.branch")
            }
        }
    }

    /// The sublist's rows: all of them when extended; otherwise the open ones (open or draft, or not read yet), since a
    /// parent's finished children's PRs can be many.
    private var listedPulls: [SessionContext.PullRequest] {
        guard !extended else { return work.pullRequests }
        return work.pullRequests.filter { pull in
            switch pull.state {
            case .open?, .draft?, nil: true
            case .merged?, .closed?: false
            }
        }
    }

    /// How many are merged of all: what's finished, so a parent whose children all shipped reads `10/10 merged`
    /// (`0 open of 10` read as nothing done). A closed one counts in the total, not as merged.
    private var countLabel: String {
        let merged = work.pullRequests.filter { pull in
            switch pull.state {
            case .merged?: true
            case .open?, .draft?, .closed?, nil: false
            }
        }
        return "\(merged.count)/\(work.pullRequests.count) merged"
    }

    private func pull(_ pull: SessionContext.PullRequest, systemImage: String?, indent: Bool) -> some View {
        let detail = [pull.child, extended ? pull.checks.map(checks) : nil].compactMap { $0 }.joined(separator: " · ")
        return PitonBoxRow(
            "#\(pull.number)", detail: detail.isEmpty ? nil : detail, systemImage: systemImage,
            link: pull.url, indent: indent
        ) {
            if let state = pull.state { PitonChip(state.label, role: state.role) }
        }
    }

    private func checks(_ checks: SessionContext.Checks) -> String {
        switch checks {
        case .passing: "checks passing"
        case .failing: "checks failing"
        case .pending: "checks running"
        }
    }

    /// What failed, said for a tooltip: each role's message, and that what's shown is the last good read.
    private var problem: String? {
        guard !problems.isEmpty else { return nil }
        let lines = problems.map { problem in
            let role =
                switch problem.role {
                case "tracker": "The tracker"
                case "forge": "The forge"
                default: problem.role
                }
            return "\(role) couldn't be read: \(problem.message)"
        }
        return (lines + ["Status and pull requests are as of the last read that worked."]).joined(separator: "\n")
    }

    private func date(_ ms: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }
}

extension SessionContext.PullState {
    var label: String {
        switch self {
        case .open: "Open"
        case .draft: "Draft"
        case .merged: "Merged"
        case .closed: "Closed"
        }
    }

    var role: Role {
        switch self {
        case .open: .success
        case .draft, .closed: .quiet
        case .merged: .info
        }
    }
}

/// The total diff against the base; extended, the biggest files and how many are uncommitted.
struct ChangesBox: View {
    let changes: SessionContext.Changes
    @Binding var extended: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        PitonBox(title: "Changes vs \(changes.base)", extended: $extended) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.m) {
                Text("+\(changes.added)").foregroundStyle(theme.success.fg)
                Text("−\(changes.removed)").foregroundStyle(theme.danger.fg)
                Spacer(minLength: theme.space.s)
                Text(changes.files == 1 ? "1 file" : "\(changes.files) files")
                    .font(theme.typography.data(.caption))
                    .foregroundStyle(theme.dim)
            }
            .font(theme.typography.data(.body).weight(.semibold))
            .padding(.horizontal, theme.space.m)
            .padding(.vertical, theme.space.s)
            if extended {
                PitonBoxDivider()
                VStack(alignment: .leading, spacing: theme.space.xs) {
                    ForEach(changes.listed) { file in
                        HStack(spacing: theme.space.s) {
                            Text(file.path).lineLimit(1).truncationMode(.head).tooltipWhenCut(file.path)
                            Spacer(minLength: theme.space.s)
                            Text("+\(file.added)").foregroundStyle(theme.success.fg)
                            Text("−\(file.removed)").foregroundStyle(theme.danger.fg)
                        }
                    }
                    let more = changes.files - UInt64(changes.listed.count)
                    let footer = [
                        more > 0 ? "+ \(more) more" : nil,
                        changes.uncommitted > 0 ? "\(changes.uncommitted) uncommitted" : nil,
                        changes.ahead > 0 || changes.behind > 0 ? "↑\(changes.ahead) ↓\(changes.behind)" : nil,
                    ].compactMap { $0 }
                    if !footer.isEmpty {
                        Text(footer.joined(separator: " · ")).foregroundStyle(theme.dim)
                    }
                }
                .font(theme.typography.data(.caption))
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, theme.space.m)
                .padding(.vertical, theme.space.s)
            }
        }
    }
}

/// The context window's use; extended, the session's tokens, cost, and tool calls.
struct ContextUseBox: View {
    let usage: SessionContext.ContextUse
    @Binding var extended: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        PitonBox(title: "Context", extended: $extended) {
            PitonMeter(
                label: "Window", value: windowValue, fraction: usage.percent.map { $0 / 100 },
                zone: usage.zone ?? .normal)
            if extended {
                PitonBoxDivider()
                HStack(spacing: 0) {
                    stat(Self.compact(usage.totalTokens), "tokens")
                    stat(Self.dollars(usage.cost), "cost")
                    stat("\(usage.toolCalls)", "tool calls")
                }
            }
        }
    }

    private var windowValue: String {
        let window = Self.compact(usage.window)
        switch (usage.tokens, usage.percent) {
        case (let tokens?, let percent?): return "\(Self.compact(tokens)) / \(window) · \(Int(percent.rounded()))%"
        case (nil, _), (_, nil): return "— / \(window)"
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        // The label first, as the box's other labels read (the header, the meters'): what it is, then the number.
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(theme.typography.content(.footnote)).foregroundStyle(theme.dim)
            Text(value).font(theme.typography.data(.body).weight(.semibold)).foregroundStyle(theme.text)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, theme.space.m)
        .padding(.vertical, theme.space.s)
    }

    /// pi's cost, in US dollars: `$104.53`, the symbol leading and a point for decimals whatever the device's region
    /// (the region's own format put `104,53 US$` on two lines).
    static func dollars(_ amount: Double) -> String {
        amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }

    /// 1900000 → "1.9M", 412000 → "412k".
    static func compact(_ n: UInt64) -> String {
        switch n {
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000).replacingOccurrences(of: ".0M", with: "M")
        case 1_000...: "\(n / 1_000)k"
        default: "\(n)"
        }
    }
}

/// The account's 5-hour and weekly limits, with when the report came and, with more than one account, whose.
struct LimitsBox: View {
    let limits: SessionContext.LimitsBox

    var body: some View {
        PitonBox(title: "Limits", note: note, noteDetails: noteDetails) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                VStack(spacing: 0) {
                    if let window = limits.fiveHour { meter("5-hour", window, now: context.date) }
                    if limits.fiveHour != nil, limits.weekly != nil { PitonBoxDivider() }
                    if let window = limits.weekly { meter("Weekly", window, now: context.date) }
                }
                .opacity(stale(context.date) ? 0.55 : 1)
            }
        }
    }

    private var reported: Date { Date(timeIntervalSince1970: TimeInterval(limits.at) / 1000) }

    private var note: String {
        [limits.scope, RelativeAge.ago(since: reported, now: .now)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The account, when the note names one (it may be cut), and when the limits were last updated.
    private var noteDetails: String {
        [limits.scope, RelativeAge.updated(reported, now: .now)].compactMap { $0 }.joined(separator: "\n")
    }

    /// Older than 15 minutes: dimmed, so an old number doesn't read as current.
    private func stale(_ now: Date) -> Bool {
        now.timeIntervalSince1970 * 1000 - Double(limits.at) > 15 * 60 * 1000
    }

    @ViewBuilder
    private func meter(_ label: String, _ window: SessionContext.Window, now: Date) -> some View {
        switch window {
        case .used(let percent, let resetsAt, let zone):
            PitonMeter(
                label: label, value: ["\(percent)%", resetsAt.map(resets)].compactMap { $0 }.joined(separator: " · "),
                fraction: Double(percent) / 100, zone: zone)
        case .reset(let at):
            PitonMeter(label: label, value: "reset at \(time(at))", fraction: 0)
        }
    }

    private func resets(_ seconds: UInt64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.weekday(.abbreviated))
    }

    private func time(_ seconds: UInt64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .omitted, time: .shortened)
    }
}

/// Sandbox or host, the clients, and fnox: three tags with their details on hover; extended, one row each.
struct EnvironmentBox: View {
    let environment: SessionContext.Environment
    @Binding var extended: Bool
    @Environment(\.theme) private var theme

    struct Tag: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let details: String
        let tint: Color?
    }

    var body: some View {
        PitonBox(title: "Environment", extended: $extended) {
            if extended {
                // One fact per row, named, its value on the right; its items (presets, clients, secrets) as a cloud of
                // badges under it, lined up with its label, so they read apart from the facts' names. Hairlines only
                // between facts.
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                    if index > 0 { PitonBoxDivider() }
                    PitonBoxRow(group.label, systemImage: group.symbol) {
                        Text(group.value)
                            .font(theme.typography.data(.caption))
                            .foregroundStyle(group.tint ?? theme.dim)
                            .lineLimit(1)
                    }
                    if !group.items.isEmpty {
                        PitonFlow(spacing: theme.space.xs + 2, lineSpacing: theme.space.xs + 2) {
                            ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                                PitonBadge(item.text, systemImage: item.symbol, lettering: .verbatim)
                                    .pitonTooltip(item.details)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, theme.space.m + theme.length("font.body.size") + theme.space.s + 2)
                        .padding(.trailing, theme.space.m)
                        .padding(.bottom, theme.space.s)
                    }
                }
            } else {
                PitonTags(
                    tags: tags, symbol: \.symbol, title: \.title, details: \.details, tint: \.tint)
            }
        }
    }

    /// One fact of the extended form: its row (symbol, name, value) and its items.
    struct Group {
        let symbol: String
        let label: String
        let value: String
        var tint: Color?
        var items: [Item] = []
    }

    /// An item under a fact, as a badge: a preset, a client (its kind's symbol, the kind in its tooltip), a secret.
    struct Item {
        let text: String
        var symbol: String?
        var details: String?
    }

    /// The extended form: where it runs and with what presets, the clients by name, and the proxy with its secrets.
    private var groups: [Group] {
        let mode =
            switch environment.mode {
            case .host:
                Group(
                    symbol: "exclamationmark.shield", label: "Host", value: "outside the sandbox",
                    tint: theme.warning.fg)
            case .sandbox(let profile, let presets):
                Group(
                    symbol: "checkmark.shield", label: "Sandbox", value: "\(profile) profile",
                    items: presets.map { Item(text: $0) })
            }
        let clients = Group(
            symbol: "macbook.and.iphone", label: "Clients",
            value: environment.clients.isEmpty ? "none" : "\(environment.clients.count)",
            items: environment.clients.map { Item(text: $0.label, symbol: $0.symbol, details: $0.kindLabel) })
        let proxy =
            switch environment.fnox {
            case .off: Group(symbol: "key", label: "Credential proxy", value: "off")
            case .on(let secrets):
                Group(
                    symbol: "key.fill", label: "Credential proxy", value: "fnox",
                    items: secrets.map { Item(text: $0) })
            }
        return [mode, clients, proxy]
    }

    private var tags: [Tag] {
        let mode: Tag =
            switch environment.mode {
            case .host:
                Tag(
                    id: "mode", symbol: "exclamationmark.shield", title: "Host", details: "Runs outside the sandbox",
                    tint: theme.warning.fg)
            case .sandbox(let profile, let presets):
                Tag(
                    id: "mode", symbol: "checkmark.shield", title: "Sandbox",
                    details: (["profile: \(profile)"]
                        + (presets.isEmpty ? [] : ["presets: \(presets.joined(separator: ", "))"]))
                        .joined(separator: "\n"),
                    tint: nil)
            }
        let clients = Tag(
            id: "clients", symbol: "macbook.and.iphone", title: "\(environment.clients.count)",
            details: environment.clients.isEmpty
                ? "No clients" : environment.clients.map(\.label).joined(separator: "\n"),
            tint: nil)
        let fnox: Tag =
            switch environment.fnox {
            case .off:
                Tag(id: "fnox", symbol: "key", title: "fnox off", details: "No credential proxy", tint: theme.dim)
            case .on(let secrets):
                Tag(
                    id: "fnox", symbol: "key.fill", title: "fnox",
                    details: secrets.isEmpty ? "Credential proxy on" : secrets.joined(separator: "\n"), tint: nil)
            }
        return [mode, clients, fnox]
    }
}

extension SessionContext.ClientKind {
    /// The client by name: the device's own name when it sent one, else its kind.
    var label: String {
        switch self {
        case .app(_, let name?): name
        case .app, .attached: kindLabel
        }
    }

    /// Its kind's symbol, on its badge.
    var symbol: String {
        switch self {
        case .app(let device, _):
            switch device {
            case "iphone": "iphone"
            case "ipad": "ipad"
            default: "laptopcomputer"
            }
        case .attached: "terminal"
        }
    }

    /// What kind of client it is.
    var kindLabel: String {
        switch self {
        case .app(let device, _):
            switch device {
            case "mac": "Mac"
            case "iphone": "iPhone"
            case "ipad": "iPad"
            default: device
            }
        case .attached: "Neovim or terminal"
        }
    }
}
