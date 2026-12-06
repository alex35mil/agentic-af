import Foundation

/// A session's draft as the host has it, for its prompt box to follow: its key (the box that made it) and its text.
public struct HostDraft: Sendable, Equatable {
    public let key: String
    public let text: String

    public init(key: String, text: String) {
        self.key = key
        self.text = text
    }
}

/// One prompt box's draft as the app keeps it while the user types: the text is saved to the host after a pause, so
/// every client shows it, under the box's draft key. A draft exists on the host only while it has text; the host
/// decides that (an empty save deletes it).
///
/// The state is one value: `synced` (the box shows the host's copy), `edited` (typed here since the last save), or
/// `saving` (a save in flight). Text typed in the box wins over the host's copy until it's saved: the box follows the
/// host's copy (another device's text, the draft sent or deleted elsewhere) only while it's `synced`. Text typed while a
/// save is in flight is saved once the reply comes, so the first save racing the next keystrokes never makes two drafts
/// or loses a letter; emptying the box before the first reply deletes the draft after it.
@MainActor
@Observable
public final class PromptDraft {
    public enum State: Sendable, Equatable {
        /// The box shows the host's copy; `onHost` is false when the host has no draft for it (the box is empty).
        case synced(onHost: Bool)
        /// Typed here since the last save: the host's copy doesn't replace it, `commit` saves it.
        case edited(onHost: Bool)
        /// A save in flight; `again` when `commit` was called meanwhile, so text typed since is saved once it returns.
        case saving(onHost: Bool, again: Bool)
    }

    /// The draft's key: the box's own id, or the host's for a draft it already has. A session has one draft on the host:
    /// when another device's box made it under its own key, this box takes that key (`follow`), so its saves and images
    /// go to the same draft instead of replacing it.
    public private(set) var key: String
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
        self.state = .synced(onHost: existing != nil)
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

    /// Whether the host has a draft under this key, as far as the box knows.
    private var onHost: Bool {
        switch state {
        case .synced(let onHost), .edited(let onHost), .saving(let onHost, _): onHost
        }
    }

    /// The user typed: the box shows `text` now; `commit` saves it (after a pause, or right away). The text the box
    /// already shows isn't an edit.
    public func edit(_ text: String) {
        guard text != self.text else { return }
        self.text = text
        replaced = false
        switch state {
        case .synced(let onHost): state = .edited(onHost: onHost)
        case .edited, .saving: break
        }
    }

    /// Saves the text typed since the last save, or asks the save in flight to save it once it returns.
    public func commit() async {
        var onHost: Bool
        switch state {
        case .synced:
            // The host has what the box shows.
            return
        case .saving(let onHost, _):
            state = .saving(onHost: onHost, again: true)
            return
        case .edited(let known):
            onHost = known
        }
        while true {
            if !onHost && text.isEmpty {
                // Nothing on the host, nothing typed: nothing to save.
                state = .synced(onHost: false)
                return
            }
            let sending = text
            state = .saving(onHost: onHost, again: false)
            let at = now()
            let kept: Draft?
            do {
                kept = try await save(key, target, sending, at)
            } catch {
                self.error = String(describing: error)
                // The text stays typed: the next commit saves it.
                state = .edited(onHost: onHost)
                return
            }
            error = nil
            onHost = kept != nil
            // Another device's newer text won: show it, and drop what was typed meanwhile here.
            if let kept, kept.updatedAt > at {
                text = kept.text
                replaced = true
                state = .synced(onHost: true)
                return
            }
            let again: Bool
            switch state {
            case .saving(_, let asked): again = asked
            case .synced, .edited: again = false
            }
            if text == sending {
                state = .synced(onHost: onHost)
                return
            }
            // Typed while it was saving: saved now when asked, otherwise by the commit still to come.
            guard again else {
                state = .edited(onHost: onHost)
                return
            }
        }
    }

    /// The host's draft for a session changed (another device saved, or the draft was sent or deleted): the box takes its
    /// key, then follows its text.
    ///
    /// A session has one draft, under whichever box made it: a box opened before another device's box made it has
    /// its own key, and saving or attaching under that key replaced the other device's draft (its text and images
    /// gone, the other device's thumbnails asking for images no longer there). Unless a save is in flight (its reply
    /// decides), the box joins the host's draft, keeping text typed here to save into it.
    public func follow(session host: HostDraft?) {
        if let host, host.key != key {
            switch state {
            case .saving: return
            case .synced, .edited: key = host.key
            }
        }
        follow(host?.text)
    }

    /// The host's copy changed (another device saved, or the draft was sent or deleted): the box shows it unless text
    /// was typed here since the last save. A box whose typed text the host's copy matches shows the host's copy again.
    public func follow(_ hostText: String?) {
        switch state {
        case .saving:
            // The reply decides.
            return
        case .synced:
            let shown = hostText ?? ""
            if shown != text { text = shown }
            state = .synced(onHost: hostText != nil)
        case .edited:
            // The typed text stays; whether the host has the draft is all that's taken (a save whose reply was lost).
            guard (hostText ?? "") == text else {
                state = .edited(onHost: hostText != nil)
                return
            }
            // The host has the text: a failed save's error is over.
            error = nil
            state = .synced(onHost: hostText != nil)
        }
    }

    /// The draft exists on the host now, made by another change than a text save (an image attached): a retarget is
    /// sent from now on, and the text saves into it.
    public func created() {
        switch state {
        case .synced: state = .synced(onHost: true)
        case .edited: state = .edited(onHost: true)
        case .saving(_, let again): state = .saving(onHost: true, again: again)
        }
    }

    /// Changes what a new session's draft is for; `send` tells the host when a draft exists there.
    public func retarget(_ target: DraftTarget, send: (String, DraftTarget) async -> Bool) async {
        self.target = target
        if onHost {
            _ = await send(key, target)
        }
    }
}
