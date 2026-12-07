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

    /// Where it's scrolled, in content space.
    var position: CGFloat { offset + insetTop }

    /// Scrolled to its end (within a couple of points), or too short to scroll.
    public var atBottom: Bool { furthest <= 0 || furthest - position < 2 }
}

/// What the conversation's scroll view should do.
public enum ConversationScrollCommand: Sendable, Equatable {
    /// Scroll to the end.
    case toBottom
    /// Scroll to `y`, in content space.
    case to(y: CGFloat)
}

/// Who moves a conversation: it follows the newest items while it's at its end, and stays where the user put
/// it once they scroll away.
///
/// - `following`: the conversation stays at its end. A session opens following, and every change to the content or the
///   frame (an item, an item measuring itself after it shows, the prompt box resizing) goes back to the end.
/// - `scrolling`: the user's scroll (a wheel, a trackpad, a drag, the scroll bar, a page key, its momentum: everything
///   the scroll view reports a phase for) is moving it: nothing else does.
/// - `reading`: the user left it away from its end: new content arrives below without moving it, and when the prompt
///   box resizes its bottom edge's content stays put. Jumping to the bottom, sending a message, or scrolling back to
///   the end follows again.
///
/// Only the user's scroll changes the mode; geometry alone never does. A lazy conversation moves its own offset as items
/// measure themselves (61 pt with the content unchanged, in an AppKit probe), which reading as the user's scroll stopped
/// the following at random. And content that grows just as a scroll to the end comes to rest (the items above
/// measuring) leaves it short of the end: where the user's own movement left it decides.
public struct ConversationScroll: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// The session just opened: its conversation is hidden while it settles at its end (the snapshot arriving, items
        /// measuring themselves), so it shows already at the bottom instead of visibly scrolling there. It follows as
        /// `following` does, and shows once `settled` comes (the view waits for the geometry to rest).
        case opening
        case following
        /// `atEnd`: the user's movement last left it at the end; growth under it since doesn't count.
        case scrolling(atEnd: Bool)
        case reading
    }

    public enum Event: Sendable, Equatable {
        /// The session opened, the user asked for the bottom (the ↓ button), or sent a message.
        case follow
        /// A scroll by the user is under way (touching, dragging, a wheel, its momentum).
        case userScrolling
        /// The user's scroll came to rest.
        case userIdle
        /// The scroll view's geometry changed.
        case geometry(ScrollMetrics)
        /// The opening conversation has a snapshot and its geometry has rested: it shows.
        case settled

        /// The event's name, for a log line (without its geometry, which the line gives as position and end).
        public var name: String {
            switch self {
            case .follow: "follow"
            case .userScrolling: "user_scrolling"
            case .userIdle: "user_idle"
            case .geometry: "geometry"
            case .settled: "settled"
            }
        }
    }

    /// How a conversation starts.
    public enum Start: Sendable, Equatable {
        /// Opened for the first time: hidden while its snapshot arrives and its items measure themselves.
        case opening
        /// The store kept it (a session switched back to): shown at once, following its end.
        case following
    }

    public private(set) var mode: Mode
    /// The last geometry the scroll view reported.
    public private(set) var metrics: ScrollMetrics?

    public init(start: Start = .opening) {
        mode =
            switch start {
            case .opening: .opening
            case .following: .following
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
        case .scrolling(let atEnd): !atEnd
        case .reading: true
        }
    }

    /// Takes `event`, and says how to scroll for it, if at all.
    public mutating func handle(_ event: Event) -> ConversationScrollCommand? {
        switch event {
        case .follow:
            switch mode {
            // Still opening: it keeps settling hidden.
            case .opening: break
            case .following, .scrolling, .reading: mode = .following
            }
            return .toBottom
        case .settled:
            switch mode {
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
            case .following, .reading: mode = .scrolling(atEnd: metrics?.atBottom ?? true)
            }
            return nil
        case .userIdle:
            switch mode {
            case .scrolling(let atEnd):
                mode = atEnd ? .following : .reading
                // Content that grew under the end meanwhile is caught up with.
                return atEnd ? metrics.flatMap(Self.toEnd) : nil
            case .opening, .following, .reading:
                return nil
            }
        case .geometry(let new):
            let old = metrics
            metrics = new
            return changed(from: old, to: new)
        }
    }

    private mutating func changed(from old: ScrollMetrics?, to new: ScrollMetrics) -> ConversationScrollCommand? {
        switch mode {
        case .opening, .following:
            return Self.toEnd(new)
        case .scrolling:
            // Where the user's movement leaves it: an offset change. Content growing under a still offset keeps it.
            if old?.offset != new.offset { mode = .scrolling(atEnd: new.atBottom) }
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
