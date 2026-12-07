import Foundation
import PitonBenchFixture
import XCTest

@testable import PitonKit

/// What the conversation's model work costs over the bench's long conversation (`LongConversation`): XCTest prints each
/// `measure` block's average. No thresholds: machines differ. A Task that changes the conversation's model work compares
/// these averages before and after its change (docs/development.md, "Measuring the conversation"); the app's own cost is
/// the bench's (`mise run apps:bench`).
final class ConversationPerformanceTests: XCTestCase {
    private let options: XCTMeasureOptions = {
        let options = XCTMeasureOptions()
        options.iterationCount = 10
        return options
    }()

    private static let conversation = LongConversation()

    /// The snapshot as the connection decodes it.
    private static let snapshot: Snapshot = {
        do {
            let data = try JSONEncoder().encode(conversation.snapshot(seq: 0, status: .idle))
            return try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            preconditionFailure("the bench conversation doesn't decode as a snapshot: \(error)")
        }
    }()

    /// A turn streaming: 600 text deltas into a new agent message.
    private static let streamed: [ChangeLine] = {
        let id = Int64(conversation.nextID)
        var lines = [
            LongConversation.change(
                seq: 1,
                .object([
                    "op": .string("append"),
                    "item": LongConversation.assistant(id: Int(id), text: "", calls: [], streaming: true),
                ]))
        ]
        for (index, text) in Words.deltas(600).enumerated() {
            lines.append(
                LongConversation.change(
                    seq: index + 2,
                    .object([
                        "op": .string("delta"), "item": .integer(id), "index": .integer(0), "field": .string("text"),
                        "text": .string(text),
                    ])))
        }
        do {
            return try lines.map { try JSONDecoder().decode(ChangeLine.self, from: JSONEncoder().encode($0)) }
        } catch {
            preconditionFailure("the bench changes don't decode: \(error)")
        }
    }()

    /// The snapshot applied, then a streaming turn's changes, one at a time as the connection applies them.
    func testApplyingAStreamingTurn() throws {
        let snapshot = Self.snapshot
        let lines = Self.streamed
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()], options: options) {
            var model = SessionModel(session: LongConversation.session)
            do {
                try model.apply(snapshot)
                for line in lines { try model.apply(line) }
            } catch {
                XCTFail("\(error)")
            }
        }
    }

    /// What the conversation shows of every item (`ItemDisplay`): text without image notes, Markdown, tool summaries.
    func testDerivingWhatEachItemShows() {
        let items = Self.snapshot.items
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()], options: options) {
            for item in items { _ = ItemDisplay(item) }
        }
    }
}
