// swift-tools-version: 6.0
import PackageDescription

// Yuki Helper — native macOS menu-bar app + native Swift engine.
//
// HelperKit     — pure, AppKit-free: WS message types/decoding, the derived
//                 HelperStatus, the state→icon mapping, the StatusItemRenderer seam.
// YukiEngineKit — the native Swift engine (Apple frameworks only, ZERO third-party
//                 deps): watches agent journals (FSEvents), ingests hooks, derives
//                 state, and serves it over LAN WebSocket + Bonjour (Network.framework
//                 / NetService / CryptoKit). The ONLY engine.
// YukiHelperApp — the LSUIElement executable: NSStatusItem, SF-Symbol renderer,
//                 the WS client, the CloudKit publisher, and engine wiring.
//
// Language mode v5 on purpose: a small menu-bar app doesn't need Swift 6 strict
// concurrency friction; the work is main-actor UI + one background receive loop.
let package = Package(
    name: "YukiHelper",
    platforms: [.macOS("13.0")],
    targets: [
        .target(name: "HelperKit", path: "Sources/HelperKit"),
        // The native Swift engine. Pure Apple frameworks, no third-party
        // SPM deps. Reuses HelperKit's wire types.
        .target(
            name: "YukiEngineKit",
            dependencies: ["HelperKit"],
            path: "Sources/YukiEngineKit"
        ),
        .executableTarget(
            name: "YukiHelperApp",
            dependencies: ["HelperKit", "YukiEngineKit"],
            path: "Sources/YukiHelperApp"
        ),
        .testTarget(
            name: "HelperKitTests",
            dependencies: ["HelperKit"],
            path: "Tests/HelperKitTests"
        ),
        .testTarget(
            name: "YukiEngineKitTests",
            dependencies: ["YukiEngineKit", "HelperKit"],
            path: "Tests/YukiEngineKitTests",
            // Golden corpus: sanitized REAL transcript lines.
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
