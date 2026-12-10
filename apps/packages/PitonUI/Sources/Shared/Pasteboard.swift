#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The system pasteboard: what the apps' Copy actions write to. Tests swap `write` for a local one, so running them
/// never replaces what the user copied.
enum Pasteboard {
    @MainActor static var write: (String) -> Void = { text in
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #else
            UIPasteboard.general.string = text
        #endif
    }

    @MainActor
    static func copy(_ text: String) {
        write(text)
    }
}
