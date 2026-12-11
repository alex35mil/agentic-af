import Foundation

#if canImport(UIKit)
    import UIKit
#endif

// Daemon-wide state and the settings the apps show and change.
// Mirrored from the daemon: see `Protocol.swift`.

/// Daemon-wide state.
public struct DaemonState: Codable, Sendable, Hashable {
    /// `<package version> (<git commit>[-dirty])` of the running daemon.
    public let version: String
    /// This host's identity: stable across restarts and kept when the host's state moves to a replacement Mac.
    public let hostID: String
    /// Keep-awake is enabled: the Mac is held awake while sessions are live (idle ones too), so the phone can reach
    /// them. `keep_awake` in the host's `config.host.toml`, toggled from the apps.
    public let keepAwake: Bool
    /// The Mac is being held awake right now (enabled and at least one live session).
    public let awake: Bool
    public let sessions: Int
    /// Host logging: this Mac's app, the daemon, and the phone-log collector.
    public let logging: HostLogging
    /// Every setting the apps show: its value, where it lives, and whether it waits for a restart.
    public let settings: [Setting]
    /// The client file's `[[keyboard.shortcuts]]` blocks as written, every device's (the last good read's when the
    /// file can't be used).
    public let keyboardShortcuts: [KeymapBlockWire]
    /// The theme this device draws with, and every theme for the selects.
    public let theme: ThemeState
    /// Why the host's configuration files can't be used right now (the settings are the last good values).
    public let settingsError: String?
    /// The credential refresh: none, waiting for its sessions, restarting them, or how the last one ended.
    public let credentialRefresh: CredentialRefresh

    enum CodingKeys: String, CodingKey {
        case version, awake, sessions, logging, settings, theme
        case hostID = "host_id"
        case keepAwake = "keep_awake"
        case keyboardShortcuts = "keyboard_shortcuts"
        case settingsError = "settings_error"
        case credentialRefresh = "credential_refresh"
    }

    public func setting(_ scope: SettingScope, _ key: String) -> Setting? {
        settings.first { $0.scope == scope && $0.key == key }
    }
}

/// Which of the host's global files a setting lives in.
public enum SettingScope: String, Codable, Sendable, Hashable {
    /// `config.host.toml` / `config.host.local.toml`: how the daemon runs and this host's preferences.
    case host
    /// `config.client.toml`: the apps' preferences, each for every device or per device section. It has no local file.
    case client
    /// The global `config.toml` / `config.local.toml`: the defaults every project inherits.
    case project

    /// The file of `placement`, as the user sees it.
    public func fileName(_ placement: SettingPlacement) -> String {
        switch (self, placement) {
        case (.host, .shared): "config.host.toml"
        case (.host, .local): "config.host.local.toml"
        case (.client, .shared), (.client, .local): "config.client.toml"
        case (.project, .shared): "config.toml"
        case (.project, .local): "config.local.toml"
        }
    }
}

/// The device a client runs on, as its hello tells the host: it decides which of the client file's device sections
/// apply.
public enum ClientDevice: String, Codable, Sendable, Hashable, CaseIterable {
    case mac
    case iphone
    case ipad

    /// The device this app runs on: the Mac app is `mac`; the iOS app tells an iPad from an iPhone by its idiom.
    @MainActor public static var current: ClientDevice {
        #if os(macOS)
            .mac
        #else
            switch UIDevice.current.userInterfaceIdiom {
            case .pad: .ipad
            // The iOS app runs on iPhone and iPad only; any other idiom it might report is a phone-sized one.
            case .phone, .mac, .tv, .carPlay, .vision, .unspecified: .iphone
            @unknown default: .iphone
            }
        #endif
    }

    /// The sections that apply to this device, broadest first.
    public var sections: [DeviceSection] {
        switch self {
        case .mac: [.default, .mac]
        case .iphone: [.default, .mobile, .iphone]
        case .ipad: [.default, .mobile, .ipad]
        }
    }
}

/// One section of a client setting's value: every device, or the devices it names. Named by device, never by OS.
public enum DeviceSection: String, Codable, Sendable, Hashable, CaseIterable {
    /// Every device.
    case `default`
    case mac
    /// iPhone and iPad.
    case mobile
    case iphone
    case ipad
}

/// Where a setting's value is set.
public enum SettingLocation: Codable, Sendable, Hashable {
    /// A host or project setting: the file of its pair that sets it; nil when neither does (the default applies).
    case file(placement: SettingPlacement?)
    /// A client setting: every section the client file sets, and the one in effect on this device (nil: none applies,
    /// the default does).
    case devices(sections: [DeviceSection: JSON], section: DeviceSection?)

