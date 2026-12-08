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
    #expect(scroll.handle(.appear) == .toBottom)
    #expect(scroll.mode == .opening(.end), "still opening")
    #expect(scroll.handle(.geometry(metrics(at: 0))) == .toBottom)
    #expect(scroll.handle(.geometry(metrics(at: 600, content: 1400))) == .toBottom, "grew as items measured")
    _ = scroll.handle(.userScrolling)
    #expect(scroll.mode == .opening(.end))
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
    #expect(scroll.mode == .reading(placing: nil))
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
    #expect(scroll.mode == .reading(placing: nil))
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

/// A conversation the user scrolled away from its end and left: reading at `at`, with older history above when `more`.
private func reading(at: CGFloat, more: Bool = false, content: CGFloat = 1000) -> ConversationScroll {
    var scroll = opened()
    _ = scroll.handle(.hasEarlier(more))
    _ = scroll.handle(.geometry(metrics(at: content - 400, content: content)))
    _ = scroll.handle(.userScrolling)
    _ = scroll.handle(.geometry(metrics(at: at, content: content)))
    _ = scroll.handle(.userIdle)
    return scroll
}

// MARK: The reading spot

private func saved(_ entry: ItemID, offset: CGFloat) -> SavedSpot {
    SavedSpot(view: 1, spot: ReadingSpot(entry: entry, offset: offset))
}

/// A conversation opening at a saved spot whose item the model has, in entry `entry`.
private func found(_ entry: ItemID, offset: CGFloat) -> ConversationScroll {
    var scroll = ConversationScroll(start: .spot(saved(entry, offset: offset)))
    _ = scroll.handle(.located(.found(entry)))
    return scroll
}

/// A session the user left reading opens hidden at that spot: to its entry first, then, once the entry reports where it
/// is, the offset into it; it shows when it's there, reading.
@Test func opensAtTheSpotTheUserLeft() {
    var scroll = ConversationScroll(start: .spot(saved(42, offset: 120)))
    #expect(!scroll.shows)
    #expect(scroll.searching == saved(42, offset: 120))
    #expect(scroll.handle(.appear) == nil, "it waits for where the spot is")
    #expect(scroll.handle(.located(.found(42))) == .toEntry(42))
    #expect(scroll.placing == ReadingSpot(entry: 42, offset: 120))
    #expect(scroll.handle(.geometry(metrics(at: 300))) == nil, "no following while a spot is placed")
    #expect(scroll.handle(.entry(7, top: 280, bottom: 600)) == nil, "another entry")
    #expect(scroll.handle(.entry(42, top: 280, bottom: 600)) == .to(y: 400))
    #expect(!scroll.shows, "not there yet")
    _ = scroll.handle(.geometry(metrics(at: 400)))
    #expect(scroll.handle(.entry(42, top: 280, bottom: 600)) == nil)
    #expect(scroll.shows)
    #expect(scroll.mode == .reading(placing: nil))
    #expect(scroll.offersBottom)
    #expect(scroll.saving == .reading)
}

/// A run's id can change when its items are grouped anew: the spot opens at the entry that holds its item now.
@Test func aSpotOpensAtTheEntryThatHoldsItsItem() {
    var scroll = ConversationScroll(start: .spot(saved(42, offset: 10)))
    #expect(scroll.handle(.located(.found(40))) == .toEntry(40))
    #expect(scroll.placing == ReadingSpot(entry: 40, offset: 10))
}

/// iOS drops the scroll to the entry while the split view pushes the conversation: it's sent again until the entry
/// reports from within the view, and no more once it has.
@Test func theScrollToTheEntryIsSentAgainUntilItReports() {
    var scroll = found(42, offset: 0)
    #expect(scroll.placement == .seeking(ReadingSpot(entry: 42, offset: 0)))
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.retry) == .toEntry(42))
    #expect(scroll.handle(.retry) == .toEntry(42))
    #expect(scroll.handle(.entry(42, top: 100, bottom: 300)) == nil, "below the view: an estimate")
    #expect(scroll.handle(.retry) == .toEntry(42), "still seeking")
    _ = scroll.handle(.geometry(metrics(at: 300)))
    #expect(scroll.handle(.entry(42, top: 250, bottom: 600)) == .to(y: 250))
    #expect(scroll.placement == .reaching(ReadingSpot(entry: 42, offset: 0)))
    #expect(scroll.handle(.retry) == nil, "it reported: no scroll back to the entry's top")
}

