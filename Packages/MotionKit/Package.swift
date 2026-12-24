// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MotionKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MotionKit", targets: ["MotionKit"]),
    ],
    dependencies: [
        .package(path: "../EditorKit"),
        .package(path: "../CapsoTestSupport"),
    ],
    targets: [
        .target(
            name: "MotionKit",
            dependencies: ["EditorKit"],
            resources: [
                .process("BuiltInTemplates"),
            ]
        ),
        .testTarget(
            name: "MotionKitTests",
            dependencies: ["MotionKit", "EditorKit", "CapsoTestSupport"]
        ),
    ]
)
