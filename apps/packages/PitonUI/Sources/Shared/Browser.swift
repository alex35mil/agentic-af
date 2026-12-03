import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The system's default browser: what the apps' Open … Page actions hand a web page to.
enum Browser {
    @MainActor
    static func open(_ link: String) {
        guard let url = URL(string: link), url.scheme == "https" || url.scheme == "http" else { return }
        #if os(macOS)
            NSWorkspace.shared.open(url)
        #else
            UIApplication.shared.open(url)
        #endif
    }
}
