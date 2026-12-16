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
        .testTarget(
            name: "FolioTests",
            dependencies: ["Folio"],
            path: "Tests/FolioTests",
            swiftSettings: swiftSettings
        )
    ]
)
