import CoreGraphics
import Testing

@testable import PitonKit
@testable import PitonUI

/// Each text size on iOS at the base of 16: the size it had before roles.
private let mobile: [TextSize: CGFloat] = [
    .headline: 17, .body: 16, .callout: 15, .footnote: 13, .caption: 12, .label: 10,
    .sessionCardTitle: 16,
    .widget(.text): 15, .widget(.value): 12, .widget(.figure): 16, .widget(.note): 13,
    .message(.text): 16, .message(.heading): 17, .message(.subheading): 15,
    .conversationCode(.text): 13, .conversationCode(.output): 12,
]

/// The built-in theme's Mac sizes: session names and widget text a point smaller, what follows them in whole points.
private let mac: [TextSize: CGFloat] = mobile.merging([
    .sessionCardTitle: 15,
    .widget(.text): 14, .widget(.value): 12, .widget(.figure): 15, .widget(.note): 12,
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
    "session-list.card.title.size": 16, "session.widget.text.size": 15, "conversation.message.text.size": 16,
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
    tokens["session.widget.text.size"] = 18
    let typography = typography(tokens)
    for size in TextSize.allCases {
        let expected: CGFloat =
            switch size {
            case .widget(.text): 18
            case .widget(.value): 15
            case .widget(.figure): 19
            case .widget(.note): 16
            case .headline, .body, .callout, .footnote, .caption, .label, .sessionCardTitle, .message,
                .conversationCode:
                mobile[size] ?? 0
            }
        #expect(typography.points(size) == expected, "\(size)")
    }
}
