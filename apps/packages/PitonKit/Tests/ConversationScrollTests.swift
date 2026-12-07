import CoreGraphics
import Testing

@testable import PitonKit

/// A conversation 1,000 pt tall in a 400 pt frame, scrolled to `at` (content space, no insets).
private func metrics(at: CGFloat, content: CGFloat = 1000, visible: CGFloat = 400) -> ScrollMetrics {
    ScrollMetrics(offset: at, visible: visible, content: content, insetTop: 0, insetBottom: 0)
}

/// A conversation that opened and settled: following, shown.
private func opened() -> ConversationScroll {
    var scroll = ConversationScroll()
    _ = scroll.handle(.settled)
    return scroll
}

/// A session opens hidden, following its end as the snapshot arrives and items measure themselves, and shows once it
/// settles, already at the end: it no longer visibly scrolls there. The user can't scroll a hidden conversation.
@Test func opensHiddenUntilItSettlesAtTheEnd() {
    var scroll = ConversationScroll()
    #expect(!scroll.shows)
    #expect(scroll.handle(.follow) == .toBottom)
    #expect(scroll.mode == .opening, "still opening")
    #expect(scroll.handle(.geometry(metrics(at: 0))) == .toBottom)
    #expect(scroll.handle(.geometry(metrics(at: 600, content: 1400))) == .toBottom, "grew as items measured")
    _ = scroll.handle(.userScrolling)
    #expect(scroll.mode == .opening)
    _ = scroll.handle(.geometry(metrics(at: 1000, content: 1400)))
    #expect(scroll.handle(.settled) == nil, "at the end already")
    #expect(scroll.shows)
    #expect(scroll.mode == .following)
    #expect(!scroll.offersBottom)
}

/// A session the store kept (switched back to) shows at once, following its end: no hidden wait.
@Test func aKeptSessionShowsAtOnce() {
    var scroll = ConversationScroll(start: .following)
    #expect(scroll.shows)
    #expect(scroll.mode == .following)
    #expect(scroll.handle(.geometry(metrics(at: 0))) == .toBottom, "it follows its end as items measure")
    #expect(scroll.handle(.settled) == nil, "nothing to settle")
}

/// Settling short of the end (the last growth came after the last scroll) catches up as it shows.
@Test func settlingCatchesUp() {
    var scroll = ConversationScroll()
    _ = scroll.handle(.geometry(metrics(at: 300)))
    #expect(scroll.handle(.settled) == .toBottom)
    #expect(scroll.handle(.settled) == nil, "once")
}

/// Opening follows, and every later growth (an item measuring itself after it shows) goes back to the end: a single
/// scroll on opening landed short of a long session's end.
@Test func followsTheEndAsTheContentGrows() {
    var scroll = opened()
    #expect(scroll.handle(.follow) == .toBottom)
    #expect(scroll.handle(.geometry(metrics(at: 600))) == nil, "already at the end")
    #expect(scroll.handle(.geometry(metrics(at: 600, content: 1300))) == .toBottom, "it grew under the end")
    #expect(scroll.handle(.geometry(metrics(at: 900, content: 1300))) == nil)
    #expect(scroll.handle(.geometry(metrics(at: 900, content: 1300, visible: 300))) == .toBottom, "the box grew")
    #expect(!scroll.offersBottom)
}

/// SwiftUI's `containerSize` is already without the insets: under the Mac's toolbar (a 66 pt top inset) the end is at
/// content − container, as an AppKit probe read it (offset 3280, container 454, content 3800). Counting the inset again
/// put the end past where it is, so the conversation never counted as at its end.
@Test func theEndUnderAToolbar() {
    let end = ScrollMetrics(offset: 3280, visible: 454, content: 3800, insetTop: 66, insetBottom: 0)
    #expect(end.furthest == 3346)
    #expect(end.atBottom)
    var scroll = opened()
    _ = scroll.handle(.follow)
    #expect(scroll.handle(.geometry(end)) == nil, "at the end, nothing to scroll")
    #expect(!scroll.offersBottom)
}

