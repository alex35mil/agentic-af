import Foundation

/// Where a box's image changes go: the store's unsent queue (`Store`), which keeps them on the device and delivers
/// them in order through drops. A test passes its own.
@MainActor
public protocol ImageQueue: AnyObject {
    func attach(_ image: UnsentImage, data: Data, outcome: @escaping @MainActor (Store.ImageOutcome) -> Void)
    func detach(image: String, from draft: String, outcome: @escaping @MainActor (Store.ImageOutcome) -> Void)
    func waitingImages(of draft: String) -> [UnsentImage]
    func waitingImage(_ id: String) async -> Data?
    func watch(image id: String, outcome: @escaping @MainActor (Store.ImageOutcome) -> Void)
}

extension Store: ImageQueue {}

/// One prompt box's images, in order: the host's (`attached`), then the ones on their way there (`waiting`), kept on
/// the device until the host has them, through drops and restarts. Adding one creates the draft when the box has none
/// on the host yet; removing the last one of a draft without text removes the draft. The box follows the host's list
/// (another device added or removed one, the draft was sent).
@MainActor
@Observable
public final class DraftImages {
    /// An image on its way to the host: shown at once, from its data.
    public struct Waiting: Identifiable, Sendable, Equatable {
        public let id: String
        public let mimeType: String
        public let data: Data?
    }

    /// The draft's key: its text box's, read each time, so an image goes to the draft the box joined (`PromptDraft.follow`).
    public var key: String { currentKey() }
    /// What the draft is for, as its box's: a new image creates the draft for it.
    public var target: DraftTarget
    /// The host's list, in order.
    public private(set) var attached: [DraftImage]
    /// Images the host hasn't confirmed yet, in the order they were added.
    public private(set) var waiting: [Waiting] = []
    /// What the host refused, to show until the next change.
    public private(set) var problem: Problem?

    /// Why an image change didn't happen.
    public enum Problem: Sendable, Equatable, CustomStringConvertible {
        /// The host refused it (a type, a limit), or the box's own limits did.
        case refused(DraftRefusal)

        public var description: String {
            switch self {
            case .refused(let refusal): refusal.message
            }
        }
    }

    private let currentKey: @MainActor () -> String
    private let queue: any ImageQueue
    private let now: @MainActor () -> UInt64
    /// The host has the draft now (an attach made it): its text box is told, so it retargets and saves into it.
    public var onCreated: @MainActor () -> Void = {}

    public init(
        key: @escaping @MainActor () -> String, target: DraftTarget, attached: [DraftImage] = [],
        queue: any ImageQueue,
        now: @escaping @MainActor () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.currentKey = key
        self.target = target
        self.attached = attached
        self.queue = queue
        self.now = now
        restore()
    }

    /// The images of `draft`'s box, through `store`.
    public convenience init(store: Store, draft: PromptDraft, attached: [DraftImage] = []) {
        let fallback = draft.key
        self.init(
            key: { [weak draft] in draft?.key ?? fallback }, target: draft.target, attached: attached, queue: store)
        onCreated = { [weak draft] in draft?.created() }
    }

    /// Images waiting for this box's draft show, and the box hears what becomes of them: ones an earlier run left, or
    /// an unsent message's, taken back into the box (Edit).
    public func restore() {
        for image in queue.waitingImages(of: key) where !waiting.contains(where: { $0.id == image.id }) {
            waiting.append(Waiting(id: image.id, mimeType: image.mimeType, data: nil))
            let id = image.id
            queue.watch(image: id) { [weak self] outcome in self?.settle(id, outcome) }
            Task { [weak self] in
                guard let data = await self?.queue.waitingImage(id), let self,
                    let index = self.waiting.firstIndex(where: { $0.id == id })
                else { return }
                self.waiting[index] = Waiting(id: id, mimeType: image.mimeType, data: data)
            }
        }
    }

    /// How many the box holds, waiting included: what the per-draft limit counts.
    public var count: Int { attached.count + waiting.count }
    public var isEmpty: Bool { count == 0 }

    /// Adds images (each `(mimeType, data)`, in a type the host takes), in order. One over the host's limits isn't
    /// sent: the box says why. Each shows at once, waiting, and goes to the host in order, through drops.
    public func add(_ images: [(mimeType: String, data: Data)]) async {
        problem = nil
        for (mimeType, data) in images {
            if count >= AttachableImage.maxPerDraft {
                problem = .refused(
                    DraftRefusal(message: "A prompt takes at most \(AttachableImage.maxPerDraft) images."))
                return
            }
            if data.count > AttachableImage.maxBytes {
                problem = .refused(
                    DraftRefusal(message: "An image is at most \(AttachableImage.maxBytes / 1024 / 1024) MB."))
                continue
            }
            let image = UnsentImage(
                id: UUID().uuidString, draft: key, target: target, mimeType: mimeType, at: now())
            waiting.append(Waiting(id: image.id, mimeType: mimeType, data: data))
            let id = image.id
            queue.attach(image, data: data) { [weak self] outcome in self?.settle(id, outcome) }
        }
    }

    /// The host answered an image's upload. A box cleared since (its message sent) doesn't take it back.
    private func settle(_ id: String, _ outcome: Store.ImageOutcome) {
        guard waiting.contains(where: { $0.id == id }) else { return }
        waiting.removeAll { $0.id == id }
        switch outcome {
        case .attached(let images):
            attached = images
            onCreated()
        case .removed(let images):
            attached = images ?? []
        case .refused(let refusal):
            problem = .refused(refusal)
        }
    }

    /// Removes one attached image. The box drops it at once; the host is told in order, through drops.
    public func remove(_ image: DraftImage) async {
        problem = nil
        attached.removeAll { $0.id == image.id }
        queue.detach(image: image.id, from: key) { [weak self] outcome in
            switch outcome {
            case .removed(let images): self?.attached = images ?? []
            case .attached: break
            case .refused(let refusal): self?.problem = .refused(refusal)
            }
        }
    }

    /// Removes an image that's still waiting: one that never left the device just goes; one whose upload went out is
    /// removed from the host too.
    public func remove(waiting image: Waiting) {
        problem = nil
        waiting.removeAll { $0.id == image.id }
        queue.detach(image: image.id, from: key) { [weak self] outcome in
            switch outcome {
            case .removed(let images): self?.attached = images ?? []
            case .attached: break
            case .refused(let refusal): self?.problem = .refused(refusal)
            }
        }
    }

    /// Removes several attached images, in order.
    public func remove(_ images: [DraftImage]) async {
        for image in images { await remove(image) }
    }

    /// The box's content was sent: a problem with an earlier change is over.
    public func sent() {
        problem = nil
    }

    /// The box was sent with its images: it shows none. Those still waiting go to the host first, then the message
    /// (the store's queue keeps that order); their outcomes no longer change this box.
    public func cleared() {
        attached = []
        waiting = []
        problem = nil
    }

    /// The host's list changed (another device, or the draft was sent or deleted): the box shows it. An image the host
    /// now lists isn't waiting any more.
    public func follow(_ images: [DraftImage]?) {
        attached = images ?? []
        let listed = Set(attached.map(\.id))
        waiting.removeAll { listed.contains($0.id) }
    }
}
