// swift-tools-version: 6.4
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "Folio",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.7.2"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.4.1"),
    ],
    targets: [
        .executableTarget(
            name: "Folio",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/Folio",
            resources: [
                .copy("Resources/Web"),
            ],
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
