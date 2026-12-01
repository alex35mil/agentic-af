import Foundation

/// One prompt box's draft as the app keeps it while the user types: the text is saved to the host after a pause, so
/// every client shows it, under the box's draft key. A draft exists on the host only while it has text; the host
/// decides that (an empty save deletes it).
///
/// The state is one value: `unsaved` (nothing on the host yet), `saving` (a save in flight, with any text typed
/// meanwhile pending), or `saved`. Text typed while a save is in flight is merged into one save once the reply comes,
/// so the first save racing the next keystrokes never makes two drafts or loses a letter; emptying the box before the
/// first reply deletes the draft after it.
@MainActor
@Observable
public final class PromptDraft {
    public enum State: Sendable, Equatable {
        case unsaved
        /// A save in flight; `pending` is text typed after it, sent once it returns.
        case saving(pending: String?)
        case saved
    }

    /// The draft's key: the box's own id, or the host's for a draft it already has.
    public let key: String
    /// What the draft is for. A new session's choices change it (`retarget`).
    public private(set) var target: DraftTarget
    /// The text in the box.
    public private(set) var text: String
    public private(set) var state: State
    /// The last failure, to show.
    public private(set) var error: String?
    /// The text was replaced by a newer save from another device: the box shows it.
    public private(set) var replaced = false

    private let save: @MainActor (String, DraftTarget, String, UInt64) async throws -> Draft?
    private let now: @MainActor () -> UInt64

    /// A box for `target` under `key`, showing `existing` (the host's draft text) when the host has it.
    public init(
        target: DraftTarget, key: String = UUID().uuidString, existing: String? = nil,
        save: @escaping @MainActor (String, DraftTarget, String, UInt64) async throws -> Draft?,
        now: @escaping @MainActor () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.target = target
        self.key = key
        self.text = existing ?? ""
        self.state = existing == nil ? .unsaved : .saved
        self.save = save
        self.now = now
    }

    /// A box that saves through `store`.
    public convenience init(store: Store, target: DraftTarget, key: String = UUID().uuidString, existing: String? = nil)
    {
        self.init(
            target: target, key: key, existing: existing,
            save: { key, target, text, at in try await store.saveDraft(key: key, target: target, text: text, at: at) })
    }

    /// The user typed: the box shows `text` now; `commit` saves it (after a pause, or right away).
    public func edit(_ text: String) {
        self.text = text
        replaced = false
    }

    /// Saves the current text, or merges it into the save in flight.
    public func commit() async {
        switch state {
        case .saving:
            state = .saving(pending: text)
            return
        case .unsaved where text.isEmpty:
            // Nothing on the host, nothing typed: nothing to save.
            return
        case .unsaved, .saved:
            break
        }
        var sending = text
        while true {
            state = .saving(pending: nil)
            let at = now()
            do {
                let kept = try await save(key, target, sending, at)
                error = nil
                // Another device's newer text won: show it, and drop what was typed meanwhile here.
                if let kept, kept.updatedAt > at {
                    text = kept.text
                    replaced = true
                    state = .saved
                    return
                }
                if case .saving(let pending?) = state, pending != sending {
                    sending = pending
                    continue
                }
                state = (kept == nil) ? .unsaved : .saved
                return
            } catch {
                self.error = String(describing: error)
                state = .unsaved
                return
            }
        }
    }

    /// The host's copy changed (another device saved, or the draft was sent or deleted): the box follows it unless the
    /// user is typing here.
    public func follow(_ hostText: String?) {
        switch state {
        case .saving: return
        case .unsaved, .saved: break
        }
        switch hostText {
        case let text? where text != self.text:
            self.text = text
            state = .saved
        case .some: break
        case nil:
            if case .saved = state {
                text = ""
                state = .unsaved
            }
        }
    }

    /// Changes what a new session's draft is for; `send` tells the host when a draft exists there.
    public func retarget(_ target: DraftTarget, send: (String, DraftTarget) async -> Bool) async {
        self.target = target
        if case .saved = state {
            _ = await send(key, target)
        }
    }
}
