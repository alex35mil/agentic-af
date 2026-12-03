import Foundation

// The `view` protocol, mirrored from the daemon (cli/src/apps/protocol.rs, cli/src/session/view.rs; spec in docs/design.md,
// "Session view" and "The `view` protocol"). Kept in sync by fixtures the daemon's tests write
// (Tests/Fixtures) and PitonKitTests decode. Its types are split by area, one file each in this folder.

public typealias SessionKey = UInt64
public typealias ItemID = UInt64
