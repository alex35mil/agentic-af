import Foundation

/// Which of a prompt box's images are selected while they're being worked by keyboard: a range from an anchor to a
/// cursor, as text selection works. ← and → move the cursor (a selection of several collapses onto its edge on that
/// side), ⇧← and ⇧→ move the cursor and keep the anchor, ⌘A selects every image. Removing the selected images leaves the
/// cursor on the image that took their place (or the last one), or nothing when none is left: focus goes back to the
/// text then.
public struct ImageSelection: Sendable, Equatable {
    public private(set) var anchor: Int
    public private(set) var cursor: Int

    /// The first image, when there's any.
    public init?(count: Int) {
        guard count > 0 else { return nil }
        anchor = 0
        cursor = 0
    }

    init(anchor: Int, cursor: Int) {
        self.anchor = anchor
        self.cursor = cursor
    }

    /// The selected images' positions.
    public var range: ClosedRange<Int> { min(anchor, cursor)...max(anchor, cursor) }

    public func contains(_ index: Int) -> Bool { range.contains(index) }

    /// ← or →: the cursor moves by `delta` within the images, and the selection is it alone. As in text, a selection of
    /// several collapses onto its edge on that side instead.
    public func moved(by delta: Int, count: Int) -> ImageSelection {
        let at =
            range.count > 1
            ? clamp(delta < 0 ? range.lowerBound : range.upperBound, count) : clamp(cursor + delta, count)
        return ImageSelection(anchor: at, cursor: at)
    }

    /// ⇧← or ⇧→: the cursor moves by `delta`, the anchor stays.
    public func extended(by delta: Int, count: Int) -> ImageSelection {
        ImageSelection(anchor: clamp(anchor, count), cursor: clamp(cursor + delta, count))
    }

    /// ⌘A: every image, the cursor on the last.
    public static func all(count: Int) -> ImageSelection? {
        guard count > 0 else { return nil }
        return ImageSelection(anchor: 0, cursor: count - 1)
    }

    /// After the selected images are removed from `count`: the image now where the first selected one was (the last
    /// one when they were at the end), or nil when none is left.
    public func afterRemoving(count: Int) -> ImageSelection? {
        let left = count - range.count
        guard left > 0 else { return nil }
        let at = min(range.lowerBound, left - 1)
        return ImageSelection(anchor: at, cursor: at)
    }

    /// The same selection kept inside `count` images (another device removed some): nil when none is left.
    public func clamped(count: Int) -> ImageSelection? {
        guard count > 0 else { return nil }
        return ImageSelection(anchor: clamp(anchor, count), cursor: clamp(cursor, count))
    }

    private func clamp(_ index: Int, _ count: Int) -> Int { min(max(index, 0), count - 1) }
}

/// A key while a prompt box's images are selected, as the keyboard sends it.
public enum ImageKey: Sendable, Equatable {
    case left, right, shiftLeft, shiftRight, selectAll, remove, escape
    /// Space: the cursor's image opens in the viewer.
    case preview
    /// Any other key: it ends the selection and goes to the text.
    case other
}

/// What a key asks the prompt box to do with its images, beyond moving the selection.
public enum ImageKeyAction: Sendable, Equatable {
    /// Remove the images at these positions.
    case remove(ClosedRange<Int>)
    /// Open the viewer on the images, at this position.
    case preview(Int)
}

/// What a key does to the images' selection: the next selection (nil: back to the text), and what to do with the images.
public struct ImageKeyOutcome: Sendable, Equatable {
    public let selection: ImageSelection?
    public let action: ImageKeyAction?
    /// The key is the selection's; false: it goes on to the text.
    public let handled: Bool
}

extension ImageSelection {
    /// The outcome of `key` on this selection over `count` images.
    public func press(_ key: ImageKey, count: Int) -> ImageKeyOutcome {
        switch key {
        case .left: ImageKeyOutcome(selection: moved(by: -1, count: count), action: nil, handled: true)
        case .right: ImageKeyOutcome(selection: moved(by: 1, count: count), action: nil, handled: true)
        case .shiftLeft: ImageKeyOutcome(selection: extended(by: -1, count: count), action: nil, handled: true)
        case .shiftRight: ImageKeyOutcome(selection: extended(by: 1, count: count), action: nil, handled: true)
        case .selectAll: ImageKeyOutcome(selection: .all(count: count), action: nil, handled: true)
        case .remove:
            ImageKeyOutcome(
                selection: afterRemoving(count: count), action: .remove(range.clamped(to: 0...max(count - 1, 0))),
                handled: true)
        case .preview:
            // The selection stays: closing the viewer comes back to it.
            ImageKeyOutcome(
                selection: self, action: .preview(min(max(cursor, 0), max(count - 1, 0))), handled: true)
        case .escape: ImageKeyOutcome(selection: nil, action: nil, handled: true)
        case .other: ImageKeyOutcome(selection: nil, action: nil, handled: false)
        }
    }
}
