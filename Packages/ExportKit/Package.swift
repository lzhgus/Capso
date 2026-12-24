// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "ExportKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "ExportKit", targets: ["ExportKit"])],
    dependencies: [
        .package(path: "../SharedKit"),
        .package(path: "../EditorKit"),
        .package(path: "../CapsoTestSupport"),
    ],
    targets: [
        .target(name: "ExportKit", dependencies: ["SharedKit", "EditorKit"]),
        .testTarget(name: "ExportKitTests", dependencies: ["ExportKit", "SharedKit", "CapsoTestSupport"]),
    ]
)
