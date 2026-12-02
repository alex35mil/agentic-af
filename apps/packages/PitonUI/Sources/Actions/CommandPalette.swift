import PitonKit
import SwiftUI

/// One thing the palette can run: an action, or later an entry generated from data (one per project, say).
struct PaletteEntry: Identifiable {
    let id: String
    let title: String
    /// Its binding, shown on the right.
    let shortcut: String?
    let run: () -> Void
}

/// The command palette: a search field over what can run on the focus path it was opened from, each entry with its
/// shortcut. ↑ and ↓ move, Return runs; Esc, ⌘W (the window's modal stack), or a click outside closes.
struct CommandPalette: View {
    @Environment(\.theme) private var theme
    let handler: ActionHandler
    let path: [KeymapContext]
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var focused: Bool
    @Environment(\.typography) private var typography

    var body: some View {
        ZStack(alignment: .top) {
            theme.scrim
                .ignoresSafeArea()
                .onTapGesture { close() }
            VStack(spacing: 0) {
                TextField("Search actions", text: $query)
                    .textFieldStyle(.plain)
                    .font(typography.content())
                    .padding(12)
                    .focused($focused)
                    .onSubmit { run(selected) }
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.upArrow) { move(-1) }
                    // The focused field sees Esc first on iOS; the modal stack closes it, as everywhere.
                    .onKeyPress(.escape) {
                        handler.modals.closeTop()
                        return .handled
                    }
                    .onChange(of: query) { selected = 0 }
                Rectangle().fill(theme.hairline).frame(height: 1)
                if entries.isEmpty {
                    Text("No matching actions")
                        .foregroundStyle(theme.dim)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    Button {
                        run(index)
                    } label: {
                        HStack {
                            Text(entry.title).font(typography.content())
                            Spacer()
                            if let shortcut = entry.shortcut {
                                Text(shortcut).font(typography.data(.caption)).foregroundStyle(theme.dim)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(index == selected ? theme.accent.fg.opacity(0.18) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: 520)
            .background(ChamferedRectangle(cut: theme.cut.m).fill(theme.overlay))
            .overlay(
                ChamferedRectangle(cut: theme.cut.m).stroke(theme.accent.fg.opacity(0.6), lineWidth: theme.borderWidth)
            )
            .padding(.top, 80)
            .padding(.horizontal)
        }
        .onAppear { focused = true }
    }

    /// What can run on the path the palette was opened from, best match first, each with every shortcut it has there.
    /// The palette itself isn't listed.
    private var entries: [PaletteEntry] {
        let actions = AppAction.available(on: path, device: handler.store.device)
            .filter { $0 != .commandPalette && handler.canRun($0, on: path) }
        let keymap = handler.keymap
        let all = actions.map { action in
            let shortcuts = keymap.sequences(for: action, on: path).map { KeyEquivalents.display($0.sequence) }
            return PaletteEntry(
                id: action.rawValue, title: action.title,
                shortcut: shortcuts.isEmpty ? nil : shortcuts.joined(separator: "  "),
                run: { [handler, path] in handler.perform(action, on: path) })
        }
        return FuzzyMatch.rank(all, query: query, title: \.title)
    }

    private func move(_ offset: Int) -> KeyPress.Result {
        guard !entries.isEmpty else { return .handled }
        selected = min(max(selected + offset, 0), entries.count - 1)
        return .handled
    }

    private func run(_ index: Int) {
        let entries = entries
        guard entries.indices.contains(index) else { return }
        close()
        entries[index].run()
    }

    private func close() {
        handler.palette = nil
    }
}
