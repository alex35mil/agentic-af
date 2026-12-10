import PitonKit
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// One piece of a text view's text: a top-level block's characters, built only when the view needs them. Pieces with
/// equal keys have the same text, so a text that changes (a streaming message) builds and replaces only the pieces from
/// the first one whose key changed.
struct TextPiece {
    let key: AnyHashable
    /// Built on the main actor, as the view applies its text: it may make views (an embedded block's).
    let make: @MainActor () -> NSAttributedString
}

/// What a `PitonTextView` shows: its pieces at a width (a table's layout depends on it). Equal sources show the same.
/// Sources of a different `style` (another theme, other fonts) share no pieces.
protocol TextSource: Equatable {
    associatedtype Style: Equatable
    var style: Style { get }
    /// Whether lines wrap at the width the view is given (a message), or keep their length and make the view as wide
    /// as its longest (code, which scrolls sideways).
    var wraps: Bool { get }
    /// For text that doesn't wrap: the least width the view takes, and the room after its longest line.
    var minWidth: CGFloat { get }
    var trailing: CGFloat { get }
    /// Room above and below the text, inside the view: what's drawn around its first and last lines (a table's
    /// outline) shows there. TextKit ignores the room before a text's first paragraph.
    var vertical: CGFloat { get }
    /// Room on each side of the text that the view reaches into, outside its own frame: what's drawn around a line's
    /// first or last characters (inline code's fill at a line's start) shows there. TextKit clips drawing to its views,
    /// so the view is that much wider than the text, and sits that much past its frame on each side.
    var bleed: CGFloat { get }
    @MainActor func pieces(width: CGFloat) -> [TextPiece]
}

extension TextSource {
    var minWidth: CGFloat { 0 }
    var trailing: CGFloat { 0 }
    var vertical: CGFloat { 0 }
    var bleed: CGFloat { 0 }
}

/// Text in one native text view (TextKit 2: `NSTextView` on the Mac, `UITextView` on iOS), so the system's selection
/// spans all of it: drag, ⌘A, copy. As tall as its text at the width it's given, with no scrolling, insets, or background
/// of its own; what the text marks is drawn around it (`DecoratedFragment`), and blocks that keep their own view (a code
/// block) are embedded (`EmbeddedBlock`). A copy gives plain text: drawn marks leave nothing, and an embedded block gives
/// its text.
struct PitonTextView<Source: TextSource>: View {
    let source: Source
    var linkColor: PlatformColor?

    var body: some View {
        NativeText(source: source, linkColor: linkColor)
            .padding(.horizontal, -source.bleed)
    }
}

/// The text a text view holds, applied piece by piece, and its height at the width it was last measured at.
@MainActor
final class TextState<Source: TextSource> {
    var source: Source?
    var width: CGFloat = -1
    /// The pieces in the view: each one's key and length.
    var pieces: [(key: AnyHashable, length: Int)] = []
    /// Its size at `width`, once measured.
    var size: CGSize?

    /// Its size for `proposal`: a wrapping text as tall as its lines at the proposed width; one that doesn't as wide as
    /// its longest line, whatever the proposal.
    func size(_ source: Source, proposal: ProposedViewSize, view: TextKitView) -> CGSize? {
        let width: CGFloat
        if source.wraps {
            // The proposal includes the bleed on each side (`PitonTextView`'s negative padding): the text wraps inside.
            guard let proposed = proposal.width, proposed.isFinite, proposed - source.bleed * 2 > 0 else { return nil }
            width = proposed - source.bleed * 2
        } else {
            width = TextKitView.unbounded
        }
        apply(source, width: width, to: view)
        view.inset(vertical: source.vertical, horizontal: source.bleed)
        let measured = size ?? view.measure(width: width, wraps: source.wraps)
        size = measured
        let height = measured.height + source.vertical * 2
        guard !source.wraps else { return CGSize(width: measured.width + source.bleed * 2, height: height) }
        return CGSize(width: max(measured.width + source.trailing, source.minWidth), height: height)
    }

