// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AccountKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AccountKit", targets: ["AccountKit"])],
    dependencies: [.package(path: "../SharedKit")],
    targets: [
        .target(name: "AccountKit", dependencies: ["SharedKit"]),
        .testTarget(name: "AccountKitTests", dependencies: ["AccountKit"]),
    ]
)
