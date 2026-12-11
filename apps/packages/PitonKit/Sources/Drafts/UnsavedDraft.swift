import Foundation

/// A prompt box's text save the host hasn't answered: the last one of its key, kept by the store and sent again with
/// its `at` after a reconnect, so the host's newer-save-wins rule settles it against other devices. Empty text deletes
/// the draft.
public struct UnsavedDraft: Codable, Sendable, Equatable {
    public let key: String
    public let target: DraftTarget
    public let text: String
    /// Unix milliseconds of when the text was typed.
    public let at: UInt64

    public init(key: String, target: DraftTarget, text: String, at: UInt64) {
        self.key = key
        self.target = target
        self.text = text
        self.at = at
    }
}
