// swift-tools-version: 6.4
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "Folio",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(
            name: "Folio",
            path: "Sources/Folio",
            swiftSettings: swiftSettings
        ),
        // Ends a stuck or orphaned test process; see TestWatchdog.c.
        .target(
            name: "TestWatchdog",
            path: "Tests/TestWatchdog"
        ),
        .testTarget(
            name: "FolioTests",
            dependencies: ["Folio", "TestWatchdog"],
            path: "Tests/FolioTests",
            swiftSettings: swiftSettings
        )
    ]
)