    /// Puts `source` at `width` into the view, replacing only the pieces from the first that changed.
    func apply(_ source: Source, width: CGFloat, to view: TextKitView) {
        guard width > 0, source != self.source || width != self.width else { return }
        if let old = self.source, old.style != source.style { pieces = [] }
        let next = source.pieces(width: width)
        // Another width lays the same text out again: its size is unknown.
        if width != self.width { size = nil }
        self.source = source
        self.width = width
        var same = 0
        var offset = 0
        while same < pieces.count, same < next.count, pieces[same].key == next[same].key {
            offset += pieces[same].length
            same += 1
        }
        if same == pieces.count, same == next.count { return }
        let tail = NSMutableAttributedString()
        var kept = Array(pieces[..<same])
        for piece in next[same...] {
            let text = piece.make()
            tail.append(text)
            kept.append((piece.key, text.length))
        }
        view.replace(from: offset, with: tail)
        pieces = kept
        size = nil
    }
}

#if os(macOS)
    private struct NativeText<Source: TextSource>: NSViewRepresentable {
        let source: Source
        let linkColor: PlatformColor?

        func makeCoordinator() -> TextState<Source> { TextState() }

        func makeNSView(context: Context) -> TextKitView {
            let view = TextKitView.make()
            view.configure()
            return view
        }

        func updateNSView(_ view: TextKitView, context: Context) {
            if let linkColor {
                view.linkTextAttributes = [.foregroundColor: linkColor, .cursor: NSCursor.pointingHand]
            }
            // At the width it was measured at; a new width comes through sizeThatFits.
            let state = context.coordinator
            if state.width > 0 { state.apply(source, width: state.width, to: view) }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView view: TextKitView, context: Context) -> CGSize? {
            context.coordinator.size(source, proposal: proposal, view: view)
        }
    }

    /// The Mac's text view: read-only, selectable, transparent, laid out by TextKit 2 at the width SwiftUI gives it.
    final class TextKitView: NSTextView {
        /// A text view on TextKit 2.
        static func make() -> TextKitView { TextKitView(usingTextLayoutManager: true) }

        private let embedded = EmbeddedViews()

        override func layout() {
            super.layout()
            placeEmbedded()
        }

        private func placeEmbedded() {
            guard let manager = textLayoutManager, let storage = textStorage else { return }
            embedded.place(in: self, manager: manager, storage: storage, origin: textContainerOrigin)
        }

        /// A block scrolled near the window's visible area gets its view: the conversation's scrolling moves this
        /// view's visible rect, which it hears about through its clip view's bounds.
        private var scrolling: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let scrolling { NotificationCenter.default.removeObserver(scrolling) }
            scrolling = nil
            guard window != nil, let clip = enclosingScrollView?.contentView ?? superviewClip() else { return }
            clip.postsBoundsChangedNotifications = true
            scrolling = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.embedded.pending else { return }
                    self.placeEmbedded()
                }
            }
        }

        /// The nearest clip view above it: SwiftUI's scroll view is an `NSScrollView` whose clip view isn't always
        /// its enclosing one.
        private func superviewClip() -> NSClipView? {
            var view = superview
            while let next = view {
                if let clip = next as? NSClipView { return clip }
                view = next.superview
            }
            return nil
        }

        func configure() {
            isEditable = false
            isSelectable = true
            isRichText = true
            drawsBackground = false
            textContainerInset = .zero
            isVerticallyResizable = false
            isHorizontallyResizable = false
            focusRingType = .none
            usesFindBar = false
            textContainer?.lineFragmentPadding = 0
            textContainer?.widthTracksTextView = false
            textLayoutManager?.delegate = DecoratingLayout.shared
        }

        func replace(from offset: Int, with tail: NSAttributedString) {
            guard let storage = textContentStorage, let text = textStorage else { return }
            storage.performEditingTransaction {
                text.replaceCharacters(in: NSRange(location: offset, length: text.length - offset), with: tail)
            }
            needsLayout = true
        }

        /// A container width no line reaches: text that doesn't wrap.
        static let unbounded: CGFloat = 1_000_000

        /// Room around the text inside the view (`TextSource.vertical` and `bleed`).
        func inset(vertical: CGFloat, horizontal: CGFloat) {
            let inset = NSSize(width: horizontal, height: vertical)
            if textContainerInset != inset { textContainerInset = inset }
        }

        /// The longest line's width, for text that doesn't wrap; nil for text that does.
        private var lineWidth: CGFloat?

        /// Its text's size laid out in a container `width` wide: that width when it wraps, its longest line's when it
        /// doesn't. Text that doesn't wrap then keeps a container as wide as its longest line or its frame, whichever is
        /// wider: no line wraps, and what's drawn across the container (a diff's bands) spans the frame.
        func measure(width: CGFloat, wraps: Bool) -> CGSize {
            guard let manager = textLayoutManager else { return .zero }
            container(width: width)
            manager.ensureLayout(for: manager.documentRange)
            let used = manager.usageBoundsForTextContainer
            guard !wraps else {
                lineWidth = nil
                return CGSize(width: width, height: ceil(used.height))
            }
            let longest = ceil(used.maxX)
            lineWidth = longest
            container(width: max(longest, textWidth(frame.width)))
            return CGSize(width: longest, height: ceil(used.height))
        }

        /// The text's width in a frame `width` wide: without the room on each side.
        private func textWidth(_ width: CGFloat) -> CGFloat { width - textContainerInset.width * 2 }

        /// Sets the container's width. TextKit 2 keeps paragraphs laid out at the old width when it changes (checked
        /// in a probe), so they're laid out again.
        private func container(width: CGFloat) {
            // A frame not sized yet (zero wide) says nothing about the width: the text keeps the one it was measured at.
            guard width > 0, let container = textContainer, container.size.width != width else { return }
            container.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            if let manager = textLayoutManager { manager.invalidateLayout(for: manager.documentRange) }
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            let text = textWidth(size.width)
            container(width: lineWidth.map { max($0, text) } ?? text)
            needsLayout = true
        }

        /// Whether it takes the keyboard: only once the user has selected some of its text (drag, double-click), so ⌘C
        /// and ⌘A reach it. A plain click leaves the keyboard with the prompt box: taking it there sent the box's text
        /// back to its top, as a field losing focus does (checked in a probe).
        private var takesKeyboard = false

        override var acceptsFirstResponder: Bool { takesKeyboard }

        override func setSelectedRanges(
            _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
        ) {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
            guard !stillSelecting, let window, window.firstResponder !== self,
                ranges.contains(where: { $0.rangeValue.length > 0 })
            else { return }
            takesKeyboard = true
            window.makeFirstResponder(self)
        }

        /// Its selection goes when another view takes the focus: one message shows a selection at a time.
        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned {
                takesKeyboard = false
                setSelectedRange(NSRange(location: selectedRange().location, length: 0))
            }
            return resigned
        }

        override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

        override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
            guard let text = textStorage else { return false }
            let copied = selectedRanges.map { CopiedText.plain(text, in: $0.rangeValue) }.joined(separator: "\n")
            pboard.clearContents()
            return pboard.setString(copied, forType: .string)
        }

        /// Scrolling belongs to the conversation: the text view has none of its own.
        override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }

        /// The pointer over a link is a hand. A TextKit 2 text view in SwiftUI's hosting doesn't apply its link
        /// attributes' cursor (seen in the app), so the view tracks the pointer and sets it: a hand over a link, an
        /// embedded block's own cursor over a part of it that has one (`PointerCursor`: a diagram's drawing), the text's
        /// I-beam elsewhere.
        private lazy var pointer = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if !trackingAreas.contains(pointer) { addTrackingArea(pointer) }
        }

        override func mouseMoved(with event: NSEvent) {
            super.mouseMoved(with: event)
            setCursor(at: event)
        }

        override func cursorUpdate(with event: NSEvent) {
            setCursor(at: event)
        }

        private func setCursor(at event: NSEvent) {
            cursor(at: convert(event.locationInWindow, from: nil)).set()
        }

        /// The pointer at `point` (in this view): the deepest view under it, inside an embedded block, that names its
        /// cursor; else a hand over a link, the I-beam elsewhere.
        func cursor(at point: NSPoint) -> NSCursor {
            var view = hitTest(convert(point, to: superview))
            while let current = view, current !== self {
                if let own = current as? PointerCursor { return own.pointerCursor }
                view = current.superview
            }
            return link(at: point) ? .pointingHand : .iBeam
        }

        /// Whether `point` is on a link's text: inside the glyphs of the character there, not just nearest to it.
        private func link(at point: NSPoint) -> Bool {
            guard let storage = textStorage, storage.length > 0 else { return false }
            let index = characterIndexForInsertion(at: point)
            for candidate in [index, index - 1] where candidate >= 0 && candidate < storage.length {
                guard storage.attribute(.link, at: candidate, effectiveRange: nil) != nil else { continue }
                let rect = firstRect(forCharacterRange: NSRange(location: candidate, length: 1), actualRange: nil)
                guard let window else { return false }
                let local = convert(window.convertFromScreen(rect), from: nil)
                if local.insetBy(dx: -1, dy: -2).contains(point) { return true }
            }
            return false
        }
    }
