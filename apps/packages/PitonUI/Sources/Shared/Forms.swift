import SwiftUI

/// A settings form on the theme's surfaces: grouped, on the canvas, every row in the panel color. Use it instead of
/// `Form` everywhere: the system's grouped form draws its own background and row color (near-black on iOS in dark, a
/// gray overlay on the Mac), which no theme reaches. A row that sets its own `listRowBackground` keeps it.
struct PitonForm<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            // A Group hands the modifier to each section, and a section to each row.
            Group { content() }
                .listRowBackground(theme.raised)
        }
        .formStyle(.grouped)
        .themedForm()
    }
}

/// A list of rows on the theme's surfaces, as `PitonForm` is for forms: the canvas behind, rows in the panel color.
/// With `selection`, rows are selectable as in `List(selection:)`.
struct PitonList<Selection: Hashable, Content: View>: View {
    let selection: Binding<Selection?>?
    @ViewBuilder let content: () -> Content
    @Environment(\.theme) private var theme

    init(selection: Binding<Selection?>, @ViewBuilder content: @escaping () -> Content) {
        self.selection = selection
        self.content = content
    }

    var body: some View {
        list
            .themedForm()
    }

    @ViewBuilder private var list: some View {
        if let selection {
            List(selection: selection) { rows }
        } else {
            List { rows }
        }
    }

    private var rows: some View {
        Group { content() }
            .listRowBackground(theme.raised)
    }
}

extension PitonList where Selection == Never {
    init(@ViewBuilder content: @escaping () -> Content) {
        self.selection = nil
        self.content = content
    }
}
