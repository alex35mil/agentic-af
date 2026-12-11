import PitonKit
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import PhotosUI
#endif

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// A prompt box's images above its text: a thumbnail for each (the host's, fetched once; an upload's from its data),
/// with a remove button while the box is enabled. A click on an attached image opens the viewer on the box's images, at
/// it (`open`).
///
/// By keyboard (`focus_images`, ⇧⌘I): the first image is selected (`selection`); ← and → move, ⇧← and ⇧→ extend, ⌘A
/// selects all, d, ⌫, or ⌦ remove what's selected, and Space opens the cursor's image in the viewer
/// (`ImageSelection.press`). Esc, or any other key, ends it and the text has the keys again, as does removing the last
/// image. The keys reach the selection whatever has SwiftUI's focus: the box routes them (`ImageKeys`) while there's one.
struct AttachmentsRow: View {
    let images: DraftImages
    /// The attached images as fetched: the box's, which the viewer shows too.
    let library: ImageLibrary
    let enabled: Bool
    /// The selected images; nil: none, the text has the keys.
    let selection: ImageSelection?
    /// Opens the viewer at the attached image at this position.
    let open: (Int) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: theme.space.s) {
                    ForEach(Array(images.attached.enumerated()), id: \.element.id) { index, image in
                        let source = ImageSource.draft(key: images.key, image: image.id)
                        tile(
                            loaded(source), selected: selection?.contains(index) == true,
                            remove: enabled ? { Task { await images.remove(image) } } : nil
                        )
                        .contentShape(PitonShape(.s, in: theme))
                        .onTapGesture { open(index) }
                        .accessibilityAddTraits(.isButton)
                        .id(image.id)
                        .task(id: source) { await library.fetch(source) }
                    }
                    // On their way to the host, kept on the device through drops: removable like any other.
                    ForEach(images.waiting) { waiting in
                        tile(
                            waiting.data.flatMap { PlatformImage(data: $0) }, selected: false,
                            remove: enabled ? { images.remove(waiting: waiting) } : nil
                        )
                        .overlay { PitonProgressBar(active: true).padding(.horizontal, theme.space.xs) }
                    }
                }
                // Room for the selection's outline.
                .padding(theme.borderWidth * 2)
            }
            .scrollIndicators(.hidden)
            // The cursor's image stays in view as it moves.
            .onChange(of: selection?.cursor) { _, cursor in
                guard let cursor, images.attached.indices.contains(cursor) else { return }
                proxy.scrollTo(images.attached[cursor].id)
            }
        }
        .opacity(enabled ? 1 : theme.control.disabled)
    }

    private var side: CGFloat { theme.length("prompt.image.size") }

    private func tile(_ image: PlatformImage?, selected: Bool, remove: (() -> Void)?) -> some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let image {
                    Image(platformImage: image).resizable().scaledToFill()
                } else {
                    theme.base
                }
            }
            .frame(width: side, height: side)
            // Clipped to the tile's own shape, so the outline drawn on that shape meets the image at every corner.
            .clipShape(PitonShape(.s, in: theme))
            .overlay {
                // The stroke straddles the shape's edge: clipped to the shape, its inner half is what shows, the same at
                // every corner and side.
                PitonShape(.s, in: theme)
                    .stroke(
                        selected ? theme.accent.fg : theme.hairline,
                        lineWidth: (selected ? theme.borderWidth * 2 : theme.borderWidth) * 2
                    )
                    .clipShape(PitonShape(.s, in: theme))
            }
            if let remove {
                Button("Remove", systemImage: "xmark", action: remove)
                    .labelStyle(.iconOnly)
                    .font(.system(size: theme.typography.points(.caption) * 0.8, weight: .bold))
                    .foregroundStyle(theme.text)
                    .frame(width: 18, height: 18)
                    .background(theme.raised, in: Circle())
                    .buttonStyle(.plain)
                    .padding(theme.space.xs)
            }
        }
    }

    private func loaded(_ source: ImageSource) -> PlatformImage? {
        switch library.loads[source] {
        case .loaded(let image)?: image
        case .loading?, .failed?, nil: nil
        }
    }
}