/// A spot whose entry never reports opens at the end once the opening settles.
@Test func aSpotThatNeverShowsOpensAtTheEnd() {
    var scroll = found(42, offset: 0)
    _ = scroll.handle(.geometry(metrics(at: 100)))
    #expect(scroll.handle(.settled) == .toBottom)
    #expect(scroll.shows)
    #expect(scroll.mode == .following)
}

/// A spot past where the content reaches is gone to as far as it reaches, not taken as the end: the lazy stack still
/// estimates the heights below (a Mac log: a spot 2,300 pt into its entry, the end at 2,319, then 11,724). It's placed
/// as the content grows.
@Test func aSpotPastTheContentWaitsForItToGrow() {
    var scroll = found(22, offset: 2300)
    _ = scroll.handle(.geometry(metrics(at: 500, content: 1000)))
    #expect(scroll.handle(.entry(22, top: 400, bottom: 2900)) == .to(y: 600), "as far as it reaches")
    #expect(scroll.mode == .opening(.spot(.placing(.reaching(ReadingSpot(entry: 22, offset: 2300))))))
    _ = scroll.handle(.geometry(metrics(at: 600, content: 1000)))
    #expect(scroll.handle(.entry(22, top: 400, bottom: 2900)) == nil, "at the end, waiting")
    #expect(!scroll.shows, "not following: the end is an estimate")
    _ = scroll.handle(.geometry(metrics(at: 600, content: 4000)))
    #expect(scroll.handle(.entry(22, top: 400, bottom: 2900)) == .to(y: 2700))
    _ = scroll.handle(.geometry(metrics(at: 2700, content: 4000)))
    #expect(scroll.handle(.entry(22, top: 400, bottom: 2900)) == nil)
    #expect(scroll.mode == .reading(placing: nil))
}

/// Settling while the spot is still past the content shows the conversation reading, the spot still placed as the
/// content grows; the next rest ends the wait where the content ends.
@Test func settlingShortOfTheSpotReadsAndKeepsPlacing() {
    var scroll = found(22, offset: 2300)
    _ = scroll.handle(.geometry(metrics(at: 500, content: 1000)))
    _ = scroll.handle(.entry(22, top: 400, bottom: 2900))
    _ = scroll.handle(.geometry(metrics(at: 600, content: 1000)))
    #expect(scroll.handle(.settled) == nil)
    #expect(scroll.shows)
    #expect(scroll.mode == .reading(placing: .reaching(ReadingSpot(entry: 22, offset: 2300))))
    #expect(scroll.saving == .unchanged, "the spot isn't where it will be yet")
    _ = scroll.handle(.geometry(metrics(at: 600, content: 3000)))
    #expect(scroll.handle(.entry(22, top: 400, bottom: 2900)) == .to(y: 2600), "as far as it reaches now")
    _ = scroll.handle(.geometry(metrics(at: 2600, content: 3000)))
    #expect(scroll.handle(.settled) == nil)
    #expect(scroll.mode == .reading(placing: nil), "the content rested: it reads from there")
}

/// A spot placed at the conversation's end follows.
@Test func aSpotAtTheEndFollows() {
    var scroll = found(42, offset: 100)
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.entry(42, top: 500, bottom: 700)) == nil, "there already")
    #expect(scroll.mode == .following)
}

// MARK: Looking for the spot

