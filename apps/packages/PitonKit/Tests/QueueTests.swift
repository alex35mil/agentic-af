import Foundation
import Testing

@testable import PitonKit

// The queue as the daemon sends it (the `snapshot.json` fixture, written by `fixtures` in cli/src/session/view.rs) and
// the `queue.*` requests as it takes them.

private func snapshotState() throws -> ViewState {
    let url = try #require(
        Bundle.module.url(forResource: "snapshot.json", withExtension: nil, subdirectory: "Fixtures"))
    guard case .snapshot(let snapshot) = try JSONDecoder().decode(Incoming.self, from: Data(contentsOf: url)) else {
        throw CancellationError()
    }
    return try #require(snapshot.state)
}

@Test func theQueueDecodesFromTheState() throws {
    // The steer was delivered; a follow-up with an image waits.
    let queue = try snapshotState().queue
    let waiting = try #require(queue.messages.first)
    #expect(queue.messages.count == 1)
    #expect(waiting.lane == .followUp && waiting.text == "and then this" && waiting.state == .waiting)
    #expect(waiting.images.map(\.mimeType) == ["image/png"])
    #expect(waiting.changeable)
}

@Test func onlyWaitingAndPausedMessagesChange() {
    let message = { (state: QueuedState) in QueuedMessage(id: 1, lane: .steer, text: "s", state: state) }
    #expect(message(.waiting).changeable)
    #expect(message(.paused).changeable)
    #expect(!message(.editing).changeable)
    #expect(!message(.sending).changeable)
}

@Test func queueRequestsAreTheDaemons() {
    let edit = Request.queue(7, .edit(3, draft: "box")).json(id: "q")
    #expect(edit["type"]?.string == "queue.edit")
    #expect(edit["session"] == .integer(7))
    #expect(edit["message"] == .integer(3))
    #expect(edit["draft"]?.string == "box")
    #expect(Request.queue(7, .switchLane(3)).json(id: "q")["type"]?.string == "queue.switch")
    #expect(Request.queue(7, .sendNow(3)).json(id: "q")["type"]?.string == "queue.send")
    #expect(Request.queue(7, .remove(3)).json(id: "q")["type"]?.string == "queue.remove")
    let cancel = Request.queue(7, .cancelEdit(draft: "box")).json(id: "q")
    #expect(cancel["type"]?.string == "queue.cancel_edit")
    #expect(cancel["message"] == nil)
}
