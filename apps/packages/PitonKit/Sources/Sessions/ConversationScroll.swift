import CoreGraphics

/// Where a conversation is scrolled, as its scroll view reports it.
public struct ScrollMetrics: Sendable, Equatable {
    /// The scroll offset, counting the top inset (negative at the very top under a toolbar).
    public let offset: CGFloat
    /// The scroll view's height without its insets (SwiftUI's `containerSize`).
    public let visible: CGFloat
    /// The content's height.
    public let content: CGFloat
    public let insetTop: CGFloat
    public let insetBottom: CGFloat

    public init(offset: CGFloat, visible: CGFloat, content: CGFloat, insetTop: CGFloat, insetBottom: CGFloat) {
        self.offset = offset
        self.visible = visible
        self.content = content
        self.insetTop = insetTop
        self.insetBottom = insetBottom
    }

    /// The furthest it scrolls, in content space (where `ConversationScrollCommand.to(y:)` is). `visible` is already without
    /// the insets: under the Mac's toolbar (a 66 pt top inset), at the very end an AppKit probe reads offset 3280,
    /// container 454, content 3800, so position 3346 = content − container. Taking the insets off again put the end
    /// 66 pt past where it is: the conversation never counted as at its end, so the ↓ button never went and following
    /// scrolled again on every change.
    public var furthest: CGFloat { content - visible }

    /// Where it's scrolled, in content space: the content at the visible top.
    public var position: CGFloat { offset + insetTop }

    /// Scrolled to its end (within a couple of points), or too short to scroll.
    public var atBottom: Bool { furthest <= 0 || furthest - position < 2 }

    /// `y` kept within where the conversation scrolls.
    func clamped(_ y: CGFloat) -> CGFloat { min(max(y, 0), max(furthest, 0)) }
}

/// A place in the conversation, kept across layouts: an entry, and how far into it the visible top is. Content y alone
/// doesn't survive a new view (a lazy stack estimates the heights of entries it hasn't drawn, differently each time: a
/// probe restoring a spot by y landed about 400 pt off), nor items going in above; an entry's id survives both.
public struct ReadingSpot: Sendable, Hashable {
    /// The entry at the visible top (`ConversationEntry.id`).
    public let entry: ItemID
    /// How far below the entry's top the visible top is; negative in the gap above it.
    public let offset: CGFloat

    public init(entry: ItemID, offset: CGFloat) {
        self.entry = entry
        self.offset = offset
    }
}

/// A move the user asks for from the keyboard (`AppAction`'s scrolling actions).
public enum ConversationMove: Sendable, Equatable {
    /// By `points`, up when negative.
    case by(points: CGFloat)
    /// An entry's top to the visible top, as far as the conversation scrolls.
    case reveal(ItemID)
    /// To the end, following again.
    case bottom
}

/// What the conversation's scroll view should do.
public enum ConversationScrollCommand: Sendable, Equatable {
    /// Scroll to the end.
    case toBottom
    /// Scroll to `y`, in content space.
    case to(y: CGFloat)
    /// Scroll an entry's top to the visible top: the entry of a spot being placed, which may not be laid out, so the
    /// stack lays it out; the spot is placed exactly once the entry reports where it is (`Event.entry`).
    case toEntry(ItemID)
    /// Ask for the page of older items before the first one.
    case loadEarlier
}

