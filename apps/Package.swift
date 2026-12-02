// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Piton",
    platforms: [
        .macOS("27.0"),
        .iOS("27.0"),
    ],
    products: [
        .library(name: "PitonKit", targets: ["PitonKit"]),
        .library(name: "PitonUI", targets: ["PitonUI"]),
    ],
    targets: [
        // Protocol types, daemon connection, session store. No UI frameworks.
        .target(
            name: "PitonKit",
            path: "packages/PitonKit/Sources",
            // The built-in theme as the daemon resolves it, written by the daemon's tests (`fixtures`).
            resources: [.copy("Resources/built-in-theme.json")]
        ),
        .testTarget(
            name: "PitonKitTests",
            dependencies: ["PitonKit"],
            path: "packages/PitonKit/Tests",
            // Protocol fixtures written by the daemon's tests (`fixtures` in cli/src/session/view.rs).
            resources: [.copy("Fixtures")]
        ),
        // SwiftUI views shared by the iOS and macOS apps.
        .target(
            name: "PitonUI",
            dependencies: ["PitonKit"],
            path: "packages/PitonUI/Sources"
        ),
    ],
    swiftLanguageModes: [.v6]
)