/// A conversation shorter than its frame is never scrolled: doing so fed back into layout until AppKit gave up.
@Test func leavesAShortConversationAlone() {
    var scroll = opened()
    _ = scroll.handle(.follow)
    #expect(scroll.handle(.geometry(metrics(at: 0, content: 200))) == nil)
    #expect(scroll.handle(.geometry(metrics(at: 0, content: 300))) == nil)
}

/// Geometry alone never stops the following: a lazy conversation moves its own offset as items measure themselves (61 pt
/// with the content unchanged, in an AppKit probe). Reading that as the user's scroll stopped the following at random.
@Test func aLazyOffsetShiftKeepsFollowing() {
    var scroll = opened()
    _ = scroll.handle(.follow)
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.geometry(metrics(at: 539))) == .toBottom)
    #expect(scroll.mode == .following)
    #expect(!scroll.offersBottom)
}

/// The user scrolling up stops the following: new content doesn't move the conversation, the ↓ button shows, and a
/// resize of the box keeps the bottom edge's content where it was.
@Test func readingStaysWhereTheUserLeftIt() {
    var scroll = opened()
    _ = scroll.handle(.follow)
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.userScrolling) == nil)
    #expect(!scroll.offersBottom, "still at the end")
    #expect(scroll.handle(.geometry(metrics(at: 300))) == nil, "the user's scroll is theirs")
    #expect(scroll.offersBottom)
    #expect(scroll.handle(.userIdle) == nil)
    #expect(scroll.mode == .reading)
    #expect(scroll.handle(.geometry(metrics(at: 300, content: 1500))) == nil, "streaming doesn't pull it down")
    #expect(scroll.handle(.geometry(metrics(at: 300, content: 1500, visible: 350))) == .to(y: 350), "edge kept")
}

/// Scrolling down by hand to the end follows again, even when the content grew under the end as the scroll came to
/// rest (the items above measuring): where the user's movement left it decides, and the growth is caught up with.
@Test func scrollingBackToTheEndFollowsAgain() {
    var scroll = opened()
    _ = scroll.handle(.geometry(metrics(at: 600)))
    _ = scroll.handle(.userScrolling)
    _ = scroll.handle(.geometry(metrics(at: 200)))
    _ = scroll.handle(.userIdle)
    #expect(scroll.mode == .reading)
    _ = scroll.handle(.userScrolling)
    _ = scroll.handle(.geometry(metrics(at: 599)))
    #expect(!scroll.offersBottom, "the \u{2193} button goes as the end is reached")
    _ = scroll.handle(.geometry(metrics(at: 599, content: 1400)))
    #expect(!scroll.offersBottom, "growth under a still offset doesn't bring it back")
    #expect(scroll.handle(.userIdle) == .toBottom)
    #expect(scroll.mode == .following)
}

/// The ↓ button follows from anywhere, as does sending a message.
@Test func followFromReading() {
    var scroll = opened()
    _ = scroll.handle(.geometry(metrics(at: 600)))
    _ = scroll.handle(.userScrolling)
    _ = scroll.handle(.geometry(metrics(at: 100)))
    _ = scroll.handle(.userIdle)
    #expect(scroll.offersBottom)
    #expect(scroll.handle(.follow) == .toBottom)
    #expect(scroll.mode == .following)
    #expect(!scroll.offersBottom)
}

/// Reading a conversation that got shorter than its frame has nothing to read away from: it follows.
@Test func readingAShortConversationFollows() {
    var scroll = opened()
    _ = scroll.handle(.geometry(metrics(at: 600)))
    _ = scroll.handle(.userScrolling)
    _ = scroll.handle(.geometry(metrics(at: 100)))
    _ = scroll.handle(.userIdle)
    #expect(scroll.handle(.geometry(metrics(at: 0, content: 300))) == nil)
    #expect(scroll.mode == .following)
}
