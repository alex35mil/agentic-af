import PitonKit
import SwiftUI

/// A session in the session list, as a tile: in its normal form where it runs and its state, its title, then its item,
/// mode, and clients, with the draft mark and last activity on the right; in its compact form one line
/// (`[layout] session_cards`). Where it runs is an uppercase label, like its state across from it. Selection is the
/// tile's leading accent bar, nothing else.
struct SessionCard: View {
    let session: SessionEntry
    let selected: Bool
    let cards: SessionCards
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        Group {
            switch cards {
            case .normal: normal
            case .compact: compact
            }
        }
        .padding(.vertical, padding.vertical)
        .padding(.leading, padding.leading)
        .padding(.trailing, padding.trailing)
        .pitonTile(selected ? .selected : .plain, clickable: true)
    }

    private var normal: some View {
        VStack(alignment: .leading, spacing: theme.space.xs + 2) {
            HStack(spacing: theme.space.s) {
                SectionLabel(session.checkout.label, color: theme.secondary)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: theme.space.s)
                StatusDot(state: session.state)
                SectionLabel(session.state.label, color: theme.state(session.state))
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(session.displayTitle)
                .font(typography.content(.sessionCardTitle))
                .foregroundStyle(session.isStopped ? theme.secondary : theme.text)
                .lineLimit(1)
            HStack(spacing: theme.space.s + 2) {
                if let reference = session.item?.reference {
                    Text(reference)
                }
                LaunchModeMark(mode: session.mode)
                if let clients = session.live?.clients, clients > 0 {
                    ClientsMark(count: clients)
                }
                Spacer(minLength: theme.space.s)
                if session.draft != nil { DraftMark() }
                if let at = session.messageAt { LastMessage(at: at) }
            }
            .foregroundStyle(theme.dim)
            .marksKeepLineHeight()
            // After the wrapper, so its hidden line is caption-size too.
            .font(typography.data(.caption))
        }
    }

    private var compact: some View {
        HStack(spacing: theme.space.s) {
            StatusDot(state: session.state)
            Text(session.displayTitle)
                .font(typography.content(.sessionCardTitle))
                .foregroundStyle(session.isStopped ? theme.secondary : theme.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            if session.draft != nil { DraftMark().font(typography.data(.caption)) }
        }
        .marksKeepLineHeight()
    }

    private var padding: (vertical: CGFloat, leading: CGFloat, trailing: CGFloat) {
        switch cards {
        case .normal: (theme.space.s + 2, theme.space.m + 2, theme.space.m)
        case .compact: (theme.space.s - 1, theme.space.m, theme.space.s + 2)
        }
    }
}

/// A session not created yet, in the session list: where it'll run and its first line, as a session card draws them.
struct DraftCard: View {
    let draft: Draft
    let selected: Bool
    let cards: SessionCards
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        Group {
            switch cards {
            case .normal:
                VStack(alignment: .leading, spacing: theme.space.xs + 2) {
                    HStack(spacing: theme.space.s) {
                        SectionLabel(checkoutLabel, color: theme.secondary)
                            .truncationMode(.middle)
                        Spacer(minLength: theme.space.s)
                        SectionLabel("Draft", color: theme.secondary)
                    }
                    title
                }
                .padding(.vertical, theme.space.s + 2)
                .padding(.leading, theme.space.m + 2)
                .padding(.trailing, theme.space.m)
            case .compact:
                HStack(spacing: theme.space.s) {
                    DraftMark().font(typography.data(.caption)).foregroundStyle(theme.dim)
                    title
                    Spacer(minLength: 0)
                }
                .padding(.vertical, theme.space.s - 1)
                .padding(.leading, theme.space.m)
                .padding(.trailing, theme.space.s + 2)
            }
        }
        .pitonTile(selected ? .selected : .plain, clickable: true)
    }

    private var title: some View {
        Text(draft.text.split(separator: "\n").first.map(String.init) ?? "")
            .font(typography.content(.sessionCardTitle))
            .foregroundStyle(theme.text)
            .lineLimit(1)
    }

    private var checkoutLabel: String {
        switch draft.target {
        case .newSession(let session): session.checkout.label
        case .session: ""
        }
    }
}