/// Who moves a conversation: it follows the newest items while it's at its end, and stays where the user put
/// it once they scroll away.
///
/// - `opening`: hidden while it settles at its target: its end, or the spot the user left it at.
/// - `following`: the conversation stays at its end. Every change to the content or the frame (an item, an item measuring
///   itself after it shows, the prompt box resizing) goes back to the end.
/// - `scrolling`: the user's scroll (a wheel, a trackpad, a drag, the scroll bar, a page key, its momentum: everything
///   the scroll view reports a phase for) is moving it: nothing else does.
/// - `reading`: the user left it away from its end: new content arrives below without moving it, and when the prompt
///   box resizes its bottom edge's content stays put. Jumping to the bottom, sending a message, or scrolling back to
///   the end follows again.
///
/// Only the user's scroll and keyboard moves change the mode; geometry alone never does. A lazy conversation moves its
/// own offset as items measure themselves (61 pt with the content unchanged, in an AppKit probe), which reading as the
/// user's scroll stopped the following at random. And content that grows just as a scroll to the end comes to rest (the
/// items above measuring) leaves it short of the end: where the user's own movement left it decides.
///
/// Older history loads by itself near the top (`history`). While a page goes in above, the spot at the visible top is
/// placed again (`placing`), so what the user reads doesn't move; an opening conversation places the spot the user left
/// it at the same way.
public struct ConversationScroll: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// The session just opened: its conversation is hidden while it settles at its target (the snapshot arriving,
        /// items measuring themselves), so it shows already there instead of visibly scrolling to it. At its end, it
        /// shows once `settled` comes (the view waits for the geometry to rest); at a spot, once the spot is placed.
        case opening(Target)
        case following
        /// `atEnd`: the user's movement last left it at the end; growth under it since doesn't count. `placing`: a spot
        /// to keep, from a page that went in above meanwhile.
        case scrolling(atEnd: Bool, placing: ReadingSpot?)
        /// `placing`: a spot being placed (a page went in above, or a revealed entry wasn't laid out).
        case reading(placing: ReadingSpot?)
    }

    /// Where an opening conversation settles.
    public enum Target: Sendable, Equatable {
        case end
        /// Where the user left it reading.
        case spot(ReadingSpot)
    }

    /// Older history above what's loaded.
    public enum History: Sendable, Equatable {
        /// Everything is loaded.
        case none
        case available
        case loading
        /// The last load failed: the next one waits for the user's next scroll, so a dropped connection doesn't ask
        /// again on every geometry change.
        case failed
    }

    public enum Event: Sendable, Equatable {
        /// The conversation appeared, or its first snapshot came: it goes to its target.
        case appear
        /// The user asked for the bottom (the ↓ button), or sent a message.
        case follow
        /// A scroll by the user is under way (touching, dragging, a wheel, its momentum).
        case userScrolling
        /// The user's scroll came to rest.
        case userIdle
        /// The scroll view's geometry changed.
        case geometry(ScrollMetrics)
        /// The opening conversation has a snapshot and its geometry has rested: it shows.
        case settled
        /// Whether there's older history to load (the model's `hasMore`, from its snapshot).
        case hasEarlier(Bool)
        /// The page asked for came, or didn't.
        case loadedEarlier(EarlierLoad)
        /// Items went in above: `spot` is what was at the visible top just before, and is kept there.
        case itemsAbove(ReadingSpot)
        /// An entry reported where it is, in content space: a spot being placed is placed from its entry's.
        case entry(ItemID, top: CGFloat, bottom: CGFloat)
        /// A move from the keyboard. `entryTop` is a revealed entry's top in content space, when it's laid out.
        case move(ConversationMove, entryTop: CGFloat?)

        /// The event's name, for a log line (without its geometry, which the line gives as position and end).
        public var name: String {
            switch self {
            case .appear: "appear"
            case .follow: "follow"
            case .userScrolling: "user_scrolling"
            case .userIdle: "user_idle"
            case .geometry: "geometry"
            case .settled: "settled"
            case .hasEarlier: "has_earlier"
            case .loadedEarlier: "loaded_earlier"
            case .itemsAbove: "items_above"
            case .entry: "entry"
            case .move: "move"
            }
        }
    }

    /// How a conversation starts.
    public enum Start: Sendable, Equatable {
        /// Opened for the first time: hidden while its snapshot arrives and its items measure themselves.
        case opening
        /// The store kept it (a session switched back to): shown at once, following its end.
        case following
        /// The user left it reading at `spot`: hidden until the spot is placed.
        case spot(ReadingSpot)
    }

    /// What the view keeps for the session as the conversation changes.
    public enum Saving: Sendable, Equatable {
        /// Nothing changes: it's opening, under the user's scroll, or placing a spot.
        case unchanged
        /// It follows its end: forget any spot.
        case following
        /// It's read away from its end: keep the spot at the visible top.
        case reading
    }

    public private(set) var mode: Mode
    /// The last geometry the scroll view reported.
    public private(set) var metrics: ScrollMetrics?
    public private(set) var history: History = .none

    public init(start: Start = .opening) {
        mode =
            switch start {
            case .opening: .opening(.end)
            case .following: .following
            case .spot(let spot): .opening(.spot(spot))
            }
    }

    /// Whether the conversation shows: not while it opens.
    public var shows: Bool {
        switch mode {
        case .opening: false
        case .following, .scrolling, .reading: true
        }
    }

    /// The ↓ button shows while the user reads away from the end, or is scrolling away from it.
    public var offersBottom: Bool {
        switch mode {
        case .opening, .following: false
        case .scrolling(let atEnd, _): !atEnd
        case .reading: true
        }
    }

    /// The spot being placed: its entry's frame places it (`Event.entry`).
    public var placing: ReadingSpot? {
        switch mode {
        case .opening(.spot(let spot)): spot
        case .opening(.end), .following: nil
        case .scrolling(_, let placing), .reading(let placing): placing
        }
    }

    /// What to keep for the session now. The view asks after every event, not as it goes away: on the iPhone the split
    /// view reports the detail as gone while it's still shown.
    public var saving: Saving {
        switch mode {
        case .opening, .scrolling, .reading(placing: .some): .unchanged
        case .following: .following
        case .reading(placing: nil): .reading
        }
    }

    /// Takes `event`, and says how to scroll for it, if at all.
    public mutating func handle(_ event: Event) -> ConversationScrollCommand? {
        switch event {
        case .appear:
            switch mode {
            case .opening(.end), .following: return .toBottom
            case .opening(.spot(let spot)): return .toEntry(spot.entry)
            case .scrolling, .reading: return nil
            }
        case .follow:
            switch mode {
            // Still opening: it keeps settling hidden, at its end.
            case .opening: mode = .opening(.end)
            case .following, .scrolling, .reading: mode = .following
            }
            return .toBottom
        case .settled:
            switch mode {
            // A spot whose entry never reported where it is (it isn't in the loaded items) opens at the end.
            case .opening:
                mode = .following
                return metrics.flatMap(Self.toEnd)
            case .following, .scrolling, .reading:
                return nil
            }
        case .userScrolling:
            switch mode {
            // A hidden conversation isn't the user's to scroll.
            case .opening, .scrolling: break
            // The user's scroll takes over from a spot being placed.
            case .following, .reading: mode = .scrolling(atEnd: metrics?.atBottom ?? true, placing: nil)
            }
            // A failed load tries again once the user scrolls again.
            switch history {
            case .failed: history = .available
            case .none, .available, .loading: break
            }
            return nil
        case .userIdle:
            switch mode {
            case .scrolling(let atEnd, let placing):
                mode = atEnd ? .following : .reading(placing: placing)
                // Content that grew under the end meanwhile is caught up with.
                return atEnd ? metrics.flatMap(Self.toEnd) : loadIfNear()
            case .opening, .following, .reading:
                return nil
            }
        case .geometry(let new):
            let old = metrics
            metrics = new
            return changed(from: old, to: new) ?? loadIfNear()
        case .hasEarlier(let more):
            switch history {
            // The load under way says what's left when its page comes.
            case .loading: break
            case .none, .available, .failed: history = more ? .available : .none
            }
            return nil
        case .loadedEarlier(let load):
            switch load {
            case .loaded(let more): history = more ? .available : .none
            case .failed: history = .failed
            }
            return nil
        case .itemsAbove(let spot):
            switch mode {
            // Following, it stays at its end; opening, it settles at its own target.
            case .opening, .following: return nil
            case .scrolling(let atEnd, _): mode = .scrolling(atEnd: atEnd, placing: spot)
            case .reading: mode = .reading(placing: spot)
            }
            return .toEntry(spot.entry)
        case .entry(let id, let top, let bottom):
            guard let spot = placing, spot.entry == id, let metrics else { return nil }
            // Only once it shows: a lazy stack places an entry it hasn't scrolled to yet among estimated heights (a page
            // of 50 just gone in above put its first entry 1,097 pt down, about 10,000 pt short of where it lay out once
            // shown). The scroll to the entry (`toEntry`) brings it into view, where its frame is real.
            guard bottom > metrics.position, top < metrics.position + metrics.visible else { return nil }
            let target = metrics.clamped(top + spot.offset)
            // There: the scroll to it landed (an entry doesn't report again when only the scroll moves, so the view
            // sends its last frame with each geometry while a spot is placed).
            guard abs(target - metrics.position) >= 1 else {
                placed(at: metrics)
                return nil
            }
            switch mode {
            // Under the user's scroll, once: the entry reports again as rows lay out while the scroll goes on, and
            // placing it again from an older spot would pull against the user.
            case .scrolling(let atEnd, _): mode = .scrolling(atEnd: atEnd, placing: nil)
            case .opening, .following, .reading: break
            }
            return .to(y: target)
        case .move(let move, let entryTop):
            return moved(move, entryTop: entryTop)
        }
    }

    /// The spot being placed is where it should be.
    private mutating func placed(at metrics: ScrollMetrics) {
        switch mode {
        case .opening(.spot): mode = metrics.atBottom ? .following : .reading(placing: nil)
        case .scrolling(let atEnd, _): mode = .scrolling(atEnd: atEnd, placing: nil)
        case .reading: mode = .reading(placing: nil)
        case .opening(.end), .following: break
        }
    }

    private mutating func moved(_ move: ConversationMove, entryTop: CGFloat?) -> ConversationScrollCommand? {
        switch mode {
        // Hidden: not the user's to move yet.
        case .opening: return nil
        case .following, .scrolling, .reading: break
        }
        guard let metrics else { return nil }
        let target: CGFloat
        switch move {
        case .bottom:
            return handle(.follow)
        case .by(let points):
            target = metrics.clamped(metrics.position + points)
        case .reveal(let entry):
            guard let top = entryTop else {
                // Not laid out (far above): to it first, then its top at the top once it reports where it is.
                mode = .reading(placing: ReadingSpot(entry: entry, offset: 0))
                return .toEntry(entry)
            }
            target = metrics.clamped(top)
        }
        // At the end, it follows: a step down to the end, or the latest response at the bottom of a streaming turn.
        if metrics.furthest <= 0 || metrics.furthest - target < 2 {
            mode = .following
            return .toBottom
        }
        mode = .reading(placing: nil)
        guard abs(target - metrics.position) >= 1 else { return nil }
        return .to(y: target)
    }

    /// Asks for older history once the visible top is within a screen of the content's top, while it shows, nothing
    /// loads, and no spot is being placed (the page that just went in hasn't moved the conversation down yet).
    private mutating func loadIfNear() -> ConversationScrollCommand? {
        guard shows, placing == nil, let metrics, metrics.visible > 0, metrics.position < metrics.visible else {
            return nil
        }
        switch history {
        case .available:
            history = .loading
            return .loadEarlier
        case .none, .loading, .failed:
            return nil
        }
    }

    private mutating func changed(from old: ScrollMetrics?, to new: ScrollMetrics) -> ConversationScrollCommand? {
        switch mode {
        case .opening(.end), .following:
            return Self.toEnd(new)
        // Waiting for the spot's entry to report where it is.
        case .opening(.spot):
            return nil
        case .scrolling(_, let placing):
            // Where the user's movement leaves it: an offset change. Content growing under a still offset keeps it.
            if old?.offset != new.offset { mode = .scrolling(atEnd: new.atBottom, placing: placing) }
            return nil
        case .reading:
            // Nothing left to scroll (the conversation got shorter than its frame): nothing to read away from.
            if new.furthest <= 0 {
                mode = .following
                return nil
            }
            guard let old else { return nil }
            return Self.keepBottomEdge(from: old, to: new)
        }
    }

    /// To the end, unless it's there or the conversation is too short to scroll: scrolling a short one anyway fed back into
    /// layout until AppKit gave up on the window (a crash on a new session's two items).
    private static func toEnd(_ new: ScrollMetrics) -> ConversationScrollCommand? {
        guard new.furthest > 0, abs(new.furthest - new.position) >= 1 else { return nil }
        return .toBottom
    }

    /// The frame shrank or grew (the prompt box resized): scrolled by as much, so the content at its bottom edge stays
    /// where it was. A bottom scroll anchor for size changes doesn't do this when the frame itself shrinks (checked in
    /// an AppKit probe).
    ///
    /// With the box over the conversation (a bottom safe-area inset, so the conversation shows through around it), `visible` is the
    /// part above the box: it shrinks as the box grows, and the conversation scrolls by as much, as before (checked in an
    /// AppKit probe: the box growing 120 pt moved the conversation 120 pt; its inset's own report changes nothing).
    private static func keepBottomEdge(from old: ScrollMetrics, to new: ScrollMetrics) -> ConversationScrollCommand? {
        guard old.visible != new.visible, old.visible > 0, new.furthest > 0 else { return nil }
        let target = min(max(old.position + old.visible - new.visible, 0), new.furthest)
        guard abs(target - new.position) >= 1 else { return nil }
        return .to(y: target)
    }
}

/// What loading a page of older history came to.
public enum EarlierLoad: Sendable, Equatable {
    /// The page came; `more`: there's older history still.
    case loaded(more: Bool)
    case failed
}
