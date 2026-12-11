import Foundation

/// An image added to a prompt box that the host hasn't confirmed: kept on the device (its data in its own file,
/// `UnsentStorage`) and uploaded in order, under `id`, which becomes its id on the host.
public struct UnsentImage: Codable, Sendable, Equatable, Identifiable {
    /// This device's id for it, made when it was attached; the host names the image by it (`draft.attach`'s `image`).
    public let id: String
    /// The box's draft key.
    public let draft: String
    public let target: DraftTarget
    public let mimeType: String
    /// Unix milliseconds of when it was attached.
    public let at: UInt64
    /// Whether the attach may have reached the host: set before the request is written, and kept, so a removal knows
    /// to tell the host (`UnsentWork.remove`).
    public internal(set) var sent: Bool

    public init(id: String, draft: String, target: DraftTarget, mimeType: String, at: UInt64, sent: Bool = false) {
        self.id = id
        self.draft = draft
        self.target = target
        self.mimeType = mimeType
        self.at = at
        self.sent = sent
    }
}

/// One thing the user made that the host hasn't confirmed.
public enum UnsentEntry: Codable, Sendable, Equatable {
    /// A message (the outbox).
    case message(Store.Outgoing)
    /// An image added to a box.
    case attach(UnsentImage)
    /// An image the host had, removed from a box.
    case detach(draft: String, image: String)
    /// A box's text save: the last one of its key.
    case text(UnsavedDraft)

    /// Whether it's kept on the device as soon as it's made. Messages and images are rare and costly to lose; a text
    /// save happens after every pause in typing, and the host has the text a moment later, so it's kept only when the
    /// connection isn't known to be live (`UnsentWork.Persisted`).
    var keptAtOnce: Bool {
        switch self {
        case .message, .attach, .detach: true
        case .text: false
        }
    }
}

/// What a store hasn't got to the host yet, in the order the user made it: delivered oldest first, one at a time, so
/// the host gets a box's images before the message that sends them, and a message before the text typed after it.
/// The rules are pure functions here; `Store` delivers and `UnsentStorage` keeps it. See "Client storage" in
/// docs/design.md.
public struct UnsentWork: Codable, Sendable, Equatable {
    public private(set) var entries: [UnsentEntry]

