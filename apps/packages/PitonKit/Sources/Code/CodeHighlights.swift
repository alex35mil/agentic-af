import Foundation

/// Highlighted code the core returned, kept by content so a block asks once: a redraw, a re-shown message, or the same
/// code in two places reuse the reply. Concurrent asks for the same code share one request. Bounded by the text it
/// holds, least recently used dropped first. A failed request isn't kept, so the next ask tries again.
public actor CodeHighlights {
    public typealias Fetch = @Sendable (_ language: String?, _ code: String) async throws -> HighlightedCode

    private struct Key: Hashable {
        let language: String?
        let code: String
    }

    private struct Entry {
        let value: HighlightedCode
        var used: UInt64
    }

    private let fetch: Fetch
    private let budget: Int
    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: Task<HighlightedCode, Error>] = [:]
    private var held = 0
    private var tick: UInt64 = 0

    /// `budget` is the code text kept, in UTF-8 bytes.
    public init(budget: Int = 4 * 1024 * 1024, fetch: @escaping Fetch) {
        self.budget = budget
        self.fetch = fetch
    }

    /// The code highlighted: kept, or asked for once.
    public func highlight(language: String?, code: String) async throws -> HighlightedCode {
        let key = Key(language: language, code: code)
        tick += 1
        if var entry = entries[key] {
            entry.used = tick
            entries[key] = entry
            return entry.value
        }
        if let running = inFlight[key] { return try await running.value }
        let fetch = fetch
        let task = Task { try await fetch(language, code) }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        let value = try await task.value
        keep(key, value)
        return value
    }

    /// The kept value, without asking: what a view shows at once.
    public func cached(language: String?, code: String) -> HighlightedCode? {
        entries[Key(language: language, code: code)]?.value
    }

    private func keep(_ key: Key, _ value: HighlightedCode) {
        let size = key.code.utf8.count
        guard size <= budget else { return }
        tick += 1
        if entries.updateValue(Entry(value: value, used: tick), forKey: key) == nil { held += size }
        while held > budget, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
            held -= oldest.code.utf8.count
        }
    }
}