#else
    private struct NativeText<Source: TextSource>: UIViewRepresentable {
        let source: Source
        let linkColor: PlatformColor?

        func makeCoordinator() -> TextState<Source> { TextState() }

        func makeUIView(context: Context) -> TextKitView {
            let view = TextKitView.make()
            view.configure()
            return view
        }

        func updateUIView(_ view: TextKitView, context: Context) {
            if let linkColor { view.linkTextAttributes = [.foregroundColor: linkColor] }
            let state = context.coordinator
            if state.width > 0 { state.apply(source, width: state.width, to: view) }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView view: TextKitView, context: Context) -> CGSize? {
            context.coordinator.size(source, proposal: proposal, view: view)
        }
    }

    /// iOS's text view: read-only, selectable, transparent, not scrolling, laid out by TextKit 2.
    final class TextKitView: UITextView {
        /// A text view on TextKit 2. Not `usingTextLayoutManager:`: on iOS it's a class factory, which makes a
        /// `UITextView`, not this subclass (its own properties were never set: the probe crashed reading them). A text
        /// view made with no container uses TextKit 2.
        static func make() -> TextKitView { TextKitView(frame: .zero, textContainer: nil) }

        private let embedded = EmbeddedViews()

        func configure() {
            isEditable = false
            isSelectable = true
            isScrollEnabled = false
            backgroundColor = .clear
            textContainerInset = .zero
            textContainer.lineFragmentPadding = 0
            textContainer.widthTracksTextView = false
            // The container's height never follows the view's: a view that isn't scrolling makes it track by default,
            // so a message sized while it was one line high laid out only that line as it grew (it showed one line
            // until something resized it; checked in a simulator probe).
            textContainer.heightTracksTextView = false
            textLayoutManager?.delegate = DecoratingLayout.shared
        }

        func replace(from offset: Int, with tail: NSAttributedString) {
            guard let storage = textLayoutManager?.textContentManager as? NSTextContentStorage else { return }
            storage.performEditingTransaction {
                textStorage.replaceCharacters(
                    in: NSRange(location: offset, length: textStorage.length - offset), with: tail)
            }
            // Laid out again, as on the Mac: without it a message that grew kept drawing only the lines it had before
            // (seen on an iPhone), until something else laid it out.
            setNeedsLayout()
        }

        /// A container width no line reaches: text that doesn't wrap.
        static let unbounded: CGFloat = 1_000_000

        /// Room around the text inside the view (`TextSource.vertical` and `bleed`).
        func inset(vertical: CGFloat, horizontal: CGFloat) {
            let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
            if textContainerInset != inset { textContainerInset = inset }
        }

        /// The text's width in a frame `width` wide: without the room on each side.
        private func textWidth(_ width: CGFloat) -> CGFloat {
            width - textContainerInset.left - textContainerInset.right
        }

        /// The longest line's width, for text that doesn't wrap; nil for text that does.
        private var lineWidth: CGFloat?

        /// Its text's size laid out in a container `width` wide: that width when it wraps, its longest line's when it
        /// doesn't (then the container stays as wide as that line or the frame, as on the Mac).
        func measure(width: CGFloat, wraps: Bool) -> CGSize {
            guard let manager = textLayoutManager else { return .zero }
            container(width: width)
            manager.ensureLayout(for: manager.documentRange)
            let used = manager.usageBoundsForTextContainer
            guard !wraps else {
                lineWidth = nil
                return CGSize(width: width, height: ceil(used.height))
            }
            let longest = ceil(used.maxX)
            lineWidth = longest
            container(width: max(longest, textWidth(bounds.width)))
            return CGSize(width: longest, height: ceil(used.height))
        }

        /// Sets the container's width, with no limit on its height, laying the text out again (as on the Mac).
        private func container(width: CGFloat) {
            let unbounded = CGFloat.greatestFiniteMagnitude
            guard width > 0, textContainer.size != CGSize(width: width, height: unbounded) else { return }
            textContainer.size = CGSize(width: width, height: unbounded)
            if let manager = textLayoutManager { manager.invalidateLayout(for: manager.documentRange) }
        }

        override func layoutSubviews() {
            let text = textWidth(bounds.width)
            container(width: lineWidth.map { max($0, text) } ?? text)
            super.layoutSubviews()
            guard let manager = textLayoutManager else { return }
            embedded.place(
                in: self, manager: manager, storage: textStorage,
                origin: CGPoint(x: textContainerInset.left, y: textContainerInset.top))
        }

        override func copy(_ sender: Any?) {
            UIPasteboard.general.string = CopiedText.plain(textStorage, in: selectedRange)
        }
    }
