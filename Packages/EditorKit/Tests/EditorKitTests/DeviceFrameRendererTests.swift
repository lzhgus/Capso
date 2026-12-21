// Packages/EditorKit/Tests/EditorKitTests/DeviceFrameRendererTests.swift

import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import EditorKit

@Suite("DeviceFrameRenderer", .serialized)
struct DeviceFrameRendererTests {

    private func renderedBytes(_ image: CIImage, width: Int, height: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        CIContext().render(
            image,
            toBitmap: &bytes,
            rowBytes: width * 4,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return bytes
    }

    @Test("None style returns nil backdrop and passes content through unchanged")
    func noneStylePassthrough() {
        let renderer = DeviceFrameRenderer()
        let contentSize = CGSize(width: 320, height: 180)
        let layout = renderer.layout(for: contentSize, style: .none, scale: 1.0)
        #expect(layout.outerSize == contentSize)
        #expect(layout.contentRect == CGRect(origin: .zero, size: contentSize))
        #expect(renderer.renderFrameBackdrop(contentSize: contentSize, style: .none) == nil)
        #expect(renderer.renderFrameOverlay(contentSize: contentSize, style: .none) == nil)

        let source = CIImage(color: .blue).cropped(to: CGRect(origin: .zero, size: contentSize))
        let composed = renderer.composite(content: source, style: .none)
        #expect(composed.extent == source.extent)
    }

    @Test("All decorative device frame styles produce non-empty chrome and preserve content", arguments: [
        DeviceFrameStyle.macOSWindowDark,
        DeviceFrameStyle.macOSWindowLight,
        DeviceFrameStyle(kind: .macOSWindow, appearance: .dark, title: "Demo Window"),
        DeviceFrameStyle(kind: .minimalBrowser, appearance: .light, urlText: "capso.app"),
        DeviceFrameStyle.browserBarDark,
        DeviceFrameStyle.bezelDark,
        DeviceFrameStyle.bezelLight,
    ])
    func rendersNonEmptyOutputForAllStyles(style: DeviceFrameStyle) throws {
        let renderer = DeviceFrameRenderer()
        let contentSize = CGSize(width: 320, height: 180)
        let layout = renderer.layout(for: contentSize, style: style, scale: 1.0, preferredCornerRadius: 12)

        #expect(layout.outerSize.width >= contentSize.width)
        #expect(layout.outerSize.height > contentSize.height)

        let backdrop = try #require(
            renderer.renderFrameBackdrop(contentSize: contentSize, style: style, scale: 1.0, preferredCornerRadius: 12)
        )
        #expect(backdrop.extent == CGRect(origin: .zero, size: layout.outerSize))

        let w = Int(layout.outerSize.width)
        let h = Int(layout.outerSize.height)
        let backdropBytes = renderedBytes(backdrop, width: w, height: h)
        let nonTransparentCount = stride(from: 3, to: backdropBytes.count, by: 4)
            .filter { backdropBytes[$0] > 0 }
            .count
        #expect(nonTransparentCount > (w * h) / 2, "Expected filled vector chrome for \(style.kind)")

        let content = CIImage(color: .red).cropped(to: CGRect(origin: .zero, size: contentSize))
        let composed = renderer.composite(content: content, style: style, scale: 1.0, preferredCornerRadius: 12)
        #expect(composed.extent == CGRect(origin: .zero, size: layout.outerSize))

        let composedBytes = renderedBytes(composed, width: w, height: h)
        // Center of contentRect should remain pure red video pixels.
        let cx = Int(layout.contentRect.midX)
        let cyFromBottom = Int(layout.contentRect.midY)
        let row = h - 1 - cyFromBottom
        let idx = (row * w + cx) * 4
        #expect(composedBytes[idx] > 235 && composedBytes[idx + 1] < 20 && composedBytes[idx + 2] < 20)

        // Top chrome bar center should NOT be pure red (it is window/browser/bezel chrome).
        let topBarYFromBottom = Int(layout.contentRect.maxY + (layout.outerSize.height - layout.contentRect.maxY) / 2.0)
        let topRow = max(0, min(h - 1, h - 1 - topBarYFromBottom))
        let topIdx = (topRow * w + w / 2) * 4
        #expect(!(composedBytes[topIdx] > 235 && composedBytes[topIdx + 1] < 20 && composedBytes[topIdx + 2] < 20))
        #expect(composedBytes[topIdx + 3] > 200)
    }

    @Test("DeviceFrameRenderer caches rasterized chrome by size and style")
    func cachesBySizeAndStyle() {
        let renderer = DeviceFrameRenderer(maxCacheEntries: 8)
        let size = CGSize(width: 400, height: 240)

        _ = renderer.renderFrameBackdrop(contentSize: size, style: .macOSWindowDark, scale: 1.0)
        let stats1 = renderer.cacheStats()
        #expect(stats1.misses == 1)
        #expect(stats1.hits == 0)

        _ = renderer.renderFrameBackdrop(contentSize: size, style: .macOSWindowDark, scale: 1.0)
        _ = renderer.renderFrameOverlay(contentSize: size, style: .macOSWindowDark, scale: 1.0)
        let stats2 = renderer.cacheStats()
        #expect(stats2.misses == 1)
        #expect(stats2.hits == 2)

        _ = renderer.renderFrameBackdrop(contentSize: size, style: .bezelLight, scale: 1.0)
        let stats3 = renderer.cacheStats()
        #expect(stats3.misses == 2)
        #expect(stats3.count == 2)
    }

    @Test("Editing device frame title or URL reuses cached base chrome without rebuilding full bitmaps")
    func titleAndURLEditsReuseBaseChromeCache() throws {
        let renderer = DeviceFrameRenderer(maxCacheEntries: 8)
        let size = CGSize(width: 400, height: 240)
        let content = CIImage(color: .blue).cropped(to: CGRect(origin: .zero, size: size))

        let styleA = DeviceFrameStyle(kind: .macOSWindow, appearance: .dark, title: "Draft 1")
        let styleB = DeviceFrameStyle(kind: .macOSWindow, appearance: .dark, title: "Draft 12")
        let styleC = DeviceFrameStyle(kind: .macOSWindow, appearance: .dark, title: "Final Release Title")

        let outA = renderer.composite(content: content, style: styleA, scale: 1.0)
        let statsAfterA = renderer.cacheStats()
        #expect(statsAfterA.misses == 1)

        let outB = renderer.composite(content: content, style: styleB, scale: 1.0)
        let outC = renderer.composite(content: content, style: styleC, scale: 1.0)
        let statsAfterEdits = renderer.cacheStats()
        #expect(statsAfterEdits.misses == 1, "Title edits must hit base chrome cache without rebuilding full bitmaps")
        #expect(statsAfterEdits.hits == 2)
        #expect(outA.extent == outB.extent && outB.extent == outC.extent)

        // Verify browser URL edits also reuse base chrome cache.
        let urlA = DeviceFrameStyle(kind: .minimalBrowser, appearance: .light, urlText: "capso.app")
        let urlB = DeviceFrameStyle(kind: .minimalBrowser, appearance: .light, urlText: "capso.app/docs")
        _ = renderer.composite(content: content, style: urlA, scale: 1.0)
        let statsAfterUrlA = renderer.cacheStats()
        #expect(statsAfterUrlA.misses == 2)
        _ = renderer.composite(content: content, style: urlB, scale: 1.0)
        let statsAfterUrlB = renderer.cacheStats()
        #expect(statsAfterUrlB.misses == 2)
        #expect(statsAfterUrlB.hits == 3)
    }
}
