import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

final class BeautifyRendererTests: XCTestCase {
    func testTransparentImageCornersShowTheBackground() throws {
        // A window capture: opaque content with its own transparent rounded corners,
        // more rounded than the Beautify corner radius.
        let size = 200
        let window = try XCTUnwrap(Self.context(width: size, height: size))
        window.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: size, height: size), cornerWidth: 40, cornerHeight: 40, transform: nil))
        window.clip()
        window.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        window.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(window.makeImage())

        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundColor = .black
        settings.padding = 20
        settings.cornerRadius = 8
        settings.shadowEnabled = true
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

        let rep = NSBitmapImageRep(cgImage: output)
        let inset = Int(settings.outerInset)
        // Inside the 8 px Beautify corner but outside the window's own 40 px corner.
        let corner = try XCTUnwrap(rep.colorAt(x: inset + 4, y: inset + 4)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(corner.redComponent + corner.greenComponent + corner.blueComponent, 0.3, "\(corner)")

        let center = try XCTUnwrap(rep.colorAt(x: inset + size / 2, y: inset + size / 2)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(center.redComponent, 0.9)
    }

    func testNoBackgroundLeavesOnlyRoundedCorners() throws {
        let size = 100
        let ctx = try XCTUnwrap(Self.context(width: size, height: size))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(ctx.makeImage())

        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .none
        settings.padding = 0
        settings.cornerRadius = 20
        settings.shadowEnabled = false
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

        XCTAssertEqual(output.width, size)
        let rep = NSBitmapImageRep(cgImage: output)
        XCTAssertEqual(try XCTUnwrap(rep.colorAt(x: 1, y: 1)).alphaComponent, 0)
        XCTAssertEqual(try XCTUnwrap(rep.colorAt(x: size / 2, y: size / 2)).alphaComponent, 1)
    }

    func testSavedStyleRoundTripsWithBeautifyOff() throws {
        let suite = "BeautifyStyleTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        var style = BeautifySettings()
        style.isEnabled = true
        style.backgroundStyle = .liquidGlass
        style.backgroundColor = Color(nsColor: NSColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        style.padding = 24
        style.cornerRadius = 18
        style.shadowEnabled = false
        style.shadowRadius = 10
        style.saveStyle(settings: settings)

        let loaded = BeautifySettings.saved(settings: settings)
        XCTAssertFalse(loaded.isEnabled)
        XCTAssertEqual(loaded.backgroundStyle, .liquidGlass)
        XCTAssertEqual(loaded.padding, 24)
        XCTAssertEqual(loaded.cornerRadius, 18)
        XCTAssertFalse(loaded.shadowEnabled)
        XCTAssertEqual(loaded.shadowRadius, 10)
        let color = try XCTUnwrap(NSColor(loaded.backgroundColor).usingColorSpace(.sRGB))
        XCTAssertEqual(color.blueComponent, 0.6, accuracy: 0.01)
    }

    func testLiquidGlassPreviewRendererDownsamplesAndRespectsCropRect() throws {
        // Left half red, right half blue at 1280x720.
        let width = 1280
        let height = 720
        let ctx = try XCTUnwrap(Self.context(width: width, height: height))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        let image = try XCTUnwrap(ctx.makeImage())

        let fullPreview = try XCTUnwrap(LiquidGlassPreviewRenderer.render(from: image))
        XCTAssertEqual(fullPreview.width, Int(LiquidGlassPreviewRenderer.defaultMaxDimension))
        XCTAssertLessThan(fullPreview.height, height)

        // Cropping to only the left (red) half should produce a predominantly red backdrop.
        let croppedPreview = try XCTUnwrap(
            LiquidGlassPreviewRenderer.render(
                from: image,
                cropRect: CGRect(x: 0, y: 0, width: width / 2, height: height),
                maxDimension: 320
            )
        )
        XCTAssertLessThanOrEqual(max(croppedPreview.width, croppedPreview.height), 320)
        let rep = NSBitmapImageRep(cgImage: croppedPreview)
        let center = try XCTUnwrap(
            rep.colorAt(x: croppedPreview.width / 2, y: croppedPreview.height / 2)?
                .usingColorSpace(.deviceRGB)
        )
        XCTAssertGreaterThan(center.redComponent, 0.7)
        XCTAssertLessThan(center.blueComponent, 0.25)
    }

    @MainActor
    func testBeautifyStylePersistenceDebouncerCoalescesAndFlushesLatestStyle() async throws {
        var persistedPaddings: [CGFloat] = []
        var invalidations = 0
        let debouncer = BeautifyStylePersistenceDebouncer(
            delayNanoseconds: 60_000_000,
            persist: { persistedPaddings.append($0.padding) }
        )

        for step in stride(from: 10, through: 50, by: 10) {
            var style = BeautifySettings()
            style.padding = CGFloat(step)
            debouncer.schedule(style) {
                invalidations += 1
            }
        }

        // Rapid ticks must not persist synchronously.
        XCTAssertTrue(persistedPaddings.isEmpty)
        XCTAssertEqual(invalidations, 0)

        // Waiting past debounce delay persists only the latest value once.
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(persistedPaddings, [50])
        XCTAssertEqual(invalidations, 1)

        // Scheduling again and calling flush() persists immediately without waiting.
        var finalStyle = BeautifySettings()
        finalStyle.padding = 72
        debouncer.schedule(finalStyle) {
            invalidations += 1
        }
        XCTAssertEqual(persistedPaddings, [50])
        debouncer.flush()
        XCTAssertEqual(persistedPaddings, [50, 72])
        XCTAssertEqual(invalidations, 2)

        // Subsequent flush with no pending changes is a no-op.
        debouncer.flush()
        XCTAssertEqual(persistedPaddings, [50, 72])
        XCTAssertEqual(invalidations, 2)
    }

    @MainActor
    func testBeautifyRenderWorksOffMainActorWithResolvedSettings() async throws {
        let size = 120
        let ctx = try XCTUnwrap(Self.context(width: size, height: size))
        ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(ctx.makeImage())

        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .solid
        settings.backgroundColor = .blue
        settings.padding = 16
        let resolved = settings.resolvedForBackgroundRendering()

        let output = await Task.detached(priority: .userInitiated) {
            BeautifyRenderer.render(image: image, settings: resolved)
        }.value

        let rendered = try XCTUnwrap(output)
        XCTAssertGreaterThan(rendered.width, size)
        XCTAssertGreaterThan(rendered.height, size)
    }

    func testShadowDisabledPreservesRoundedClipAndTransparentCornersWithoutTransparencyLayer() throws {
        let size = 120
        let window = try XCTUnwrap(Self.context(width: size, height: size))
        window.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: size, height: size), cornerWidth: 32, cornerHeight: 32, transform: nil))
        window.clip()
        window.setFillColor(CGColor(red: 0, green: 0.8, blue: 0.2, alpha: 1))
        window.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(window.makeImage())

        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .solid
        settings.backgroundColor = Color(nsColor: NSColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1))
        settings.padding = 16
        settings.cornerRadius = 10
        settings.shadowEnabled = false
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

        XCTAssertEqual(output.width, size + 32)
        XCTAssertEqual(output.height, size + 32)

        let rep = NSBitmapImageRep(cgImage: output)
        // Outer padding shows solid blue background.
        let bg = try XCTUnwrap(rep.colorAt(x: 4, y: 4)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(bg.blueComponent, 0.7)
        // Inside Beautify's 10px corner but outside source's 32px corner still reveals blue background.
        let corner = try XCTUnwrap(rep.colorAt(x: 18, y: 18)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(corner.blueComponent, 0.7)
        // Center stays green image content.
        let center = try XCTUnwrap(rep.colorAt(x: output.width / 2, y: output.height / 2)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(center.greenComponent, 0.7)
    }

    func testShadowEnabledPreservesAlphaShadowAroundTransparentHole() throws {
        let size = 120
        let ctx = try XCTUnwrap(Self.context(width: size, height: size))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        // Punch a transparent hole in the center of the screenshot.
        ctx.setBlendMode(.clear)
        ctx.fill(CGRect(x: 40, y: 40, width: 40, height: 40))
        let image = try XCTUnwrap(ctx.makeImage())

        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .solid
        settings.backgroundColor = .white
        settings.padding = 20
        settings.cornerRadius = 8
        settings.shadowEnabled = true
        settings.shadowRadius = 10
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

        let rep = NSBitmapImageRep(cgImage: output)
        let inset = Int(settings.outerInset)
        // Inside the transparent hole near its top edge (where shadow offsets downward),
        // the real alpha shadow darkens the white background instead of being blocked by an opaque backing.
        let holeTopEdge = try XCTUnwrap(rep.colorAt(x: inset + 60, y: inset + 44)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(holeTopEdge.redComponent, 0.98)
    }

    func testLiquidGlassLargeCanvasUpscalesWorkingBackdropAndPreservesTransparentCorners() throws {
        let size = 400
        let window = try XCTUnwrap(Self.context(width: size, height: size))
        window.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: size, height: size), cornerWidth: 48, cornerHeight: 48, transform: nil))
        window.clip()
        window.setFillColor(CGColor(red: 0.95, green: 0.15, blue: 0.1, alpha: 1))
        window.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(window.makeImage())

        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .liquidGlass
        settings.padding = 32
        settings.cornerRadius = 12
        settings.shadowEnabled = true
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings))

        let expectedSide = size + Int(settings.outerInset) * 2
        XCTAssertEqual(output.width, expectedSide)
        XCTAssertEqual(output.height, expectedSide)

        let rep = NSBitmapImageRep(cgImage: output)
        // Outer padding area receives the upscaled blurred red liquid-glass backdrop (not black fallback).
        let outerBackdrop = try XCTUnwrap(rep.colorAt(x: 8, y: 8)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(outerBackdrop.redComponent, 0.4)
        // Center preserves the crisp red screenshot.
        let center = try XCTUnwrap(rep.colorAt(x: expectedSide / 2, y: expectedSide / 2)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(center.redComponent, 0.9)
    }

    private static func context(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
    }
}