/// The + button: the system's file picker for images, several at once. `opening` changes when a key asks for it
/// (`attach_images`).
///
/// On iOS + asks where from first, in a Piton menu: the photo library (the system's photo picker, which needs no access
/// to the library: it hands over only what's picked) or Files. The Mac opens the file picker at once.
struct AttachButton: View {
    let images: DraftImages
    var opening = 0
    @State private var picking = false
    #if os(iOS)
        @State private var choosingPhotos = false
        @State private var photos: [PhotosPickerItem] = []
        @State private var frame: CGRect = .zero
        @Environment(ActionHandler.self) private var actions
    #endif

    var body: some View {
        Button("Attach images", systemImage: "plus") { start() }
            .buttonStyle(PromptControl(kind: .icon))
            .help("Attach images")
            .onChange(of: opening) { start() }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.image], allowsMultipleSelection: true) {
                result in
                guard case .success(let urls) = result else { return }
                let files = urls.compactMap(AttachableImages.read(url:))
                Task { await images.add(files) }
            }
            #if os(iOS)
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    frame = $0
                }
                .photosPicker(
                    isPresented: $choosingPhotos, selection: $photos,
                    maxSelectionCount: max(AttachableImage.maxPerDraft - images.count, 1), matching: .images,
                    preferredItemEncoding: .compatible
                )
                .onChange(of: photos) { _, picked in
                    guard !picked.isEmpty else { return }
                    photos = []
                    Task { await images.add(await AttachableImages.read(photos: picked)) }
                }
            #endif
    }

    private func start() {
        #if os(iOS)
            let menu = PitonMenuList(
                entries: [
                    MenuEntry(id: "photos", title: "Photo Library", systemImage: "photo.on.rectangle") {
                        choosingPhotos = true
                    },
                    MenuEntry(id: "files", title: "Files", systemImage: "folder") { picking = true },
                ], title: "Attach images", close: { actions.menu = nil })
            actions.menu = WindowMenu(anchor: frame, content: AnyView(menu))
        #else
            picking = true
        #endif
    }
}

/// Turning what the user gives (a file, the pasteboard, a drop) into images the host takes: PNG, JPEG, GIF, and WebP as
/// they are, anything else an image can be read from converted to PNG.
enum AttachableImages {
    /// An image file's data in a type the host takes; nil when it isn't an image.
    static func read(url: URL) -> (mimeType: String, data: Data)? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let type = UTType(filenameExtension: url.pathExtension)
        return taken(data, type: type)
    }

    /// `data` as it is when its type is one the host takes, else converted to PNG.
    /// `data` in a type the host takes (`AttachableImage.convert`).
    static func taken(_ data: Data, type: UTType?) -> (mimeType: String, data: Data)? {
        AttachableImage.convert(data, type: type)
    }

    #if os(iOS)
        /// Photos picked in the photo picker, in order, each in a type the host takes; one that can't be loaded is left
        /// out.
        static func read(photos: [PhotosPickerItem]) async -> [(mimeType: String, data: Data)] {
            var read: [(mimeType: String, data: Data)] = []
            for item in photos {
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                let type = item.supportedContentTypes.first { $0.conforms(to: .image) }
                if let image = taken(data, type: type) { read.append(image) }
            }
            return read
        }
    #endif

    #if os(macOS)
        /// The images ⌘V attaches: image files first; else image data, but only when the pasteboard holds no text, which
        /// pastes into the field instead. Files come before that check because Finder puts a copied file's name on the
        /// pasteboard as text too.
        @MainActor static func pasted() -> [(mimeType: String, data: Data)] {
            let board = NSPasteboard.general
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                as? [URL], !urls.isEmpty
            {
                let files = urls.compactMap(read(url:))
                if !files.isEmpty { return files }
            }
            guard board.string(forType: .string) == nil else { return [] }
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                if let data = board.data(forType: type) {
                    return taken(data, type: type == .png ? .png : .tiff).map { [$0] } ?? []
                }
            }
            return []
        }
    #endif
}

