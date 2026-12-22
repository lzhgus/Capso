import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

final class BeautifyUpgradeTests: XCTestCase {
    // MARK: - Layout

    func testLayoutMatchesEveryRatioWithoutCroppingContent() {
        let contents = [CGSize(width: 1600, height: 900), CGSize(width: 333, height: 1201), CGSize(width: 500, height: 500)]
        for content in contents {
            for ratio in BeautifyAspectRatio.allCases {
                var settings = Self.enabledSettings()
                settings.aspectRatio = ratio
                let layout = BeautifyLayout.compute(contentSize: content, settings: settings)
                let canvas = layout.canvasSize
                let context = "\(ratio) \(content)"

                XCTAssertEqual(layout.imageRect.size, content, context)
                XCTAssertGreaterThanOrEqual(layout.imageRect.minX, settings.outerInset, context)
                XCTAssertGreaterThanOrEqual(layout.imageRect.minY, settings.outerInset, context)
                XCTAssertEqual(layout.imageRect.midX, canvas.width / 2, accuracy: 0.5, context)
                XCTAssertEqual(layout.imageRect.midY, canvas.height / 2, accuracy: 0.5, context)

                if let target = ratio.ratio {
                    // Whole-pixel canvases can be off by up to one pixel.
                    XCTAssertEqual(canvas.width, canvas.height * target, accuracy: max(1, target), context)
                } else {
                    XCTAssertEqual(canvas.width, content.width + settings.outerInset * 2, context)
                    XCTAssertEqual(canvas.height, content.height + settings.outerInset * 2, context)
                }
            }
        }
    }

    func testFitScaleFitsPortraitCanvasInsideReducedViewport() {
        // Reproduces the expanded Beautify panel viewport inside a 1276×930 window.
        let viewport = CGSize(width: 1276, height: 420)
        for (canvas, expectedFitMaxHeight) in [
            (CGSize(width: 758, height: 1348), viewport.height - 20), // 9:16
            (CGSize(width: 758, height: 758), viewport.height - 20),  // 1:1
            (CGSize(width: 957, height: 538), viewport.height - 20),  // 16:9
        ] {
            let scale = BeautifyLayout.fitScale(contentSize: canvas, viewportSize: viewport)
            XCTAssertGreaterThanOrEqual(scale, 0.1)
            XCTAssertLessThanOrEqual(scale, 1.0)
            XCTAssertLessThanOrEqual(canvas.width * scale, viewport.width - 20 + 0.001)
            XCTAssertLessThanOrEqual(canvas.height * scale, expectedFitMaxHeight + 0.001)
        }

        // Small canvas stays at 100%, never enlarged.
        XCTAssertEqual(
            BeautifyLayout.fitScale(contentSize: CGSize(width: 300, height: 200), viewportSize: viewport),
            1.0,
            accuracy: 0.0001
        )
        // Tiny viewport clamps to minScale instead of going negative.
        XCTAssertEqual(
            BeautifyLayout.fitScale(contentSize: CGSize(width: 758, height: 1348), viewportSize: CGSize(width: 400, height: 12)),
            0.1,
            accuracy: 0.0001
        )
    }

    // MARK: - Rendering

