import SwiftUI

/// Nothing to show: a symbol, a title, and an optional hint, centered in the space it gets. `compact` fits a short list
/// (a selector's, at its minimum height): a smaller symbol and title, no outer padding.
struct PitonEmptyState: View {
    enum Size {
        /// A screen or a pane.
        case regular
        /// A selector's list.
        case compact
    }

    /// What it shows above the title.
    enum Symbol {
        /// An SF Symbol, by name.
        case system(String)
        /// The agent's robot (`RobotMark`).
        case robot
    }

    let title: String
    var symbol: Symbol
    var hint: String?
    var size: Size
    @Environment(\.theme) private var theme

    init(_ title: String, systemImage: String, hint: String? = nil, size: Size = .regular) {
        self.init(title, symbol: .system(systemImage), hint: hint, size: size)
    }

    init(_ title: String, symbol: Symbol, hint: String? = nil, size: Size = .regular) {
        self.title = title
        self.symbol = symbol
        self.hint = hint
        self.size = size
    }

    var body: some View {
        VStack(spacing: size == .regular ? theme.space.s : theme.space.xs) {
            Group {
                switch symbol {
                case .system(let name):
                    Image(systemName: name).font(.system(size: symbolSize, weight: .light))
                case .robot:
                    RobotMark(size: symbolSize)
                }
            }
            .foregroundStyle(theme.dim)
            Text(title)
                .font(theme.typography.content(size == .regular ? .headline : .callout))
                // A compact one is muted like the symbol: it's a note in a list, not a screen's message.
                .foregroundStyle(size == .regular ? theme.secondary : theme.dim)
                .multilineTextAlignment(.center)
                // Its own width, never squeezed to the symbol's.
                .fixedSize(horizontal: true, vertical: false)
            if let hint {
                Text(hint)
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(theme.dim)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(size == .regular ? theme.space.xl : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var symbolSize: CGFloat {
        switch size {
        case .regular: theme.length("font.headline.size") * 1.8
        case .compact: theme.length("font.body.size") * 1.5
        }
    }
}
