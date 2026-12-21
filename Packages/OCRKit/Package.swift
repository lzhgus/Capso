// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "OCRKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "OCRKit", targets: ["OCRKit"])],
    targets: [
        .target(name: "OCRKit"),
        .testTarget(name: "OCRKitTests", dependencies: ["OCRKit"]),
    ]
)
