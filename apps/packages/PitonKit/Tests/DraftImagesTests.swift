import Foundation
import Testing

@testable import PitonKit

/// The store's image queue and a host behind it, for a box's images: attaches and removals wait until the test delivers
/// them (`deliver`), as the store waits for a connection; the host refuses what `refuse` says.
@MainActor
final class FakeImageQueue: ImageQueue {
    /// What the host lists, by draft.
    var hosted: [String: [DraftImage]] = [:]
    /// Changes not delivered yet, in order.
    private(set) var queued: [(change: Change, outcome: @MainActor (Store.ImageOutcome) -> Void)] = []
    var refuse: String?
    /// Images the queue had before the box opened (an earlier run's).
    var earlier: [UnsentImage] = []
    var watched: [String: @MainActor (Store.ImageOutcome) -> Void] = [:]

    enum Change: Equatable {
        case attach(UnsentImage)
        case detach(draft: String, image: String)
    }

    func attach(_ image: UnsentImage, data: Data, outcome: @escaping @MainActor (Store.ImageOutcome) -> Void) {
        queued.append((.attach(image), outcome))
    }

    func detach(image: String, from draft: String, outcome: @escaping @MainActor (Store.ImageOutcome) -> Void) {
        // One still queued never left the device: it just goes.
        let waiting = queued.firstIndex { entry in
            if case .attach(let queued) = entry.change { return queued.id == image && queued.draft == draft }
            return false
        }
        if let waiting {
            queued.remove(at: waiting)
            return
        }
        queued.append((.detach(draft: draft, image: image), outcome))
    }

    func waitingImages(of draft: String) -> [UnsentImage] { earlier.filter { $0.draft == draft } }
    func waitingImage(_ id: String) async -> Data? { Data([9]) }
    func watch(image id: String, outcome: @escaping @MainActor (Store.ImageOutcome) -> Void) { watched[id] = outcome }

    /// The host answers every queued change, in order.
    func deliver() {
        let now = queued
        queued.removeAll()
        for (change, outcome) in now {
            if let refuse {
                outcome(.refused(DraftRefusal(message: refuse)))
                continue
            }
            switch change {
            case .attach(let image):
                if !hosted[image.draft, default: []].contains(where: { $0.id == image.id }) {
                    hosted[image.draft, default: []].append(
                        DraftImage(id: image.id, mimeType: image.mimeType, size: 1))
                }
                outcome(.attached(hosted[image.draft] ?? []))
            case .detach(let draft, let image):
                hosted[draft]?.removeAll { $0.id == image }
                outcome(.removed(hosted[draft]?.isEmpty == false ? hosted[draft] : nil))
            }
        }
    }
}

@MainActor
private func box(_ queue: FakeImageQueue, attached: [DraftImage] = []) -> DraftImages {
    DraftImages(key: { "d1" }, target: .session(7), attached: attached, queue: queue)
}

/// Added images show at once, waiting, and become attached in place once the host has them, under the same id.
@MainActor @Test func anImageWaitsThenIsAttachedInPlace() async {
    let queue = FakeImageQueue()
    let images = box(queue)
    var created = 0
    images.onCreated = { created += 1 }
    await images.add([("image/png", Data([1])), ("image/jpeg", Data([2, 3]))])
    #expect(images.waiting.map(\.mimeType) == ["image/png", "image/jpeg"])
    #expect(images.attached.isEmpty)
    #expect(images.count == 2)
    let ids = images.waiting.map(\.id)
    queue.deliver()
    #expect(images.waiting.isEmpty)
    #expect(images.attached.map(\.id) == ids, "the box's id is the host's")
    #expect(created == 2)
}

/// The box's own limits are checked before anything is queued.
@MainActor @Test func limitsAreCheckedBeforeQueuing() async {
    let queue = FakeImageQueue()
    let images = box(queue)
    await images.add([("image/png", Data(count: AttachableImage.maxBytes + 1))])
    #expect(images.problem != nil && images.isEmpty && queue.queued.isEmpty)
}

/// A refused upload leaves the box and says why; what's attached stays.
@MainActor @Test func aRefusedImageShowsWhyAndLeaves() async {
    let queue = FakeImageQueue()
    let images = box(queue, attached: [DraftImage(id: "x", mimeType: "image/png", size: 1)])
    queue.refuse = "a prompt takes at most 10 images"
    await images.add([("image/png", Data([1]))])
    queue.deliver()
    #expect(images.waiting.isEmpty)
    #expect(images.attached.map(\.id) == ["x"])
    #expect(images.problem == .refused(DraftRefusal(message: "a prompt takes at most 10 images")))
    images.sent()
    #expect(images.problem == nil)
}

/// An image removed while it's still waiting goes, and the host never hears of it.
@MainActor @Test func removingAWaitingImageSendsNothing() async {
    let queue = FakeImageQueue()
    let images = box(queue)
    await images.add([("image/png", Data([1]))])
    images.remove(waiting: images.waiting[0])
    #expect(images.isEmpty)
    #expect(queue.queued.isEmpty)
    queue.deliver()
    #expect(queue.hosted.isEmpty)
}

/// Removing attached images drops them from the box at once; the host follows in order.
@MainActor @Test func removingSeveralImages() async {
    let queue = FakeImageQueue()
    let attached = ["a", "b", "c"].map { DraftImage(id: $0, mimeType: "image/png", size: 1) }
    queue.hosted["d1"] = attached
    let images = box(queue, attached: attached)
    await images.remove(Array(images.attached.prefix(2)))
    #expect(images.attached.map(\.id) == ["c"])
    queue.deliver()
    #expect(queue.hosted["d1"]?.map(\.id) == ["c"])
    #expect(images.attached.map(\.id) == ["c"])
}

/// The box was sent: it shows no images, and an upload answered after doesn't bring one back.
@MainActor @Test func aClearedBoxStaysClear() async {
    let queue = FakeImageQueue()
    let images = box(queue)
    await images.add([("image/png", Data([1]))])
    images.cleared()
    queue.deliver()
    #expect(images.isEmpty)
}

/// Images an earlier run left waiting for this box show when it opens, and settle when the host has them.
@MainActor @Test func anEarlierRunsImagesShowWaiting() async throws {
    let queue = FakeImageQueue()
    queue.earlier = [UnsentImage(id: "old", draft: "d1", target: .session(7), mimeType: "image/png", at: 1)]
    let images = box(queue)
    #expect(images.waiting.map(\.id) == ["old"])
    try await until { images.waiting.first?.data != nil }
    let outcome = try #require(queue.watched["old"])
    outcome(.attached([DraftImage(id: "old", mimeType: "image/png", size: 1)]))
    #expect(images.waiting.isEmpty && images.attached.map(\.id) == ["old"])
}

/// The host's list wins when it changes; an image it lists isn't waiting any more.
@MainActor @Test func theBoxFollowsTheHost() async {
    let queue = FakeImageQueue()
    let images = box(queue)
    await images.add([("image/png", Data([1]))])
    let id = images.waiting[0].id
    images.follow([
        DraftImage(id: id, mimeType: "image/png", size: 1), DraftImage(id: "x", mimeType: "image/gif", size: 1),
    ])
    #expect(images.waiting.isEmpty)
    #expect(images.attached.map(\.id) == [id, "x"])
}