/// A parent's group in the session list: a larger tile on a deeper fill holding its sessions' cards. On top, the
/// parent's own session's card when it has one (`top`, drawn by the list so it selects as any card does), else a header
/// with the parent's kind, reference, and title that selects nothing; then its children's cards.
struct ParentCard<Top: View, Children: View>: View {
    let parent: SessionGroup.Parent
    let hasSession: Bool
    @ViewBuilder var top: () -> Top
    @ViewBuilder var children: () -> Children
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            HStack(spacing: theme.space.s) {
                PitonBadge(parent.kind.label, role: .info)
                if !hasSession {
                    Text([parent.reference, parent.title].compactMap { $0 }.joined(separator: "  "))
                        .font(typography.content(.callout).weight(.semibold))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, theme.space.s)
            .padding(.top, theme.space.xs + 2)
            top()
            children()
        }
        .padding(theme.space.xs)
        .pitonTile(.nested)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(parent.kind.label) \(parent.reference ?? "") \(parent.title)")
    }
}

extension SessionGroup.Kind {
    var label: String {
        switch self {
        case .epic: "Epic"
        case .task: "Parent Task"
        }
    }
}

/// A symbol on a card's line. It takes no height of its own: some symbols are taller than the line's text in some fonts
/// (`square.and.pencil` in Berkeley Mono at 12 pt is 15 pt over the text's 14), and a mark appearing must never change
/// the card's height. The line keeps its text's height with `marksKeepLineHeight()`.
private struct CardMark: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .frame(height: 0)
    }
}

extension View {
    /// A card's line as tall as one line of its text, with or without marks (`CardMark`) or text in it: a hidden line
    /// of text under it sets the height (a background wouldn't: it never sizes its view).
    fileprivate func marksKeepLineHeight() -> some View {
        ZStack(alignment: .leading) {
            Text(verbatim: " ").hidden()
            self
        }
    }
}

/// The mark of an unsent draft in a session's prompt box: the host keeps it, so every device shows it.
private struct DraftMark: View {
    var body: some View {
        CardMark(systemName: "square.and.pencil")
            .accessibilityLabel("Unsent draft")
    }
}

/// Where the session runs, shown only outside the sandbox (the default): host, in the warning color.
private struct LaunchModeMark: View {
    let mode: LaunchMode
    @Environment(\.theme) private var theme

    var body: some View {
        switch mode {
        case .sandbox: EmptyView()
        case .host:
            CardMark(systemName: "exclamationmark.shield")
                .foregroundStyle(theme.warning.fg)
                .accessibilityLabel("Runs on the host")
                .help("Runs on the host, outside the sandbox")
        }
    }
}

/// The clients attached to a session: the devices symbol, then the count.
private struct ClientsMark: View {
    let count: Int
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.xs) {
            CardMark(systemName: "macbook.and.iphone")
            Text("\(count)")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) clients attached")
    }
}

/// When a session's conversation last moved (its newest message), relative to now; a restart or a stop doesn't change
/// it.
private struct LastMessage: View {
    let at: UInt64

    var body: some View {
        let date = Date(timeIntervalSince1970: TimeInterval(at) / 1000)
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(RelativeAge.short(since: date, now: context.date))
        }
        .help(date.formatted(date: .abbreviated, time: .shortened))
    }
}

extension Checkout {
    /// How a card names where the session runs.
    var label: String {
        switch self {
        case .source: "source"
        case .newWorker: "new worker"
        case .worker(let name): name
        }
    }
}

extension CheckoutChoice {
    /// How a card names where a session not created yet will run, as `Checkout.label` does for one that exists.
    var label: String {
        switch self {
        case .source: "source"
        case .newWorker: "new worker"
        case .worker(let name): name
        }
    }
}
