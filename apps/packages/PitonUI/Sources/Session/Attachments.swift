import PitonKit
import SwiftUI
import UniformTypeIdentifiers

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// A prompt box's images above its text: a thumbnail for each (the host's, fetched once; an upload's from its data),
/// with a remove button while the box is enabled.
///
/// By keyboard (`focus_images`, ⇧⌘I): the row takes focus with the first image selected (`selection`); ← and → move,
/// ⇧← and ⇧→ extend, ⌘A selects all, and d, ⌫, or ⌦ remove what's selected. Esc gives focus back to the text, and so does
/// removing the last image (`done`).
struct AttachmentsRow: View {
    let store: Store
    let images: DraftImages
    let enabled: Bool
    /// The selected images while the row has focus; nil: the row doesn't have it.
    @Binding var selection: ImageSelection?
    /// Focus goes back to the text.
    let done: () -> Void
    @State private var loaded: [String: PlatformImage] = [:]
    @FocusState private var focused: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: theme.space.s) {
                    ForEach(Array(images.attached.enumerated()), id: \.element.id) { index, image in
                        tile(
                            loaded[image.id], selected: selection?.contains(index) == true,
                            remove: enabled ? { Task { await images.remove(image) } } : nil
                        )
                        .id(image.id)
                        .task(id: image.id) { await fetch(image) }
                    }
                    ForEach(images.uploading) { upload in
                        tile(PlatformImage(data: upload.data), selected: false, remove: nil)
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
        .focusable(selection != nil)
        .focusEffectDisabled()
        .focused($focused)
        .onChange(of: selection != nil) { _, selecting in focused = selecting }
        // Focus elsewhere (a click on the text) ends the selection.
        .onChange(of: focused) { _, now in if !now { selection = nil } }
        // Another device removed some: the selection stays inside what's left.
        .onChange(of: images.attached.count) { _, count in
            guard selection != nil else { return }
            selection = selection?.clamped(count: count)
            if selection == nil { done() }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard let current = selection else { return .ignored }
            let delta = press.key == .leftArrow ? -1 : 1
            let count = images.attached.count
            selection =
                press.modifiers.contains(.shift)
                ? current.extended(by: delta, count: count) : current.moved(by: delta, count: count)
            return .handled
        }
        .onKeyPress(keys: ["a"]) { press in
            guard selection != nil, press.modifiers == .command else { return .ignored }
            selection = .all(count: images.attached.count)
            return .handled
        }
        .onKeyPress(keys: ["d", .delete, .deleteForward]) { press in
            guard selection != nil, press.modifiers.subtracting([.capsLock, .numericPad]).isEmpty else {
                return .ignored
            }
            removeSelected()
            return .handled
        }
        .onKeyPress(.escape) {
            guard selection != nil else { return .ignored }
            selection = nil
            done()
            return .handled
        }
    }

    private func removeSelected() {
        guard let current = selection, enabled else { return }
        let attached = images.attached
        let removed = current.range.filter(attached.indices.contains).map { attached[$0] }
        let next = current.afterRemoving(count: attached.count)
        selection = next
        if next == nil { done() }
        Task { await images.remove(removed) }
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
            .clipped()
            .pitonShape(
                .s, fill: .clear, border: selected ? theme.accent.fg : theme.hairline,
                borderWidth: selected ? theme.borderWidth * 2 : nil)
            if let remove {
                Button("Remove", systemImage: "xmark", action: remove)
                    .labelStyle(.iconOnly)
                    .font(.system(size: theme.length("font.caption.size") * 0.8, weight: .bold))
                    .foregroundStyle(theme.text)
                    .frame(width: 18, height: 18)
                    .background(theme.raised, in: Circle())
                    .buttonStyle(.plain)
                    .padding(theme.space.xs)
            }
        }
    }

    private func fetch(_ image: DraftImage) async {
        guard loaded[image.id] == nil,
            let data = try? await store.draftImage(key: images.key, image: image.id),
            let bytes = Data(base64Encoded: data.data), let decoded = PlatformImage(data: bytes)
        else { return }
        loaded[image.id] = decoded
    }
}

/// The + button: the system's file picker for images, several at once. `opening` changes when a key asks for it
/// (`attach_images`).
struct AttachButton: View {
    let images: DraftImages
    var opening = 0
    @State private var picking = false

    var body: some View {
        Button("Attach images", systemImage: "plus") { picking = true }
            .buttonStyle(PromptControl(kind: .icon))
            .help("Attach images")
            .onChange(of: opening) { picking = true }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.image], allowsMultipleSelection: true) {
                result in
                guard case .success(let urls) = result else { return }
                let files = urls.compactMap(AttachableImages.read(url:))
                Task { await images.add(files) }
            }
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
    static func taken(_ data: Data, type: UTType?) -> (mimeType: String, data: Data)? {
        if let mime = type?.preferredMIMEType, AttachableImage.types.contains(mime) { return (mime, data) }
        guard let image = PlatformImage(data: data), let png = image.png else { return nil }
        return ("image/png", png)
    }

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
