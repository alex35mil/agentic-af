import Foundation

/// One prompt box's images, as the app keeps them: the host's list (`attached`, in order), and the ones on their way
/// there (`uploading`). Each image change is its own request to the host, so it's never part of the text's save race:
/// adding one creates the draft when the box has none on the host yet, removing the last one of a draft without text
/// removes the draft. The box follows the host's list (another device added or removed one, the draft was sent).
@MainActor
@Observable
public final class DraftImages {
    /// An image on its way to the host: shown at once, with what it'll be.
    public struct Upload: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let mimeType: String
        public let data: Data
    }

    /// The draft's key: its text box's, read each time, so an image goes to the draft the box joined (`PromptDraft.follow`).
    public var key: String { currentKey() }
    /// What the draft is for, as its box's: a new image creates the draft for it.
    public var target: DraftTarget
    /// The host's list, in order.
    public private(set) var attached: [DraftImage]
    public private(set) var uploading: [Upload] = []
    /// Why the last change was refused, to show.
    public private(set) var error: String?

    private let currentKey: @MainActor () -> String
    private let attach: @MainActor (String, DraftTarget, String, Data) async throws -> Draft
    private let detach: @MainActor (String, String) async throws -> Draft?
    /// The host has the draft now (an attach made it): its text box is told, so it retargets and saves into it.
    public var onCreated: @MainActor () -> Void = {}

    public init(
        key: @escaping @MainActor () -> String, target: DraftTarget, attached: [DraftImage] = [],
        attach: @escaping @MainActor (String, DraftTarget, String, Data) async throws -> Draft,
        detach: @escaping @MainActor (String, String) async throws -> Draft?
    ) {
        self.currentKey = key
        self.target = target
        self.attached = attached
        self.attach = attach
        self.detach = detach
    }

    /// The images of `draft`'s box, through `store`.
    public convenience init(store: Store, draft: PromptDraft, attached: [DraftImage] = []) {
        let fallback = draft.key
        self.init(
            key: { [weak draft] in draft?.key ?? fallback }, target: draft.target, attached: attached,
            attach: { key, target, mimeType, data in
                try await store.attachImage(key: key, target: target, mimeType: mimeType, data: data)
            },
            detach: { key, image in try await store.detachImage(key: key, image: image) })
        onCreated = { [weak draft] in draft?.created() }
    }

    /// How many the box holds, uploading included: what the per-draft limit counts.
    public var count: Int { attached.count + uploading.count }
    public var isEmpty: Bool { count == 0 }

    /// Adds images (each `(mimeType, data)`, in a type the host takes), in order. One over the host's limits isn't
    /// sent: the box says why.
    public func add(_ images: [(mimeType: String, data: Data)]) async {
        error = nil
        for (mimeType, data) in images {
            if count >= AttachableImage.maxPerDraft {
                error = "A prompt takes at most \(AttachableImage.maxPerDraft) images."
                return
            }
            if data.count > AttachableImage.maxBytes {
                error = "An image is at most \(AttachableImage.maxBytes / 1024 / 1024) MB."
                continue
            }
            let upload = Upload(id: UUID(), mimeType: mimeType, data: data)
            uploading.append(upload)
            do {
                let draft = try await attach(key, target, mimeType, data)
                attached = draft.images
                onCreated()
            } catch {
                self.error = String(describing: error)
            }
            uploading.removeAll { $0.id == upload.id }
        }
    }

    /// Removes one attached image.
    public func remove(_ image: DraftImage) async {
        error = nil
        let before = attached
        attached.removeAll { $0.id == image.id }
        do {
            attached = try await detach(key, image.id)?.images ?? []
        } catch {
            attached = before
            self.error = String(describing: error)
        }
    }

    /// Removes several attached images, in order; one refused stops there (the box says why).
    public func remove(_ images: [DraftImage]) async {
        for image in images {
            await remove(image)
            if error != nil { return }
        }
    }

    /// The host's list changed (another device, or the draft was sent or deleted): the box shows it.
    public func follow(_ images: [DraftImage]?) {
        attached = images ?? []
    }
}
