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

    /// The images on the pasteboard: files first, else image data; none when it holds text only.
    @MainActor static func pasted() -> [(mimeType: String, data: Data)] {
        #if canImport(UIKit)
            let board = UIPasteboard.general
            if let urls = board.urls, !urls.isEmpty {
                let files = urls.filter(\.isFileURL).compactMap(read(url:))
                if !files.isEmpty { return files }
            }
            return board.images?.compactMap { $0.png.map { ("image/png", $0) } } ?? []
        #else
            let board = NSPasteboard.general
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
                as? [URL], !urls.isEmpty
            {
                let files = urls.compactMap(read(url:))
                if !files.isEmpty { return files }
            }
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                if let data = board.data(forType: type) {
                    return taken(data, type: type == .png ? .png : .tiff).map { [$0] } ?? []
                }
            }
            return []
        #endif
    }
}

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