/// A spot older than what's loaded loads earlier pages, hidden, one at a time, until it's found; the rest timer's
/// `settled` doesn't open it meanwhile.
@Test func pagesLoadTowardASpotUntilItsFound() {
    var scroll = ConversationScroll(start: .spot(saved(3, offset: 40)))
    _ = scroll.handle(.hasEarlier(true))
    #expect(scroll.handle(.located(.older)) == .loadEarlier)
    #expect(scroll.history == .loading)
    #expect(scroll.handle(.located(.older)) == nil, "one page at a time")
    #expect(scroll.handle(.settled) == nil)
    #expect(!scroll.shows)
    _ = scroll.handle(.loadedEarlier(.loaded(more: true)))
    #expect(scroll.handle(.located(.older)) == .loadEarlier, "the next page")
    _ = scroll.handle(.loadedEarlier(.loaded(more: true)))
    #expect(scroll.handle(.located(.found(3))) == .toEntry(3))
    #expect(scroll.placing == ReadingSpot(entry: 3, offset: 40))
}

/// The search ends at the end: no history left, a failed load, the page bound, or a spot not to be found (another
/// view's, a pi that started again).
@Test func theSearchGivesUpAtTheEnd() {
    var none = ConversationScroll(start: .spot(saved(3, offset: 0)))
    _ = none.handle(.hasEarlier(false))
    #expect(none.handle(.located(.older)) == .toBottom)
    #expect(none.mode == .opening(.end))

    var failing = ConversationScroll(start: .spot(saved(3, offset: 0)))
    _ = failing.handle(.hasEarlier(true))
    _ = failing.handle(.located(.older))
    #expect(failing.handle(.loadedEarlier(.failed)) == .toBottom)
    #expect(failing.mode == .opening(.end))

    var far = ConversationScroll(start: .spot(saved(3, offset: 0)))
    _ = far.handle(.hasEarlier(true))
    for _ in 0..<pagesTowardSpot {
        #expect(far.handle(.located(.older)) == .loadEarlier)
        _ = far.handle(.loadedEarlier(.loaded(more: true)))
    }
    #expect(far.handle(.located(.older)) == .toBottom, "bounded")

    var other = ConversationScroll(start: .spot(saved(3, offset: 0)))
    #expect(other.handle(.located(.missing)) == .toBottom)
    #expect(other.mode == .opening(.end))
    _ = other.handle(.geometry(metrics(at: 600)))
    _ = other.handle(.settled)
    #expect(other.mode == .following)
}

/// What the view keeps for the session: nothing while it opens, while the user scrolls, or while a spot is being placed;
/// none while following; the spot while reading.
@Test func whatToKeep() {
    #expect(ConversationScroll().saving == .unchanged)
    var scroll = opened()
    #expect(scroll.saving == .following)
    _ = scroll.handle(.geometry(metrics(at: 600)))
    _ = scroll.handle(.userScrolling)
    #expect(scroll.saving == .unchanged)
    _ = scroll.handle(.geometry(metrics(at: 300)))
    _ = scroll.handle(.userIdle)
    #expect(scroll.saving == .reading)
    _ = scroll.handle(.itemsAbove(ReadingSpot(entry: 9, offset: 0)))
    #expect(scroll.saving == .unchanged, "the spot isn't where it will be yet")
}

// MARK: Older history

/// Near the top (within a screen), with older history, one page is asked for; nothing more while it loads.
@Test func loadsEarlierHistoryNearTheTop() {
    var scroll = reading(at: 500, more: true)
    #expect(scroll.history == .available)
    _ = scroll.handle(.userScrolling)
    #expect(scroll.handle(.geometry(metrics(at: 450))) == nil, "more than a screen from the top")
    #expect(scroll.handle(.geometry(metrics(at: 399))) == .loadEarlier)
    #expect(scroll.history == .loading)
    #expect(scroll.handle(.geometry(metrics(at: 100))) == nil, "one at a time")
    #expect(scroll.handle(.loadedEarlier(.loaded(more: true))) == nil)
    #expect(scroll.history == .available)
}

