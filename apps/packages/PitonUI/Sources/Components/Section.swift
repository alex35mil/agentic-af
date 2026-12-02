import SwiftUI

/// Rows on a surface with hairline separators between them, under an optional header and over an optional footer:
/// the settings building block. `rows` are laid out in order; a separator goes between each two.
struct PitonSection<Rows: View>: View {
    var header: String?
    var footer: String?
    @ViewBuilder var rows: () -> Rows
    @Environment(\.theme) private var theme

    init(_ header: String? = nil, footer: String? = nil, @ViewBuilder rows: @escaping () -> Rows) {
        self.header = header
        self.footer = footer
        self.rows = rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s) {
            if let header {
                Text(header)
                    .font(theme.typography.content(.footnote).weight(.semibold))
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, theme.space.xs)
            }
            VStack(spacing: 0) {
                Group(subviews: rows()) { subviews in
                    ForEach(Array(subviews.enumerated()), id: \.offset) { index, subview in
                        if index > 0 { PitonDivider().padding(.leading, theme.space.m) }
                        subview
                    }
                }
            }
            .pitonShape(.l, fill: theme.raised)
            if let footer {
                Text(footer)
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(theme.dim)
                    .padding(.horizontal, theme.space.xs)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
