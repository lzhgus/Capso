// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AgentKit", targets: ["AgentKit"])],
    dependencies: [.package(path: "../SharedKit"), .package(path: "../OCRKit")],
    targets: [
        .target(name: "AgentKit", dependencies: ["SharedKit", "OCRKit"],
                resources: [.process("ProtectedWindowOwners.txt")]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit", "SharedKit"])
    ]
)
