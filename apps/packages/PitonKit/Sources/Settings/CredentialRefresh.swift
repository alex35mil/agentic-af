import Foundation

// Refreshing credentials behind fnox's proxy (cli/src/daemon/credentials.rs): the secrets the live sessions use, the
// refresh's reply, and the daemon's refresh as `daemon.state` carries it. The daemon decides everything; the apps choose
// secrets, confirm, and show the wait. Each tagged type encodes as it decodes, so `DaemonState` round-trips.

/// Which secrets a refresh is for.
public enum CredentialSecrets: Sendable, Hashable {
    /// Every secret: the whole cache, and every session behind the proxy.
    case all
    case named([String])

    var json: JSON {
        switch self {
        case .all: .object(["kind": .string("all")])
        case .named(let names): .object(["kind": .string("named"), "names": .array(names.map { .string($0) })])
        }
    }
}

extension CredentialSecrets: Codable {
    private enum Keys: String, CodingKey { case kind, names }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "all": self = .all
        case "named": self = .named(try c.decode([String].self, forKey: .names))
        case let kind:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown secrets \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .all: try c.encode("all", forKey: .kind)
        case .named(let names):
            try c.encode("named", forKey: .kind)
            try c.encode(names, forKey: .names)
        }
    }
}

/// A live session behind the proxy, as a refresh names it.
public struct CredentialSession: Codable, Sendable, Hashable, Identifiable {
    public let session: SessionKey
    public let title: String?
    public let status: SessionStatus
    public var id: SessionKey { session }

    public init(session: SessionKey, title: String?, status: SessionStatus) {
        self.session = session
        self.title = title
        self.status = status
    }
}

/// One secret the live sessions' proxies use, and the sessions that use it.
public struct CredentialInUse: Decodable, Sendable, Hashable, Identifiable {
    public let secret: String
    public let sessions: [SessionKey]
    public var id: String { secret }

    public init(secret: String, sessions: [SessionKey]) {
        self.secret = secret
        self.sessions = sessions
    }
}

/// `credentials.list`.
public enum CredentialListing: Sendable, Hashable {
    /// No live session runs behind fnox's proxy.
    case fnoxOff
    case ready(secrets: [CredentialInUse], sessions: [CredentialSession])
}

extension CredentialListing: Decodable {
    private enum Keys: String, CodingKey { case state, secrets, sessions }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "fnox_off": self = .fnoxOff
        case "ready":
            self = .ready(
                secrets: try c.decode([CredentialInUse].self, forKey: .secrets),
                sessions: try c.decode([CredentialSession].self, forKey: .sessions))
        case let state:
            throw DecodingError.dataCorruptedError(forKey: .state, in: c, debugDescription: "unknown listing \(state)")
        }
    }
}

/// How a refresh's restarts went.
public struct CredentialOutcome: Codable, Sendable, Hashable {
    public let restarted: [SessionKey]
    public let failed: [Failed]

    public init(restarted: [SessionKey], failed: [Failed]) {
        self.restarted = restarted
        self.failed = failed
    }

    public struct Failed: Codable, Sendable, Hashable {
        public let session: SessionKey
        public let message: String

        public init(session: SessionKey, message: String) {
            self.session = session
            self.message = message
        }
    }
}

/// `credentials.refresh`.
public enum CredentialReply: Sendable, Hashable {
    /// Some sessions are busy and the request didn't say to wait: nothing changed. Ask, then send with `wait`.
    case busy([CredentialSession])
    /// The refresh waits for these sessions; `daemon.state` shows it.
    case waiting([CredentialSession])
    case done(CredentialOutcome)
}

extension CredentialReply: Decodable {
    private enum Keys: String, CodingKey { case state, sessions }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "busy": self = .busy(try c.decode([CredentialSession].self, forKey: .sessions))
        case "waiting": self = .waiting(try c.decode([CredentialSession].self, forKey: .sessions))
        case "done": self = .done(try CredentialOutcome(from: decoder))
        case let state:
            throw DecodingError.dataCorruptedError(forKey: .state, in: c, debugDescription: "unknown reply \(state)")
        }
    }
}

/// The daemon's refresh, as `daemon.state` carries it.
public enum CredentialRefresh: Sendable, Hashable {
    case none
    /// Waiting for these sessions to be idle at once.
    case waiting(secrets: CredentialSecrets, sessions: [CredentialSession])
    case restarting
    /// How the last refresh that waited ended: shown until the next one starts.
    case ended(CredentialOutcome)
    case canceled
}

extension CredentialRefresh: Codable {
    private enum Keys: String, CodingKey { case state, secrets, sessions }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "none": self = .none
        case "waiting":
            self = .waiting(
                secrets: try c.decode(CredentialSecrets.self, forKey: .secrets),
                sessions: try c.decode([CredentialSession].self, forKey: .sessions))
        case "restarting": self = .restarting
        case "ended": self = .ended(try CredentialOutcome(from: decoder))
        case "canceled": self = .canceled
        case let state:
            throw DecodingError.dataCorruptedError(forKey: .state, in: c, debugDescription: "unknown refresh \(state)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .none: try c.encode("none", forKey: .state)
        case .waiting(let secrets, let sessions):
            try c.encode("waiting", forKey: .state)
            try c.encode(secrets, forKey: .secrets)
            try c.encode(sessions, forKey: .sessions)
        case .restarting: try c.encode("restarting", forKey: .state)
        case .ended(let outcome):
            try c.encode("ended", forKey: .state)
            try outcome.encode(to: encoder)
        case .canceled: try c.encode("canceled", forKey: .state)
        }
    }
}