#endif

/// A block drawn by its own view inside the text: a code block (a native view) or a table too wide for the text (a
/// hosted SwiftUI view). Its character holds an `EmbeddedPlace` attachment, which only takes the block's room, and the
/// block itself (under `pitonEmbedded`); the text view puts the block's view there (`EmbeddedViews`). TextKit 2's
/// attachment view providers load their view but don't show it in a read-only text view on macOS 27 (checked in a
/// probe), so the text view places it itself. A selection that crosses it takes it whole; a copy gives its text
/// (`pitonCopy`).
final class EmbeddedBlock: NSObject, @unchecked Sendable {
    /// Which block it is in its text (a code block's place among the message's blocks): a block built again as its text
    /// grows keeps its view, which takes the new content, instead of a new one.
    let slot: AnyHashable
    let content: Content
    let size: CGSize

    /// What draws the block: a SwiftUI view, hosted (a wide table), or a native one (a code block, a diagram), made by
    /// `make` and given each new block by `update`, which says whether the view could take it: a slot whose block
    /// changes kind (a `mermaid` fence that closes into a diagram) gets a new view.
    enum Content {
        case swiftUI(AnyView)
        case native(make: @MainActor () -> PlatformView, update: @MainActor (PlatformView) -> Bool)
    }

    init(slot: AnyHashable, content: Content, size: CGSize) {
        self.slot = slot
        self.content = content
        self.size = size
    }

