// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "CameraKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CameraKit", targets: ["CameraKit"])],
    dependencies: [.package(path: "../CapsoTestSupport")],
    targets: [
        .target(name: "CameraKit"),
        .testTarget(name: "CameraKitTests", dependencies: ["CameraKit", "CapsoTestSupport"]),
    ]
)
