#if os(macOS)
    import AppKit
    import PitonKit
    import SwiftUI
    import Testing

    @testable import PitonUI

    /// A picker's menu is as wide as its widest entry within its bounds, so entries read in full; a standard menu keeps
    /// its width.
    @MainActor
    struct MenuWidthTests {
        private func entry(_ title: String, _ shortcut: String?) throws -> MenuEntry {
            MenuEntry(
                id: title, title: title, shortcut: try shortcut.map { try KeySequence(parsing: $0) }, run: {})
        }

        /// The menu's width once laid out: its measurement of the rows lands after the first pass.
        private func width(_ entries: [MenuEntry], _ menuWidth: PitonMenuList.MenuWidth) async -> CGFloat {
            let host = NSHostingView(
                rootView: PitonMenuList(entries: entries, title: "Piton", search: .always, width: menuWidth, close: {}))
            host.frame = CGRect(x: 0, y: 0, width: 1000, height: 600)
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(20))
            }
            return host.fittingSize.width
        }

        @Test func aPickersMenuFitsItsWidestEntry() async throws {
            let fitting = PitonMenuList.MenuWidth.fitting(min: 320, max: 480)
            let short = [try entry("Open", "return")]
            let long = [
                try entry("Empty Prompt in New Worker", "command+return"),
                try entry("Empty Prompt in Existing Worker\u{2026}", "option+command+return"),
            ]
            let huge = [try entry(String(repeating: "Very Long Entry Title ", count: 6), "option+command+return")]
            #expect(await width(short, fitting) == 320, "never under the minimum")
            let wide = await width(long, fitting)
            #expect(wide > 320 && wide < 480, "the widest entry in full: \(wide)")
            #expect(await width(huge, fitting) == 480, "never over the maximum")
            // A standard menu (a select's) keeps its width whatever its entries.
            let standard = await width(long, .standard)
            #expect(standard >= 240 && standard <= 300, "\(standard)")
        }
    }
#endif