    /// The block's character: its room, and its view.
    func character(_ attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var attributes = attributes
        attributes[.attachment] = EmbeddedPlace(size: size)
        attributes[.pitonEmbedded] = self
        return NSAttributedString(string: "\u{FFFC}", attributes: attributes)
    }
}

extension NSAttributedString.Key {
    /// An embedded block's view (`EmbeddedBlock`), on its attachment's character.
    static let pitonEmbedded = NSAttributedString.Key("piton.embedded")
}

/// An attachment that only takes room: its size is its `bounds`, which UIKit keeps when it copies an attachment (a
/// copy is made through Objective-C, and has none of a Swift subclass's own properties: the first version kept the
/// view here, and crashed on iOS).
final class EmbeddedPlace: NSTextAttachment {
    init(size: CGSize) {
        super.init(data: nil, ofType: nil)
        bounds = CGRect(origin: .zero, size: size)
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override init(data contentData: Data?, ofType uti: String?) {
        super.init(data: contentData, ofType: uti)
    }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
        textContainer: NSTextContainer?, proposedLineFragment: CGRect, position: CGPoint
    ) -> CGRect {
        CGRect(origin: .zero, size: bounds.size)
    }

    /// Nothing: its view draws it.
    #if os(macOS)
        override func image(
            forBounds imageBounds: CGRect, textContainer: NSTextContainer?, characterIndex charIndex: Int
        ) -> NSImage? {
            Self.empty
        }

        private static let empty = NSImage(size: NSSize(width: 1, height: 1))
    #else
        override func image(
            forBounds imageBounds: CGRect, textContainer: NSTextContainer?, characterIndex charIndex: Int
        ) -> UIImage? {
            Self.empty
        }

        private static let empty = UIImage()
    #endif
}

/// The views of a text view's embedded blocks, placed at their attachments' frames after each layout. A block's view is
/// made only once its frame is in the window's visible area (with a screen of margin), and kept after: a page of
/// history that lands above what shows makes no views for its code blocks until they're scrolled to.
@MainActor
private final class EmbeddedViews {
    typealias Host = PlatformView

    /// Each slot's view, and the block it shows.
    private var hosts: [AnyHashable: (host: Host, block: ObjectIdentifier)] = [:]