    func testRenderedSizeMatchesRatio() throws {
        let image = try Self.image(width: 300, height: 200) { Self.fill($0, .red, CGRect(x: 0, y: 0, width: 300, height: 200)) }
        for ratio in [BeautifyAspectRatio.square, .widescreen16x9, .vertical9x16] {
            var settings = Self.enabledSettings()
            settings.aspectRatio = ratio
            let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))
            let target = try XCTUnwrap(ratio.ratio)
            XCTAssertEqual(CGFloat(output.width), CGFloat(output.height) * target, accuracy: max(1, target), "\(ratio)")
        }
    }

    func testAutoBalanceTrimsUnevenBordersBeforeFraming() throws {
        // Borders: top 60, bottom 20, left 40, right 10 around a 100×80 block.
        let image = try Self.image(width: 150, height: 160) {
            Self.fill($0, .white, CGRect(x: 0, y: 0, width: 150, height: 160))
            Self.fill($0, .red, CGRect(x: 40, y: 20, width: 100, height: 80))
        }
        var settings = Self.enabledSettings()
        settings.backgroundColor = .black
        settings.padding = 10
        settings.cornerRadius = 0
        settings.shadowEnabled = false

        let plain = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))
        XCTAssertEqual(plain.width, 170)
        XCTAssertEqual(plain.height, 180)

        settings.autoBalance = true
        let balanced = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))
        XCTAssertEqual(balanced.width, 140)
        XCTAssertEqual(balanced.height, 120)
        // 10 px of background, then 10 px of white border, then content, on every side.
        for (border, content) in [((15, 60), (25, 60)), ((124, 60), (114, 60)), ((70, 15), (70, 25)), ((70, 104), (70, 94))] {
            XCTAssertGreaterThan(try Self.pixel(balanced, border).greenComponent, 0.9)
            XCTAssertLessThan(try Self.pixel(balanced, content).greenComponent, 0.3)
        }

        let precomputed = try XCTUnwrap(BeautifyRenderer.render(
            image: image, settings: settings, precomputedBalanceRect: CGRect(x: 40, y: 60, width: 100, height: 80)
        ))
        XCTAssertEqual(precomputed.width, 120)
        XCTAssertEqual(precomputed.height, 100)
    }

    func testGradientRunsFromTopLeftToBottomRight() throws {
        let image = try Self.image(width: 100, height: 60) { Self.fill($0, .red, CGRect(x: 0, y: 0, width: 100, height: 60)) }
        for preset in BeautifyGradientPreset.allCases {
            var settings = Self.enabledSettings()
            settings.backgroundStyle = .gradient
            settings.gradientPreset = preset
            settings.shadowEnabled = false
            let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

            let corners = [(0, 0), (output.width - 1, output.height - 1)]
            for (corner, expected) in zip(corners, preset.cgColors) {
                let actual = try Self.pixel(output, corner)
                let components = try XCTUnwrap(expected.components)
                XCTAssertEqual(actual.redComponent, components[0], accuracy: 0.03, "\(preset) \(corner)")
                XCTAssertEqual(actual.greenComponent, components[1], accuracy: 0.03, "\(preset) \(corner)")
                XCTAssertEqual(actual.blueComponent, components[2], accuracy: 0.03, "\(preset) \(corner)")
            }
        }
    }

    func testBothShadowLayersFallOffBelowTheImage() throws {
        let image = try Self.image(width: 200, height: 200) { Self.fill($0, .red, CGRect(x: 0, y: 0, width: 200, height: 200)) }
        var settings = Self.enabledSettings()
        settings.backgroundStyle = .none
        settings.cornerRadius = 0
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

        let bottom = Int(settings.outerInset) + 200
        let alphas = try [0, 6, 12, 20].map { try Self.pixel(output, (output.width / 2, bottom + $0)).alphaComponent }
        XCTAssertEqual(alphas, alphas.sorted(by: >))
        // More than either layer can produce alone.
        XCTAssertGreaterThan(alphas[0], BeautifyShadowLayer.ambient(radius: 20).opacity)
        // Past the reach of the contact layer, so this is the ambient one.
        XCTAssertGreaterThan(alphas[2], 0.03)
        XCTAssertEqual(try Self.pixel(output, (output.width / 2, output.height - 1)).alphaComponent, 0, accuracy: 0.01)
    }

    func testShadowsDoNotDrawTranslucentContentTwice() throws {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 200)
        let image = try Self.image(width: 200, height: 200) {
            Self.fill($0, NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 0.5), rect)
        }
        var settings = Self.enabledSettings()
        settings.backgroundColor = .white
        settings.cornerRadius = 0

        let shadowed = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))
        let center = try Self.pixel(shadowed, (shadowed.width / 2, shadowed.height / 2))

        // One 50% red draw over the white background, itself dimmed by both shadows
        // (each at half strength, as the caster is translucent).
        let background = (1 - 0.24 * 0.5) * (1 - 0.16 * 0.5)
        XCTAssertEqual(center.greenComponent, background * 0.5, accuracy: 0.03)
        XCTAssertEqual(center.redComponent, 0.5 + background * 0.5, accuracy: 0.03)
    }

    // MARK: - Persistence

    func testStyleSavedBeforeTheseOptionsStillLoads() throws {
        try withSettings { settings in
            settings.beautifyStyle = Data("""
            {"backgroundStyle":"liquidGlass","backgroundColor":[0.2,0.4,0.6,1],"padding":24,\
            "cornerRadius":18,"shadowEnabled":false,"shadowRadius":10}
            """.utf8)

            let loaded = BeautifySettings.saved(settings: settings)
            XCTAssertEqual(loaded.backgroundStyle, .liquidGlass)
            XCTAssertEqual(loaded.padding, 24)
            XCTAssertEqual(loaded.cornerRadius, 18)
            XCTAssertFalse(loaded.shadowEnabled)
            XCTAssertEqual(loaded.shadowRadius, 10)
            XCTAssertEqual(loaded.gradientPreset, .dusk)
            XCTAssertEqual(loaded.aspectRatio, .auto)
            XCTAssertFalse(loaded.autoBalance)
        }
    }

    func testNewOptionsRoundTrip() throws {
        try withSettings { settings in
            var style = BeautifySettings()
            style.backgroundStyle = .gradient
            style.gradientPreset = .forest
            style.aspectRatio = .portrait4x5
            style.autoBalance = true
            style.saveStyle(settings: settings)

            let loaded = BeautifySettings.saved(settings: settings)
            XCTAssertEqual(loaded.backgroundStyle, .gradient)
            XCTAssertEqual(loaded.gradientPreset, .forest)
            XCTAssertEqual(loaded.aspectRatio, .portrait4x5)
            XCTAssertTrue(loaded.autoBalance)
        }
    }

    // MARK: - Helpers

    private static func enabledSettings() -> BeautifySettings {
        var settings = BeautifySettings()
        settings.isEnabled = true
        return settings
    }

    private func withSettings(_ body: (AppSettings) throws -> Void) throws {
        let suite = "BeautifyUpgradeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(AppSettings(defaults: defaults))
    }

    private static func image(width: Int, height: Int, draw: (CGContext) -> Void) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        draw(ctx)
        return try XCTUnwrap(ctx.makeImage())
    }

    private static func fill(_ ctx: CGContext, _ color: NSColor, _ rect: CGRect) {
        ctx.setFillColor(color.cgColor)
        ctx.fill(rect)
    }

    /// Top-left origin.
    private static func pixel(_ image: CGImage, _ point: (Int, Int)) throws -> NSColor {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: point.0, y: point.1)?.usingColorSpace(.deviceRGB))
    }
}
