// Packages/EditorKit/Tests/EditorKitTests/SubtitleRendererTests.swift

import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import EditorKit

@Suite("SubtitleRenderer", .serialized)
struct SubtitleRendererTests {

    private func renderedBytes(_ image: CIImage, bounds: CGRect) -> [UInt8] {
        let w = Int(bounds.width)
        let h = Int(bounds.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        CIContext().render(
            image,
            toBitmap: &bytes,
            rowBytes: w * 4,
            bounds: bounds,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return bytes
    }

    @Test("Disabled style or empty text returns nil")
    func disabledOrEmptyReturnsNil() {
        let renderer = SubtitleRenderer()
        let canvas = CGSize(width: 1280, height: 720)
        let cue = SubtitleCue(startTime: 0, endTime: 2, primaryText: "Hello Capso")

        var disabled = SubtitleStyle.default
        disabled.enabled = false
        #expect(renderer.render(cue: cue, style: disabled, canvasSize: canvas) == nil)

        let emptyCue = SubtitleCue(startTime: 0, endTime: 2, primaryText: "   ")
        #expect(renderer.render(cue: emptyCue, style: .default, canvasSize: canvas) == nil)
    }

    @Test("Single-language subtitle produces crisp non-empty transparent bitmap at requested vertical anchor")
    func singleLineBitmapAndPositioning() throws {
        let renderer = SubtitleRenderer()
        let canvas = CGSize(width: 1280, height: 720)
        let cue = SubtitleCue(startTime: 0, endTime: 3, primaryText: "Welcome to Capso Editor")

        var bottomStyle = SubtitleStyle.default
        bottomStyle.position = .bottom
        let bottomImg = try #require(renderer.render(cue: cue, style: bottomStyle, canvasSize: canvas))

        var centerStyle = bottomStyle
        centerStyle.position = .center
        let centerImg = try #require(renderer.render(cue: cue, style: centerStyle, canvasSize: canvas))

        var topStyle = bottomStyle
        topStyle.position = .top
        let topImg = try #require(renderer.render(cue: cue, style: topStyle, canvasSize: canvas))

        #expect(bottomImg.extent.width > 80 && bottomImg.extent.height > 30)
        #expect(abs(bottomImg.extent.midX - canvas.width / 2.0) < 4.0)
        #expect(bottomImg.extent.midY < centerImg.extent.midY)
        #expect(centerImg.extent.midY < topImg.extent.midY)

        // Verify actual rendered non-transparent bright glyph pixels exist inside the bitmap.
        let bytes = renderedBytes(bottomImg, bounds: bottomImg.extent)
        var opaqueBrightPixels = 0
        var transparentPixels = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = bytes[i], g = bytes[i + 1], b = bytes[i + 2], a = bytes[i + 3]
            if a == 0 {
                transparentPixels += 1
            } else if r > 200 && g > 200 && b > 200 && a > 200 {
                opaqueBrightPixels += 1
            }
        }
        #expect(opaqueBrightPixels > 50, "Expected visible white glyph pixels, got \(opaqueBrightPixels)")
        #expect(transparentPixels > 0, "Expected transparent margins around pill/shadow")
    }

    @Test("Bilingual subtitle renders taller layout with both primary and secondary text bands")
    func bilingualSubtitleLayout() throws {
        let renderer = SubtitleRenderer()
        let canvas = CGSize(width: 1280, height: 720)
        let cue = SubtitleCue(
            startTime: 0,
            endTime: 4,
            primaryText: "Export directly in single pass",
            secondaryText: "单遍直接导出高质量视频"
        )

        var singleStyle = SubtitleStyle.default
        singleStyle.showBilingual = false
        singleStyle.backgroundEnabled = false
        singleStyle.shadowEnabled = false
        let singleImg = try #require(renderer.render(cue: cue, style: singleStyle, canvasSize: canvas))

        var bilingualStyle = singleStyle
        bilingualStyle.showBilingual = true
        let bilingualImg = try #require(renderer.render(cue: cue, style: bilingualStyle, canvasSize: canvas))

        #expect(bilingualImg.extent.height > singleImg.extent.height * 1.15)

        // Verify bright pixels exist in BOTH the upper half (primary) and lower half (secondary).
        let w = Int(bilingualImg.extent.width)
        let h = Int(bilingualImg.extent.height)
        let bytes = renderedBytes(bilingualImg, bounds: bilingualImg.extent)
        var upperLit = 0
        var lowerLit = 0
        for row in 0..<h {
            for x in 0..<w {
                let i = (row * w + x) * 4
                if bytes[i] > 180 && bytes[i + 3] > 150 {
                    if row < h / 2 {
                        upperLit += 1
                    } else {
                        lowerLit += 1
                    }
                }
            }
        }
        #expect(upperLit > 30, "Expected primary text pixels in upper band, got \(upperLit)")
        #expect(lowerLit > 30, "Expected secondary text pixels in lower band, got \(lowerLit)")
    }

    @Test("SubtitleRenderer caches rendered bitmaps across frames and invalidates on cue/style change")
    func cachesAcrossFrames() {
        let renderer = SubtitleRenderer(maxCacheEntries: 16)
        let canvas = CGSize(width: 1280, height: 720)
        var cue = SubtitleCue(startTime: 0, endTime: 3, primaryText: "Cached line")

        _ = renderer.render(cue: cue, style: .default, canvasSize: canvas)
        let stats1 = renderer.cacheStats()
        #expect(stats1.misses == 1)
        #expect(stats1.hits == 0)

        // Same cue, style, and canvas size -> cache hit.
        _ = renderer.render(cue: cue, style: .default, canvasSize: canvas)
        let stats2 = renderer.cacheStats()
        #expect(stats2.misses == 1)
        #expect(stats2.hits == 1)

        // Editing text on the same cue ID invalidates cache cleanly.
        cue.primaryText = "Edited cached line"
        _ = renderer.render(cue: cue, style: .default, canvasSize: canvas)
        let stats3 = renderer.cacheStats()
        #expect(stats3.misses == 2)
        #expect(stats3.hits == 1)
    }
}
