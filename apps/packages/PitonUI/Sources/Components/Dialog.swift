import SwiftUI

/// A question over everything, centered on the theme's scrim: a title, a message, optional content (a list of grants,
/// of files), and its buttons: Cancel, then the actions, the primary one filled and holding keyboard focus, so ↩ runs it.
/// Esc and ⌘W cancel through the window's modal stack, as every modal does: present it with `.pitonDialog`, which joins
/// the stack. A click on the scrim cancels.
struct PitonDialog<Content: View>: View {
    let title: String
    var message: String?
    let actions: [DialogAction]
    let content: Content
    let cancel: () -> Void
    @FocusState private var focused: String?
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            theme.scrim
                .ignoresSafeArea()
                .onTapGesture(perform: cancel)
            VStack(alignment: .leading, spacing: theme.space.m) {
                Text(title)
                    .font(theme.typography.content(.headline))
                    .foregroundStyle(theme.text)
                if let message {
                    Text(message)
                        .font(theme.typography.content(.callout))
                        .foregroundStyle(theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                FittedScroll(min: 0, max: theme.length("overlay.width") * 0.6) {
                    content
                }
                HStack(spacing: theme.space.s) {
                    Spacer()
                    Button("Cancel", action: cancel)
                        .buttonStyle(PitonButton(.ghost, role: .quiet))
                        .keyboardShortcut(.cancelAction)
                    ForEach(actions) { action in
                        Button(action.title, action: action.run)
                            .buttonStyle(PitonButton(action.primary ? .filled : .outline, role: action.role))
                            .focused($focused, equals: action.id)
                            .modifier(DialogDefaultAction(primary: action.primary))
                    }
                }
            }
            .padding(theme.space.l)
            .frame(maxWidth: theme.length("overlay.width") * 0.8)
            .pitonShape(.m, fill: theme.color("overlay.background"))
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .padding(theme.space.l)
        }
        .task {
            // The primary button joins the window a moment after the dialog appears.
            await Task.yield()
            focused = actions.first(where: \.primary)?.id
        }
    }
}

/// A dialog's primary action answers ↩.
private struct DialogDefaultAction: ViewModifier {
    let primary: Bool

    func body(content: Content) -> some View {
        if primary { content.keyboardShortcut(.defaultAction) } else { content }
    }
}

/// One of a dialog's buttons: the primary one is filled and answers ↩.
struct DialogAction: Identifiable {
    let title: String
    var role: Role = .accent
    var primary = false
    let run: () -> Void

    var id: String { title }
}

/// The dialog over the whole window: what any screen asks there (`ActionHandler.dialog`), drawn once by the window, over
/// the sidebar too. `content` is the dialog; `cancel` is what Esc, ⌘W, and a click outside do.
@MainActor
struct WindowDialog: Identifiable {
    let id = UUID()
    let content: AnyView
    let cancel: () -> Void

    init<Content: View>(_ content: Content, cancel: @escaping () -> Void) {
        self.cancel = cancel
        self.content = AnyView(content)
    }
}

extension View {
    /// Draws the window's dialog over this view (the window's root) while one is open, on the modal stack.
    func windowDialog(_ dialog: WindowDialog?) -> some View {
        overlay {
            if let dialog {
                dialog.content
                    .id(dialog.id)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: dialog?.id)
        .modalDismissal(isPresented: dialog != nil) { dialog?.cancel() }
    }
}
