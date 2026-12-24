// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CapsoTestSupport",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CapsoTestSupport", targets: ["CapsoTestSupport"]),
    ],
    targets: [
        .target(
            name: "CapsoTestSupport",
            dependencies: []
        ),
        .testTarget(
            name: "CapsoTestSupportTests",
            dependencies: ["CapsoTestSupport"]
        ),
    ]
)