    /// Places every embedded block's view in `parent` at its attachment's frame (`origin` is the text container's): a
    /// slot's view takes its block's new content when the block was built again, and the views of slots the text no
    /// longer has go.
    func place(in parent: PlatformView, manager: NSTextLayoutManager, storage: NSAttributedString, origin: CGPoint) {
        var seen: Set<AnyHashable> = []
        pending = false
        guard let content = manager.textContentManager else { return }
        storage.enumerateAttribute(.pitonEmbedded, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            guard let block = value as? EmbeddedBlock,
                let location = content.location(content.documentRange.location, offsetBy: range.location),
                let end = content.location(location, offsetBy: 1),
                let characters = NSTextRange(location: location, end: end)
            else { return }
            manager.ensureLayout(for: characters)
            guard let fragment = manager.textLayoutFragment(for: location) else { return }
            seen.insert(block.slot)
            // The block's room is its paragraph's first line: its fragment's line, at the block's size. (Asking the
            // fragment for its attachment's frame crashed on iOS 27 when no view provider was made.)
            let line = fragment.textLineFragments.first?.typographicBounds ?? .zero
            let frame = CGRect(
                x: fragment.layoutFragmentFrame.minX + line.minX + origin.x,
                y: fragment.layoutFragmentFrame.minY + line.maxY - block.size.height + origin.y,
                width: block.size.width, height: block.size.height)
            let host: Host
            if let kept = hosts[block.slot],
                kept.block == ObjectIdentifier(block) || update(kept.host, to: block)
            {
                host = kept.host
            } else {
                // A new slot, or one whose view can't show its new block (a fence that became a diagram).
                if let kept = hosts[block.slot] { remove(kept.host, slot: block.slot) }
                guard near(frame, in: parent) else {
                    pending = true
                    return
                }
                host = make(block, in: parent)
            }
            hosts[block.slot] = (host, ObjectIdentifier(block))
            if host.frame != frame { host.frame = frame }
        }
        for (slot, kept) in hosts where !seen.contains(slot) { remove(kept.host, slot: slot) }
    }

    private func remove(_ host: Host, slot: AnyHashable) {
        host.removeFromSuperview()
        hosts[slot] = nil
        #if os(iOS)
            controllers[ObjectIdentifier(host)] = nil
        #endif
    }

    /// Whether `frame` (in `parent`) is within a screen of the window's visible area; a parent not in a window yet
    /// (being measured) shows nothing. On iOS every block's view is made: its scroll view doesn't lay its content out
    /// as it scrolls, and nothing measured there needs it lazy.
    private func near(_ frame: CGRect, in parent: PlatformView) -> Bool {
        #if os(macOS)
            guard parent.window != nil else { return false }
            let visible = parent.visibleRect
            return frame.intersects(visible.insetBy(dx: 0, dy: -max(visible.height, 600)))
        #else
            return true
        #endif
    }

    /// Whether a block has no view yet: the text view then places its blocks again as the conversation scrolls.
    private(set) var pending = false

    /// Gives `host` its slot's new block; false when it can't show it (another kind of view).
    private func update(_ host: Host, to block: EmbeddedBlock) -> Bool {
        switch block.content {
        case .swiftUI(let view):
            #if os(macOS)
                guard let hosting = host as? NSHostingView<AnyView> else { return false }
                hosting.rootView = view
            #else
                guard let controller = controllers[ObjectIdentifier(host)] else { return false }
                controller.rootView = view
            #endif
            return true
        case .native(_, let update):
            return update(host)
        }
    }

    private func make(_ block: EmbeddedBlock, in parent: PlatformView) -> Host {
        let host: Host
        switch block.content {
        case .swiftUI(let view):
            #if os(macOS)
                let hosting = NSHostingView(rootView: view)
                hosting.sizingOptions = []
                host = hosting
            #else
                let controller = UIHostingController(rootView: view)
                controller.sizingOptions = []
                host = controller.view
                host.backgroundColor = .clear
                controllers[ObjectIdentifier(host)] = controller
            #endif
        case .native(let make, _):
            host = make()
        }
        parent.addSubview(host)
        return host
    }

    #if os(iOS)
        /// Each host view's controller, which owns it.
        private var controllers: [ObjectIdentifier: UIHostingController<AnyView>] = [:]
    #endif
}

#if os(macOS)
    typealias PlatformView = NSView
#else
    typealias PlatformView = UIView
#endif

/// A selection as plain text: characters marked `pitonCopy` give that text instead (an embedded block its text, a
/// drawn mark nothing).
enum CopiedText {
    static func plain(_ text: NSAttributedString, in range: NSRange) -> String {
        var result = ""
        let string = text.string as NSString
        text.enumerateAttribute(.pitonCopy, in: range, options: []) { value, run, _ in
            if let replacement = value as? String {
                result += replacement
            } else {
                result += string.substring(with: run)
            }
        }
        return result.replacingOccurrences(of: "\u{2028}", with: "\n")
    }
}
