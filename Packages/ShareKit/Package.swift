// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ShareKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ShareKit", targets: ["ShareKit"]),
    ],
    targets: [
        .target(
            name: "ShareKit"
        ),
        .testTarget(
            name: "ShareKitTests",
            dependencies: ["ShareKit"]
        ),
    ]
)
