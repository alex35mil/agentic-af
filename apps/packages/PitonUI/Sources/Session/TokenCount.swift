/// A token count as the session's views show it: 1900000 → "1.9M", 412000 → "412k". The Context widget and the
/// Compacted block read counts the same way.
enum TokenCount {
    static func text(_ n: UInt64) -> String {
        switch n {
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000).replacingOccurrences(of: ".0M", with: "M")
        case 1_000...: "\(n / 1_000)k"
        default: "\(n)"
        }
    }
}