#if os(iOS)
    /// Pasting into the prompt box on iOS: every Paste (the edit menu's, ⌘V, the keyboard's paste suggestion) goes to the
    /// field's text view, which pastes only text. Installed on that view (`install(on:)`) as its paste delegate, the
    /// handler pastes each item that reads as text as plain text, and takes image-only items out of the text: when none of
    /// a paste's items carried text, its images go to `paste`, while `enabled`.
    ///
    /// The text view is SwiftUI's own (the first responder while the field has focus): a stopgap until the prompt has its
    /// own text view, which takes this over. The keyboard's suggestion offers an image only to a text view that edits
    /// attributed text, so the view does while the pasteboard holds images and no text; the pasted text stays plain.
    @MainActor final class ImagePasteHandler: NSObject, UITextPasteDelegate {
        var enabled = false
        var paste: ([(mimeType: String, data: Data)]) -> Void = { _ in }
        private weak var textView: UITextView?
        /// One paste's items, as the view hands them over one by one; read once the paste is done.
        private var batch: [PastedItem] = []
        private var observers: [NSObjectProtocol] = []

        private enum PastedItem {
            case text
            case image(NSItemProvider)
        }

        /// Becomes `textView`'s paste delegate (the view holds it weakly: the box keeps it) and lets it take images.
        func install(on textView: UITextView) {
            if textView !== self.textView {
                self.textView = textView
                var types = textView.pasteConfiguration?.acceptableTypeIdentifiers ?? []
                if !types.contains(UTType.image.identifier) {
                    types.append(UTType.image.identifier)
                    textView.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: types)
                }
                textView.pasteDelegate = self
            }
            if observers.isEmpty {
                // A copy here, and one in another app (seen when this one is active again).
                for name in [UIPasteboard.changedNotification, UIApplication.didBecomeActiveNotification] {
                    observers.append(
                        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                            [weak self] _ in
                            MainActor.assumeIsolated { self?.followPasteboard() }
                        })
                }
            }
            followPasteboard()
        }

        /// Attributed editing only while the pasteboard holds images and no text: what the keyboard's suggestion needs to
        /// offer an image. Metadata only, so no paste prompt.
        private func followPasteboard() {
            let board = UIPasteboard.general
            textView?.allowsEditingTextAttributes = board.hasImages && !board.hasStrings
        }

        func textPasteConfigurationSupporting(
            _ supporting: any UITextPasteConfigurationSupporting, transform item: any UITextPasteItem
        ) {
            let provider = item.itemProvider
            if provider.canLoadObject(ofClass: String.self) {
                // Its string, not the view's default (which with attributed editing keeps styling and images).
                collect(.text)
                Task {
                    if let string = await Self.string(provider) {
                        item.setResult(string: string)
                    } else {
                        item.setNoResult()
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                item.setNoResult()
                collect(.image(provider))
            } else {
                item.setNoResult()
            }
        }

        func textPasteConfigurationSupporting(
            _ supporting: any UITextPasteConfigurationSupporting,
            combineItemAttributedStrings itemStrings: [NSAttributedString], for textRange: UITextRange
        ) -> NSAttributedString {
            // Plain text in the field's font: the source's styling never shows.
            let joined = itemStrings.map(\.string).joined()
            let font = (supporting as? UITextView)?.font
            return NSAttributedString(string: joined, attributes: font.map { [.font: $0] } ?? [:])
        }

        /// The view hands over a paste's items one after another in one turn: the batch is read on the next.
        private func collect(_ item: PastedItem) {
            if batch.isEmpty { Task { self.finish() } }
            batch.append(item)
        }

        private func finish() {
            let items = batch
            batch = []
            var providers: [NSItemProvider] = []
            for item in items {
                switch item {
                case .text: return
                case .image(let provider): providers.append(provider)
                }
            }
            guard enabled, !providers.isEmpty else { return }
            Task {
                var images: [(mimeType: String, data: Data)] = []
                for provider in providers {
                    if let image = await Self.load(provider) { images.append(image) }
                }
                if !images.isEmpty { paste(images) }
            }
        }

        /// The provider's text; nil when it can't be loaded.
        private static func string(_ provider: NSItemProvider) async -> String? {
            await withCheckedContinuation { done in
                _ = provider.loadObject(ofClass: String.self) { string, _ in done.resume(returning: string) }
            }
        }

        /// The provider's image data in a type the host takes; nil when it can't be loaded or converted.
        private static func load(_ provider: NSItemProvider) async -> (mimeType: String, data: Data)? {
            let data: Data? = await withCheckedContinuation { done in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    done.resume(returning: data)
                }
            }
            return data.flatMap { AttachableImages.taken($0, type: nil) }
        }
    }
