// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SpeechKit", targets: ["SpeechKit"]),
    ],
    dependencies: [
        .package(path: "../SharedKit"),
        .package(path: "../EditorKit"),
        .package(path: "../TranslationKit"),
        .package(path: "../CapsoTestSupport"),
    ],
    targets: [
        .target(
            name: "SpeechKit",
            dependencies: ["SharedKit", "EditorKit", "TranslationKit"]
        ),
        .testTarget(
            name: "SpeechKitTests",
            dependencies: ["SpeechKit", "SharedKit", "EditorKit", "TranslationKit", "CapsoTestSupport"]
        ),
    ]
)