    enum CodingKeys: String, CodingKey { case kind, placement, sections, section }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "file": self = .file(placement: try c.decodeIfPresent(SettingPlacement.self, forKey: .placement))
        case "devices":
            let raw = try c.decode([String: JSON].self, forKey: .sections)
            var sections: [DeviceSection: JSON] = [:]
            for (name, value) in raw {
                guard let section = DeviceSection(rawValue: name) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .sections, in: c, debugDescription: "unknown device section \(name)")
                }
                sections[section] = value
            }
            self = .devices(sections: sections, section: try c.decodeIfPresent(DeviceSection.self, forKey: .section))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown setting location \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .file(let placement):
            try c.encode("file", forKey: .kind)
            try c.encode(placement, forKey: .placement)
        case .devices(let sections, let section):
            try c.encode("devices", forKey: .kind)
            try c.encode(
                Dictionary(uniqueKeysWithValues: sections.map { ($0.key.rawValue, $0.value) }), forKey: .sections)
            try c.encode(section, forKey: .section)
        }
    }
}

/// A settings change the host refused: the key and the host's reason.
public struct SettingsProblem: Sendable, Hashable {
    public let key: String
    public let message: String
}

/// Where a settings change goes: a file of a host or project setting's pair, or a client setting's device section.
public enum SettingTarget: Sendable, Hashable {
    /// `local`: move it to the `.local` file (`true`) or the shared one (`false`); nil keeps it where it is.
    case file(local: Bool?)
    /// Set (or, with `null`, remove) this section; the host also removes this device's narrower sections, so the chosen
    /// one is in effect here.
    case section(DeviceSection)
}

/// One setting of the host: a key of one of its global files.
public struct Setting: Codable, Sendable, Hashable, Identifiable {
    /// The key as written in its file (`stop.kill_after` is `[stop] kill_after`).
    public let key: String
    public let scope: SettingScope
    /// The value in effect: the file's (for a client setting, on this device), else the default.
    public let value: JSON
    /// Where the value is set.
    public let location: SettingLocation
    public let valueType: SettingValueType
    public let applies: SettingApplies
    /// Whether the apps may change it.
    public let editable: Bool
    /// Something the user should fix, shown with the setting: an integration enabled but not installed.
    public let warning: String?

    public var id: String { "\(scope.rawValue).\(key)" }

    enum CodingKeys: String, CodingKey {
        case key, scope, value, location, applies, editable, warning
        case valueType = "value_type"
    }

    /// The file of its pair a host or project setting is in; nil for a client setting, or when no file sets it.
    public var placement: SettingPlacement? {
        switch location {
        case .file(let placement): placement
        case .devices: nil
        }
    }
}

/// Which file of a scope's pair sets a key: the shared one (every host through dotfiles) or the `.local` one (this
/// host).
public enum SettingPlacement: String, Codable, Sendable {
    case shared
    case local
}

public enum SettingValueType: Codable, Sendable, Hashable {
    case bool
    case text
    case textList
    case integer
    /// A length of time as text (`"10s"`); `"never"` too when `never`.
    case duration(never: Bool)
    case choice(options: [String])
    /// Several of the listed options.
    case choiceList(options: [String])
    /// A table of keys (paths, hosts, names) to one of the listed values: one row per entry.
    case map(values: [String])
    /// The session's widgets: a list of the listed names, each once, each its name or a table with its `name` and
    /// options. Settings > Appearance edits it with its own control.
    case sessionWidgets(names: [String])

    enum CodingKeys: String, CodingKey { case kind, options, values, never, names }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "bool": self = .bool
        case "text": self = .text
        case "text_list": self = .textList
        case "integer": self = .integer
        case "duration": self = .duration(never: try c.decode(Bool.self, forKey: .never))
        case "choice": self = .choice(options: try c.decode([String].self, forKey: .options))
        case "choice_list": self = .choiceList(options: try c.decode([String].self, forKey: .options))
        case "map": self = .map(values: try c.decode([String].self, forKey: .values))
        case "session_widgets": self = .sessionWidgets(names: try c.decode([String].self, forKey: .names))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown setting value type \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bool: try c.encode("bool", forKey: .kind)
        case .text: try c.encode("text", forKey: .kind)
        case .textList: try c.encode("text_list", forKey: .kind)
        case .integer: try c.encode("integer", forKey: .kind)
        case .duration(let never):
            try c.encode("duration", forKey: .kind)
            try c.encode(never, forKey: .never)
        case .choice(let options):
            try c.encode("choice", forKey: .kind)
            try c.encode(options, forKey: .options)
        case .choiceList(let options):
            try c.encode("choice_list", forKey: .kind)
            try c.encode(options, forKey: .options)
        case .map(let values):
            try c.encode("map", forKey: .kind)
            try c.encode(values, forKey: .values)
        case .sessionWidgets(let names):
            try c.encode("session_widgets", forKey: .kind)
            try c.encode(names, forKey: .names)
        }
    }
}

/// When a change takes effect.
public enum SettingApplies: Codable, Sendable, Hashable {
    /// At once, or for the next session.
    case live
    /// When the daemon restarts; `pending` when it changed since the daemon started.
    case restart(pending: Bool)

    enum CodingKeys: String, CodingKey { case kind, pending }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "live": self = .live
        case "restart": self = .restart(pending: try c.decode(Bool.self, forKey: .pending))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown setting applies \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .live: try c.encode("live", forKey: .kind)
        case .restart(let pending):
            try c.encode("restart", forKey: .kind)
            try c.encode(pending, forKey: .pending)
        }
    }
}
