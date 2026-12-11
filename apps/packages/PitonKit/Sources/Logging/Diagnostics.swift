import Foundation

/// Connection diagnostics use notice level so Release builds retain them in the unified log, subject to OS retention.
/// Never pass protocol payloads or arbitrary error descriptions here: they can contain messages or credentials.
struct Diagnostics: Sendable {
    static let subsystem = "com.alex35mil.piton"
    let id: String

    init(id: String = UUID().uuidString) {
        self.id = id
    }

    func record(_ event: String, detail: AppLogging.Detail = .debug) {
        AppLogging.shared.record("[\(id)] \(event)", detail: detail)
    }

    /// Preserve useful networking error codes, including the underlying POSIX error, without logging userInfo,
    /// localized descriptions, URLs, or daemon-provided text.
    static func failure(_ error: any Error) -> String {
        if let request = error as? Connection.RequestError {
            switch request {
            case .refused: return "daemon_refused"
            case .notSent: return "not_sent"
            case .unconfirmed: return "unconfirmed"
            case .badReply: return "bad_reply"
            }
        }
        if let websocket = error as? WebSocketTransport.WebSocketError {
            switch websocket {
            case .refused: return "websocket_open_failed"
            case .closed: return "websocket_closed"
            }
        }
        var current = error as NSError
        var codes: [String] = []
        for _ in 0..<3 {
            codes.append("\(current.domain):\(current.code)")
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = underlying
        }
        return codes.joined(separator: " <- ")
    }

    /// Why a line didn't decode, without its content: the line's `type`, the error's kind, and the path to the field
    /// that failed (`type=snapshot missing items[12].actions`). Array positions show as `[n]`; a name shows only when it
    /// looks like a protocol field, so a dictionary key the daemon sent (a path, a message's text) reads as `?`.
    static func decoding(_ error: any Error, line: Data) -> String {
        let type =
            ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["type"] as? String
        let head = "type=\(type.map(field) ?? "?")"
        guard let error = error as? DecodingError else { return "\(head) \(failure(error))" }
        let kind: String
        let path: [any CodingKey]
        switch error {
        case .typeMismatch(_, let context): (kind, path) = ("type_mismatch", context.codingPath)
        case .valueNotFound(_, let context): (kind, path) = ("null", context.codingPath)
        case .keyNotFound(let key, let context): (kind, path) = ("missing", context.codingPath + [key])
        case .dataCorrupted(let context): (kind, path) = ("invalid", context.codingPath)
        // Foundation's enum, not Piton's: a case a later SDK adds still logs.
        @unknown default: return "\(head) decoding_error"
        }
        if path.isEmpty { return "\(head) \(kind)" }
        let location = path.reduce(into: "") { text, key in
            if let index = key.intValue {
                text += "[\(index)]"
            } else {
                text += (text.isEmpty ? "" : ".") + field(key.stringValue)
            }
        }
        return "\(head) \(kind) \(location)"
    }

    /// A protocol field's name as is; anything else (daemon-provided text) as `?`.
    private static func field(_ name: String) -> String {
        name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]{0,39}/) != nil ? name : "?"
    }
}
