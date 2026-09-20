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
            path: "Sources/SkiagrafiaMac"
        ),
        .testTarget(
            name: "SkiagrafiaMacTests",
            dependencies: ["SkiagrafiaMac"],
            path: "Tests/SkiagrafiaMacTests"
        ),
    ]
)