/// Nothing loads while the conversation opens hidden, or when there's no older history.
@Test func noLoadWhileOpeningOrWithNothingAbove() {
    var scroll = ConversationScroll()
    _ = scroll.handle(.hasEarlier(true))
    #expect(scroll.handle(.geometry(metrics(at: 0))) == .toBottom, "opening follows, no load")
    #expect(scroll.history == .available)
    var none = reading(at: 500, more: false)
    _ = none.handle(.userScrolling)
    #expect(none.handle(.geometry(metrics(at: 0))) == nil)
    #expect(none.history == .none)
}

/// A conversation shorter than its frame (a run of more than 400 calls, opened on its newest calls as one block) asks for
/// older history as it shows: no geometry change comes after to ask for it. Not with nothing older, not when it fills its
/// frame, and one page at a time.
@Test func aShortConversationLoadsAsItShows() {
    var short = ConversationScroll()
    _ = short.handle(.hasEarlier(true))
    _ = short.handle(.geometry(metrics(at: 0, content: 300)))
    #expect(short.handle(.settled) == .loadEarlier)
    #expect(short.shows)
    #expect(short.history == .loading)
    #expect(short.handle(.geometry(metrics(at: 0, content: 300, visible: 390))) == nil, "one at a time")

    var complete = ConversationScroll()
    _ = complete.handle(.hasEarlier(false))
    _ = complete.handle(.geometry(metrics(at: 0, content: 300)))
    #expect(complete.handle(.settled) == nil)

    var tall = ConversationScroll()
    _ = tall.handle(.hasEarlier(true))
    _ = tall.handle(.geometry(metrics(at: 4600, content: 5000)))
    #expect(tall.handle(.settled) == nil, "at its end, a screen and more from the top")
    #expect(tall.history == .available)
}

/// A page that goes in above keeps what was at the visible top where it was: to its entry, then the offset into it.
@Test func aPageKeepsTheSpot() {
    var scroll = reading(at: 300, more: true)
    let spot = ReadingSpot(entry: 30, offset: 12)
    #expect(scroll.handle(.itemsAbove(spot)) == .toEntry(30))
    #expect(scroll.placing == spot)
    _ = scroll.handle(.geometry(metrics(at: 2000, content: 5000)))
    #expect(scroll.handle(.entry(30, top: 2388, bottom: 2600)) == .to(y: 2400))
    _ = scroll.handle(.geometry(metrics(at: 2400, content: 5000)))
    #expect(scroll.handle(.entry(30, top: 2388, bottom: 2600)) == nil)
    #expect(scroll.placing == nil)
    #expect(scroll.mode == .reading(placing: nil))
}

/// A page that lands under the user's scroll is placed once; the user's scroll goes on from there.
@Test func aPageUnderTheUsersScrollIsPlacedOnce() {
    var scroll = reading(at: 300, more: true)
    _ = scroll.handle(.userScrolling)
    #expect(scroll.handle(.itemsAbove(ReadingSpot(entry: 30, offset: 0))) == .toEntry(30))
    _ = scroll.handle(.geometry(metrics(at: 2200, content: 5000)))
    #expect(scroll.handle(.entry(30, top: 2400, bottom: 2600)) == .to(y: 2400))
    #expect(scroll.handle(.entry(30, top: 2380, bottom: 2600)) == nil, "once")
}

/// An entry the stack hasn't scrolled to sits among estimated heights: its frame is placed only once it shows.
@Test func aSpotIsPlacedOnlyFromAnEntryInView() {
    var scroll = reading(at: 300, more: true)
    _ = scroll.handle(.itemsAbove(ReadingSpot(entry: 30, offset: 0)))
    _ = scroll.handle(.geometry(metrics(at: 0, content: 5000)))
    #expect(scroll.handle(.entry(30, top: 1097, bottom: 1300)) == nil, "below the view: an estimate")
    _ = scroll.handle(.geometry(metrics(at: 2350, content: 5000)))
    #expect(scroll.handle(.entry(30, top: 2400, bottom: 2600)) == .to(y: 2400))
}

