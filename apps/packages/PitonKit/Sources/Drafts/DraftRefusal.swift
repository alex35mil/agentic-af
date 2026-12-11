import Foundation

/// Why the host refused a change to a prompt box's draft (its text or an image): a draft too large, an image type or
/// limit, a session that's gone. The only failure a box shows: one lost with the connection isn't a refusal (the store
/// sends it again, and the connection's state says what happened).
public struct DraftRefusal: Sendable, Equatable, CustomStringConvertible {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    /// The refusal `error` stands for.
    init(_ error: any Error) {
        message = String(describing: error)
    }

    public var description: String { message }
}
