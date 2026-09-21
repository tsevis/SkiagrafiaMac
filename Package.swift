// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SkiagrafiaMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SkiagrafiaMac", targets: ["SkiagrafiaMac"]),
    ],
    targets: [
        .executableTarget(
            name: "SkiagrafiaMac",
            path: "Sources/SkiagrafiaMac",
            // Loaded by URL rather than by asset name: an asset catalogue in a
            // SwiftPM target returns an empty Image with no error, which is a
            // blank splash that every layout assertion still passes.
            resources: [.copy("Resources")]
        ),
        .testTarget(
            name: "SkiagrafiaMacTests",
            dependencies: ["SkiagrafiaMac"],
            path: "Tests/SkiagrafiaMacTests"
        ),
    ]
)
