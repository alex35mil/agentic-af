import Foundation
import Synchronization
import Testing

@testable import PitonKit

/// Counts the core's requests, and answers each with the code as one plain line.
private final class Core: Sendable {
    let asked = Mutex<[String]>([])
    let failNext = Mutex(false)
    let delay: Duration

    init(delay: Duration = .zero) { self.delay = delay }

    var fetch: CodeHighlights.Fetch {
        { [self] language, code in
            asked.withLock { $0.append(code) }
            try await Task.sleep(for: delay)
            if failNext.withLock({
                let fail = $0
                $0 = false
                return fail
            }) {
                throw URLError(.notConnectedToInternet)
            }
            return HighlightedCode(language: language, lines: [[CodeRun(text: code)]])
        }
    }
}

@Test func asksOncePerCode() async throws {
    let core = Core()
    let highlights = CodeHighlights(fetch: core.fetch)
    #expect(await highlights.cached(language: "rust", code: "a") == nil)
    let first = try await highlights.highlight(language: "rust", code: "a")
    let again = try await highlights.highlight(language: "rust", code: "a")
    #expect(first == again)
    #expect(await highlights.cached(language: "rust", code: "a") == first)
    // Another language is other code.
    _ = try await highlights.highlight(language: nil, code: "a")
    #expect(core.asked.withLock { $0 } == ["a", "a"])
}

@Test func concurrentAsksShareOneRequest() async throws {
    let core = Core(delay: .milliseconds(50))
    let highlights = CodeHighlights(fetch: core.fetch)
    async let one = highlights.highlight(language: "rust", code: "a")
    async let two = highlights.highlight(language: "rust", code: "a")
    let (a, b) = try await (one, two)
    #expect(a == b)
    #expect(core.asked.withLock { $0 } == ["a"])
}

@Test func dropsTheLeastRecentlyUsedPastItsBudget() async throws {
    let core = Core()
    let highlights = CodeHighlights(budget: 10, fetch: core.fetch)
    _ = try await highlights.highlight(language: nil, code: "aaaa")
    _ = try await highlights.highlight(language: nil, code: "bbbb")
    _ = try await highlights.highlight(language: nil, code: "aaaa")
    _ = try await highlights.highlight(language: nil, code: "cccc")
    #expect(await highlights.cached(language: nil, code: "bbbb") == nil, "the least recently used goes")
    #expect(await highlights.cached(language: nil, code: "aaaa") != nil)
    #expect(await highlights.cached(language: nil, code: "cccc") != nil)
    _ = try await highlights.highlight(language: nil, code: "far too long")
    #expect(await highlights.cached(language: nil, code: "far too long") == nil, "larger than the budget: never kept")
}

@Test func aFailureIsntKept() async throws {
    let core = Core()
    core.failNext.withLock { $0 = true }
    let highlights = CodeHighlights(fetch: core.fetch)
    await #expect(throws: URLError.self) { try await highlights.highlight(language: nil, code: "a") }
    #expect(await highlights.cached(language: nil, code: "a") == nil)
    _ = try await highlights.highlight(language: nil, code: "a")
    #expect(core.asked.withLock { $0 } == ["a", "a"])
}
