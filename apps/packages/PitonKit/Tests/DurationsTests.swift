import Foundation
import Testing

@testable import PitonKit

/// The apps word durations as the core does: the daemon's tests write how `runs::human` words each sample.
@Test func durationsMatchTheDaemon() throws {
    let url = try #require(
        Bundle.module.url(forResource: "durations.json", withExtension: nil, subdirectory: "Fixtures"))
    let samples = try JSONDecoder().decode([[JSONValue]].self, from: Data(contentsOf: url))
    #expect(!samples.isEmpty)
    for sample in samples {
        guard case .number(let seconds) = sample[0], case .text(let words) = sample[1] else {
            Issue.record("a sample is [seconds, words]: \(sample)")
            continue
        }
        #expect(Durations.human(seconds: Int64(seconds)) == words)
    }
    #expect(Durations.human(milliseconds: 63_900) == "1m 3s")
}

/// One fixture sample's value: its seconds or its words.
private enum JSONValue: Decodable {
    case number(Double)
    case text(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else {
            self = .text(try container.decode(String.self))
        }
    }
}
