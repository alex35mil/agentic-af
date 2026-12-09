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
            dependencies: ["PitonKit", "PitonBenchFixture"],
            path: "packages/PitonKit/Tests",
            // Protocol fixtures written by the daemon's tests (`fixtures` in cli/src/session/view.rs).
            resources: [.copy("Fixtures")]
        ),
        // SwiftUI views shared by the iOS and macOS apps.
        .target(
            name: "PitonUI",
            dependencies: ["PitonKit"],
            path: "packages/PitonUI/Sources",
            // The agent's robot icon's Apache 2.0 notice (Material Design Icons), shipped with it.
            resources: [.copy("Components/Robot-LICENSE.md")]
        ),
        // The conversation bench (`mise run apps:bench`, docs/development.md): never part of an app.
        // The fixed long conversation it serves, also applied by PitonKit's performance tests.
        .target(
            name: "PitonBenchFixture",
            dependencies: ["PitonKit"],
            path: "packages/PitonBench/Fixture"
        ),
        // The app's window on that conversation, measured through each phase (macOS only).
        .executableTarget(
            name: "piton-bench",
            dependencies: ["PitonKit", "PitonUI", "PitonBenchFixture"],
            path: "packages/PitonBench/Bench"
        ),
    ],
    swiftLanguageModes: [.v6]
)
