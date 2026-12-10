import CoreGraphics
import Testing

@testable import PitonKit
@testable import PitonUI

/// Each text size on iOS at the base of 16: the size it had before roles.
private let mobile: [TextSize: CGFloat] = [
    .headline: 17, .body: 16, .callout: 15, .footnote: 13, .caption: 12, .label: 10,
    .sessionCardTitle: 16,
    .contextBox(.text): 15, .contextBox(.value): 12, .contextBox(.figure): 16, .contextBox(.note): 13,
    .message(.text): 16, .message(.heading): 17, .message(.subheading): 15,
    .conversationCode(.text): 13, .conversationCode(.output): 12,
]

/// The built-in theme's Mac sizes: session names and box text a point smaller, what follows them in whole points.
private let mac: [TextSize: CGFloat] = mobile.merging([
    .sessionCardTitle: 15,
    .contextBox(.text): 14, .contextBox(.value): 12, .contextBox(.figure): 15, .contextBox(.note): 12,
]) { $1 }

private func typography(_ tokens: [String: Double]) -> Typography {
    let base = ResolvedTheme.builtIn
    var values = base.tokens
    for (key, value) in tokens { values[key] = .number(value) }
    return Typography(
        ResolvedTheme(
            theme: base.theme, name: base.name, mode: base.mode, tokens: values, light: base.light, dark: base.dark))
}

/// The iOS role tokens at the base of 16.
private let mobileTokens: [String: Double] = [
    "session-list.card.title.size": 16, "context-panel.box.text.size": 15, "conversation.message.text.size": 16,
]

/// The bundled built-in theme is the Mac's: its sizes are the Mac's.
@Test func theMacsBuiltInSizes() {
    let typography = typography([:])
    #expect(Set(TextSize.allCases) == Set(mac.keys))
    for (size, points) in mac {
        #expect(typography.points(size) == points, "\(size)")
    }
}

/// With iOS's role tokens, every size is the one it had before roles.
@Test func iOSSizesAreTheSizesTheyHad() {
    let typography = typography(mobileTokens)
    for (size, points) in mobile {
        #expect(typography.points(size) == points, "\(size)")
    }
}

/// Setting one role's token changes its texts, in proportion and in whole points, and nothing else.
@Test func aRoleChangesAlone() {
    var tokens = mobileTokens
    tokens["context-panel.box.text.size"] = 18
    let typography = typography(tokens)
    for size in TextSize.allCases {
        let expected: CGFloat =
            switch size {
            case .contextBox(.text): 18
            case .contextBox(.value): 15
            case .contextBox(.figure): 19
            case .contextBox(.note): 16
            case .headline, .body, .callout, .footnote, .caption, .label, .sessionCardTitle, .message,
                .conversationCode:
                mobile[size] ?? 0
            }
        #expect(typography.points(size) == expected, "\(size)")
    }
}
