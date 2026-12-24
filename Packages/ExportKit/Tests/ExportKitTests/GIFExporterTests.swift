import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreMedia
import EditorKit
import Foundation
import ImageIO
import SharedKit
import Testing
@testable import ExportKit

@Suite("GIFExporter", .serialized)
struct GIFExporterTests {
    @Test("Exports unscaled GIF preserving RGB channel order and frame count", .timeLimit(.minutes(1)))
    func exportsUnscaledGIFWithAccurateColors() async throws {
        try await withTemporaryDirectory(prefix: "gif-unscaled") { dir in
            // Pure red (R=255, G=0, B=0) in BGRA pixel buffer — verifies BGRA -> RGBA
            // permutation does not swap red and blue channels.
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 120,
                fps: 20,
                duration: 0.4,
                color: .red
            )
            let dest = dir.url(named: "out.gif")

            let outputURL = try await VideoExporter.export(
                source: source,
                options: ExportOptions(format: .gif, quality: .web, destination: dest)
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            let count = CGImageSourceGetCount(imageSource)
            #expect(count >= 2)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == 160)
            #expect(firstFrame.height == 120)

            let pixel = sampleCenterRGBA(firstFrame)
            #expect(pixel.r > 200)
            #expect(pixel.g < 40)
            #expect(pixel.b < 40)
        }
    }

    @Test("Downscales video wider than quality maxWidth and preserves blue channel", .timeLimit(.minutes(1)))
    func exportsDownscaledGIFWithAccurateColors() async throws {
        try await withTemporaryDirectory(prefix: "gif-scaled") { dir in
            // 960x480 with .web (maxWidth = 720) -> downscales to 720x360 via vImageScale_ARGB8888.
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 960,
                height: 480,
                fps: 15,
                duration: 0.3,
                color: .blue
            )
            let dest = dir.url(named: "out.gif")

            let outputURL = try await VideoExporter.export(
                source: source,
                options: ExportOptions(format: .gif, quality: .web, destination: dest)
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            #expect(CGImageSourceGetCount(imageSource) >= 2)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == 720)
            #expect(firstFrame.height == 360)

            let pixel = sampleCenterRGBA(firstFrame)
            #expect(pixel.b > 200)
            #expect(pixel.r < 40)
            #expect(pixel.g < 40)
        }
    }

    @Test("VideoThumbnail formats file size and duration")
    func videoThumbnailFormatting() {
        #expect(VideoThumbnail.formattedDuration(0) == "0:00")
        #expect(VideoThumbnail.formattedDuration(125) == "2:05")
        #expect(!VideoThumbnail.formattedFileSize(1_500_000).isEmpty)
    }

    @Test("Edited noncomposited GIF export applies preferredTransform to rotated portrait video", .timeLimit(.minutes(1)))
    func editedNoncompositedGIFAppliesPreferredTransform() async throws {
        try await withTemporaryDirectory(prefix: "gif-rotated-cut") { dir in
            // 160x120 buffer with 90-degree rotation -> upright portrait 120x160.
            let rotatedTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 120,
                duration: 1.5,
                color: .green,
                transform: rotatedTransform
            )
            let dest = dir.url(named: "out.gif")

            let outputURL = try await CutExporter.exportGIF(
                source: source,
                trimRegions: [TrimRegion(startTime: 0.0, endTime: 0.5)],
                quality: .maximum,
                destination: dest
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            #expect(CGImageSourceGetCount(imageSource) >= 2)
            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == 120, "Expected upright portrait width 120, got \(firstFrame.width)")
            #expect(firstFrame.height == 160, "Expected upright portrait height 160, got \(firstFrame.height)")
        }
    }

    @Test("Edited GIF export obeys GIFExportPlan memory budget on large clips", .timeLimit(.minutes(1)))
    func editedGIFRespectsMemoryBudget() async throws {
        try await withTemporaryDirectory(prefix: "gif-budgeted-cut") { dir in
            // 1920x1080 over 20s at .maximum would exceed 512 MiB without GIFExportPlan's budget.
            let plan = GIFExportPlan.make(
                sourceSize: CGSize(width: 1920, height: 1080),
                quality: .maximum,
                totalSeconds: 20
            ).evenAligned
            #expect(plan.wasConstrainedByBudget)
            #expect(plan.estimatedUncompressedBytes <= GIFExportPlan.defaultMaxUncompressedBytes)

            // Sparse 2-frame 1920x1080 21s fixture trimmed to 20s finishes in <2s while verifying
            // the encoded GIF dimensions match the budgeted plan instead of unbudgeted 1920x1080.
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 1920,
                height: 1080,
                duration: 21,
                color: .blue,
                frameTimestamps: [0, 10, 20.5]
            )
            let dest = dir.url(named: "out.gif")

            let outputURL = try await CutExporter.exportGIF(
                source: source,
                trimRegions: [TrimRegion(startTime: 20, endTime: 21)],
                quality: .maximum,
                destination: dest
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            let count = CGImageSourceGetCount(imageSource)
            #expect(count >= 1 && count <= plan.maxFrameCount)
            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == plan.targetWidth)
            #expect(firstFrame.height == plan.targetHeight)
            #expect(
                GIFExportPlan.estimatedRGBA8Bytes(width: firstFrame.width, height: firstFrame.height, frameCount: count)
                    <= GIFExportPlan.defaultMaxUncompressedBytes
            )
        }
    }
}
