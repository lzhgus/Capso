// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TranslationKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "TranslationKit", targets: ["TranslationKit"])],
    dependencies: [
        .package(path: "../SharedKit"),
        .package(path: "../OCRKit"),
    ],
    targets: [
        .target(name: "TranslationKit", dependencies: ["SharedKit", "OCRKit"]),
        .testTarget(
            name: "TranslationKitTests",
            dependencies: ["TranslationKit"],
            resources: [
                .copy("RecordedLayouts.json"), .copy("CodeDetection.json"), .copy("InPlaceOCR.json"),
                .copy("PaneLayouts.json"), .copy("PaneReview.json"), .copy("NarrowLayouts.json"),
                .copy("shop.png"), .copy("chat.png"), .copy("bullet.png"), .copy("edge.png"),
                .copy("numbering.png")
            ]
        ),
    ]
)