    public init(entries: [UnsentEntry] = []) {
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// The outbox: the messages, oldest first.
    public var messages: [Store.Outgoing] {
        entries.compactMap { entry in
            switch entry {
            case .message(let message): message
            case .attach, .detach, .text: nil
            }
        }
    }

    /// How many images wait for upload, across every box.
    public var imageCount: Int {
        entries.reduce(0) { count, entry in
            switch entry {
            case .attach: count + 1
            case .message, .detach, .text: count
            }
        }
    }

    /// The images waiting for `draft`, in the order they were attached.
    public func images(of draft: String) -> [UnsentImage] {
        entries.compactMap { entry in
            switch entry {
            case .attach(let image) where image.draft == draft: image
            case .attach, .message, .detach, .text: nil
            }
        }
    }

    /// The text saves waiting.
    var texts: [UnsavedDraft] {
        entries.compactMap { entry in
            switch entry {
            case .text(let draft): draft
            case .message, .attach, .detach: nil
            }
        }
    }

    // MARK: Rules

    /// A message for its session: the session's earlier text saves go (sending ends the draft, on the host and here).
    mutating func send(_ message: Store.Outgoing, at: UInt64) {
        entries.removeAll { entry in
            switch entry {
            case .text(let draft): draft.target == .session(message.session) && draft.at <= at
            case .message, .attach, .detach: false
            }
        }
        entries.append(.message(message))
    }

    /// A box's text save replaces the key's earlier one and goes to the end, after what was made before it; an older
    /// one than the kept is ignored.
    mutating func save(_ draft: UnsavedDraft) {
        if let kept = texts.first(where: { $0.key == draft.key }), kept.at > draft.at { return }
        entries.removeAll { entry in
            switch entry {
            case .text(let kept): kept.key == draft.key
            case .message, .attach, .detach: false
            }
        }
        entries.append(.text(draft))
    }

    mutating func attach(_ image: UnsentImage) {
        entries.append(.attach(image))
    }

    /// What removing an image from a box needs from the host.
    enum Removal: Equatable {
        /// It never left the device: dropped, nothing to send.
        case local
        /// The host may have it (its attach went out, or it was attached before): a `detach` is queued.
        case queued
    }

    /// Removes image `image` from `draft`'s box. One whose attach was never written is dropped here; one whose attach
    /// may have reached the host, or one the host had, becomes a `detach`, which the host settles either way.
    mutating func remove(image: String, from draft: String) -> Removal {
        if let index = entries.firstIndex(where: { entry in
            switch entry {
            case .attach(let kept): kept.draft == draft && kept.id == image
            case .message, .detach, .text: false
            }
        }) {
            guard case .attach(let kept) = entries[index] else { return .local }
            entries.remove(at: index)
            guard kept.sent else { return .local }
        }
        entries.append(.detach(draft: draft, image: image))
        return .queued
    }

    /// The image's attach may go out now: recorded before it's written.
    mutating func markSent(image: String, of draft: String) {
        for index in entries.indices {
            if case .attach(var kept) = entries[index], kept.draft == draft, kept.id == image {
                kept.sent = true
                entries[index] = .attach(kept)
            }
        }
    }

    /// The host answered `entry` (took it, or refused it): it's done here. A text save is done only while it's the one
    /// kept: a newer save of its key made meanwhile stays.
    mutating func answered(_ entry: UnsentEntry) {
        entries.removeAll { kept in
            switch (kept, entry) {
            case (.message(let a), .message(let b)): a.id == b.id
            case (.attach(let a), .attach(let b)): a.draft == b.draft && a.id == b.id
            case (.detach(let a, let ai), .detach(let b, let bi)): a == b && ai == bi
            case (.text(let a), .text(let b)): a.key == b.key && a.at <= b.at
            case (.message, _), (.attach, _), (.detach, _), (.text, _): false
            }
        }
    }

    /// Takes message `id` back: removed and returned when the host can't have it (`Outgoing.withdrawable`); nil, and
    /// kept, when a send of it may have reached pi, or it's gone.
    mutating func withdraw(message id: String) -> Store.Outgoing? {
        guard
            let index = entries.firstIndex(where: { entry in
                switch entry {
                case .message(let message): message.id == id
                case .attach, .detach, .text: false
                }
            }), case .message(let message) = entries[index], message.withdrawable
        else { return nil }
        entries.remove(at: index)
        return message
    }

    /// Changes a message (its state).
    mutating func update(message id: String, _ change: (inout Store.Outgoing) -> Void) {
        for index in entries.indices {
            if case .message(var message) = entries[index], message.id == id {
                change(&message)
                entries[index] = .message(message)
            }
        }
    }

    /// Whether `draft`'s save must wait its turn: a message to its session made before it is still on its way. Sending
    /// ends the session's draft on the host, so text typed after the message has to reach the host after it. Any other
    /// save goes at once.
    func waitsForMessage(_ draft: UnsavedDraft) -> Bool {
        guard case .session(let session) = draft.target else { return false }
        for entry in entries {
            switch entry {
            case .text(let kept) where kept.key == draft.key: return false
            case .message(let message) where message.session == session:
                switch message.state {
                case .sending: return true
                case .failed: continue
                }
            case .message, .attach, .detach, .text: continue
            }
        }
        return false
    }

    /// The next entry to deliver: the oldest, skipping messages that failed (they wait for Retry or Delete).
    var next: UnsentEntry? {
        entries.first { entry in
            switch entry {
            case .message(let message):
                switch message.state {
                case .sending: true
                case .failed: false
                }
            case .attach, .detach, .text: true
            }
        }
    }

    /// Work loaded from the device goes ahead of what was made since: it was made first. A text save loaded for a key
    /// that was saved again since is older, and goes.
    mutating func prepend(_ loaded: UnsentWork) {
        let savedSince = Set(texts.map(\.key))
        let kept = loaded.entries.filter { entry in
            switch entry {
            case .text(let draft): !savedSince.contains(draft.key)
            case .message, .attach, .detach: true
            }
        }
        entries = kept + entries
    }

    // MARK: Kept on the device

    /// What's written to the device: every entry kept at once, and the text saves only when `withText` (the connection
    /// isn't known to be live, or the app is leaving the foreground).
    func persisted(withText: Bool) -> UnsentWork {
        UnsentWork(entries: entries.filter { withText || $0.keptAtOnce })
    }
}
