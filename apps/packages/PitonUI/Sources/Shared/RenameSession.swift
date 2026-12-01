import PitonKit
import SwiftUI

extension View {
    /// Asks for a session's new title (set `session` to show it). Any session the host keeps can be renamed, in any
    /// state; a live one's pi gets the name too.
    func renameSessionPrompt(store: Store, session: Binding<SessionEntry?>) -> some View {
        modifier(RenamePrompt(store: store, session: session))
    }
}

private struct RenamePrompt: ViewModifier {
    let store: Store
    @Binding var session: SessionEntry?
    @State private var title = ""

    func body(content: Content) -> some View {
        content
            .alert(
                "Rename session",
                isPresented: Binding(get: { session != nil }, set: { if !$0 { session = nil } }),
                presenting: session
            ) { entry in
                TextField("Title", text: $title)
                Button("Rename") {
                    let new = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !new.isEmpty else { return }
                    Task { _ = await store.rename(entry.key, title: new) }
                }
                .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: session?.key) { _, _ in title = session?.title ?? "" }
    }
}
