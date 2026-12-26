// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AgentKit", targets: ["AgentKit"])],
    dependencies: [.package(path: "../SharedKit")],
    targets: [
        .target(name: "AgentKit", dependencies: ["SharedKit"]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit", "SharedKit"])
    ]
)