#endif

#if os(macOS)
    /// ⌘V in the window while `active` (the prompt box has focus): when the pasteboard has images, `paste` gets them and
    /// the key goes no further; otherwise the key goes on to the menu's Paste (text into the field). A local key
    /// monitor, as the window's keymap uses (`KeyDispatcher`): it sees the key before the menu's key equivalent.
    struct ImagePasteMonitor: NSViewRepresentable {
        let active: Bool
        let paste: ([(mimeType: String, data: Data)]) -> Void

        func makeNSView(context: Context) -> MonitorView {
            let view = MonitorView()
            update(view)
            return view
        }

        func updateNSView(_ view: MonitorView, context: Context) { update(view) }

        private func update(_ view: MonitorView) {
            view.active = active
            view.paste = paste
        }

        final class MonitorView: NSView {
            var active = false
            var paste: ([(mimeType: String, data: Data)]) -> Void = { _ in }
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard let window else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                    guard let self, self.active, event.window === window,
                        event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                        event.charactersIgnoringModifiers?.lowercased() == "v"
                    else { return event }
                    let pasted = MainActor.assumeIsolated { AttachableImages.pasted() }
                    guard !pasted.isEmpty else { return event }
                    self.paste(pasted)
                    return nil
                }
            }

            override func removeFromSuperview() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                super.removeFromSuperview()
            }
        }
    }
#endif

#if os(macOS)
    /// The keys of a prompt box's image selection, while there's one (`active`): a local key monitor sees them before the
    /// text field (which would take ⌫, ⌘A, and the arrows) and the menus. A key the selection takes goes no further;
    /// any other key ends the selection (`press` says so) and goes on to the text.
    struct ImageKeyMonitor: NSViewRepresentable {
        let active: Bool
        let press: (ImageKey) -> Bool

        func makeNSView(context: Context) -> MonitorView {
            let view = MonitorView()
            update(view)
            return view
        }

        func updateNSView(_ view: MonitorView, context: Context) { update(view) }

        private func update(_ view: MonitorView) {
            view.active = active
            view.press = press
        }

        /// The key an event is, for the selection.
        static func key(_ event: NSEvent) -> ImageKey {
            let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
            switch (event.keyCode, modifiers) {
            case (123, []): return .left
            case (124, []): return .right
            case (123, .shift): return .shiftLeft
            case (124, .shift): return .shiftRight
            // ⌫ and ⌦ (forward delete).
            case (51, []), (117, []): return .remove
            case (53, []): return .escape
            case (49, []): return .preview
            default: break
            }
            switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
            case ("a", .command): return .selectAll
            case ("d", []): return .remove
            default: return .other
            }
        }

        final class MonitorView: NSView {
            var active = false
            var press: (ImageKey) -> Bool = { _ in false }
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard let window else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                    guard let self, self.active, event.window === window else { return event }
                    let handled = MainActor.assumeIsolated { self.press(ImageKeyMonitor.key(event)) }
                    return handled ? nil : event
                }
            }

            override func removeFromSuperview() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                super.removeFromSuperview()
            }
        }
    }
#endif

extension PlatformImage {
    /// The image as PNG data.
    var png: Data? {
        #if canImport(UIKit)
            pngData()
        #else
            guard let tiff = tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
            return bitmap.representation(using: .png, properties: [:])
        #endif
    }
}