/// A following conversation stays at its end when a page goes in above.
@Test func aPageWhileFollowingKeepsTheEnd() {
    var scroll = opened()
    #expect(scroll.handle(.itemsAbove(ReadingSpot(entry: 30, offset: 0))) == nil)
    #expect(scroll.mode == .following)
}

/// A failed load waits for the user's next scroll before it asks again.
@Test func aFailedLoadWaitsForTheNextScroll() {
    var scroll = reading(at: 500, more: true)
    _ = scroll.handle(.userScrolling)
    #expect(scroll.handle(.geometry(metrics(at: 100))) == .loadEarlier)
    _ = scroll.handle(.loadedEarlier(.failed))
    #expect(scroll.history == .failed)
    #expect(scroll.handle(.geometry(metrics(at: 90))) == nil, "not on every geometry change")
    _ = scroll.handle(.userIdle)
    _ = scroll.handle(.userScrolling)
    #expect(scroll.handle(.geometry(metrics(at: 80))) == .loadEarlier)
}

// MARK: Keyboard moves

/// A step scrolls from where the conversation is, clamped to its ends, and reads; a step to the end follows.
@Test func stepsReadOrFollowAtTheEnd() {
    var scroll = opened()
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.move(.by(points: -300), entryTop: nil)) == .to(y: 300))
    #expect(scroll.mode == .reading(placing: nil))
    #expect(scroll.offersBottom)
    _ = scroll.handle(.geometry(metrics(at: 300)))
    #expect(scroll.handle(.move(.by(points: -500), entryTop: nil)) == .to(y: 0), "clamped at the top")
    _ = scroll.handle(.geometry(metrics(at: 0)))
    #expect(scroll.handle(.move(.by(points: 2000), entryTop: nil)) == .toBottom, "to the end")
    #expect(scroll.mode == .following)
}

/// A keyboard step near the top loads older history, as the user's own scroll does.
@Test func aStepNearTheTopLoads() {
    var scroll = reading(at: 600, more: true)
    #expect(scroll.handle(.move(.by(points: -300), entryTop: nil)) == .to(y: 300))
    #expect(scroll.handle(.geometry(metrics(at: 300))) == .loadEarlier)
}

/// Revealing an entry puts its top at the top, and reads; one far above isn't laid out, so it's scrolled to first.
@Test func revealingAnEntryInTheMiddleReads() {
    var scroll = opened()
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.move(.reveal(5), entryTop: 250)) == .to(y: 250))
    #expect(scroll.mode == .reading(placing: nil))
    #expect(scroll.handle(.move(.reveal(2), entryTop: nil)) == .toEntry(2))
    #expect(scroll.placing == ReadingSpot(entry: 2, offset: 0))
    #expect(scroll.handle(.retry) == .toEntry(2), "sought until it reports")
    _ = scroll.handle(.geometry(metrics(at: 40)))
    #expect(scroll.handle(.entry(2, top: 30, bottom: 200)) == .to(y: 30))
}

/// Revealing the latest response, shorter than the view, at the bottom of a streaming turn: the scroll stops at the end,
/// so it follows instead of reading there with the ↓ button up.
@Test func revealingAnEntryAtTheBottomFollows() {
    var scroll = opened()
    _ = scroll.handle(.geometry(metrics(at: 600)))
    #expect(scroll.handle(.move(.reveal(9), entryTop: 850)) == .toBottom)
    #expect(scroll.mode == .following)
    #expect(!scroll.offersBottom)
}

/// Bottom follows from anywhere; nothing moves a conversation that's still opening.
@Test func bottomFollowsAndOpeningIgnoresMoves() {
    var scroll = reading(at: 300)
    #expect(scroll.handle(.move(.bottom, entryTop: nil)) == .toBottom)
    #expect(scroll.mode == .following)
    var opening = ConversationScroll()
    _ = opening.handle(.geometry(metrics(at: 600)))
    #expect(opening.handle(.move(.by(points: -100), entryTop: nil)) == nil)
}
