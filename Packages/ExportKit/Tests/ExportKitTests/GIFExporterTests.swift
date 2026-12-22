import AVFoundation
import CoreGraphics
import CoreMedia
import EditorKit
import Foundation
import ImageIO
import os
import SharedKit
import Testing
@testable import ExportKit

@Suite("GIFExporter", .serialized)
struct GIFExporterTests {
    @Test("Exports unscaled GIF preserving RGB channel order and frame count", .timeLimit(.minutes(1)))
    func exportsUnscaledGIFWithAccurateColors() async throws {
        // Pure red (R=255, G=0, B=0) in BGRA pixel buffer — verifies BGRA -> RGBA
        // permutation does not swap red and blue channels.
        let source = try await makeSolidColorVideo(
            width: 160,
            height: 120,
            durationSeconds: 0.4,
            fps: 20,
            bgra: (b: 0, g: 0, r: 255, a: 255)
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("gif-unscaled-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest) }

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

    @Test("Downscales video wider than quality maxWidth and preserves blue channel", .timeLimit(.minutes(1)))
    func exportsDownscaledGIFWithAccurateColors() async throws {
        // 960x480 with .web (maxWidth = 720) -> downscales to 720x360 via vImageScale_ARGB8888.
        let source = try await makeSolidColorVideo(
            width: 960,
            height: 480,
            durationSeconds: 0.3,
            fps: 15,
            bgra: (b: 255, g: 0, r: 0, a: 255)
        )
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("gif-scaled-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest) }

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

    @Test("VideoThumbnail formats file size and duration")
    func videoThumbnailFormatting() {
        #expect(VideoThumbnail.formattedDuration(0) == "0:00")
        #expect(VideoThumbnail.formattedDuration(125) == "2:05")
        #expect(!VideoThumbnail.formattedFileSize(1_500_000).isEmpty)
    }

    @Test("Edited noncomposited GIF export applies preferredTransform to rotated portrait video", .timeLimit(.minutes(1)))
    func editedNoncompositedGIFAppliesPreferredTransform() async throws {
        // 160x120 buffer with 90-degree rotation -> upright portrait 120x160.
        let rotatedTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0,
            durationSeconds: 1.5,
            width: 160,
            height: 120,
            transform: rotatedTransform
        ) { _ in (0, 1, 0) }
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("gif-rotated-cut-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest) }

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

    @Test("Edited GIF export obeys GIFExportPlan memory budget on large clips", .timeLimit(.minutes(1)))
    func editedGIFRespectsMemoryBudget() async throws {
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
        let source = try await DualAudioFixture.make(
            audioTrackCount: 0,
            durationSeconds: 21,
            width: 1920,
            height: 1080,
            frameTimes: [0, 10, 20.5]
        ) { _ in (0, 0, 1) }
        defer { try? FileManager.default.removeItem(at: source) }

        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("gif-budgeted-cut-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: dest) }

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

    // MARK: - Helpers

    private func makeSolidColorVideo(
        width: Int,
        height: Int,
        durationSeconds: Double,
        fps: Int32,
        bgra: (b: UInt8, g: UInt8, r: UInt8, a: UInt8)
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gif-fixture-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        guard writer.startWriting() else { throw DualAudioFixture.FixtureError.writerSetupFailed }
        writer.startSession(atSourceTime: .zero)

        let frameDuration = CMTime(value: 1, timescale: fps)
        let frameCount = max(2, Int(Double(fps) * durationSeconds))

        final class VideoWriteState: @unchecked Sendable {
            let queue = DispatchQueue(label: "com.capso.exportkit.giffixture")
            let writer: AVAssetWriter
            let input: AVAssetWriterInput
            let adaptor: AVAssetWriterInputPixelBufferAdaptor
            let width: Int
            let height: Int
            let bgra: (b: UInt8, g: UInt8, r: UInt8, a: UInt8)
            let frameDuration: CMTime
            let frameCount: Int
            let continuation: CheckedContinuation<Void, Error>
            var index = 0
            var done = false
            var statusObservation: NSKeyValueObservation?

            init(
                writer: AVAssetWriter,
                input: AVAssetWriterInput,
                adaptor: AVAssetWriterInputPixelBufferAdaptor,
                width: Int,
                height: Int,
                bgra: (b: UInt8, g: UInt8, r: UInt8, a: UInt8),
                frameDuration: CMTime,
                frameCount: Int,
                continuation: CheckedContinuation<Void, Error>
            ) {
                self.writer = writer
                self.input = input
                self.adaptor = adaptor
                self.width = width
                self.height = height
                self.bgra = bgra
                self.frameDuration = frameDuration
                self.frameCount = frameCount
                self.continuation = continuation
            }

            deinit {
                statusObservation?.invalidate()
            }

            func start() {
                queue.async { [self] in
                    guard !done else { return }
                    if writer.status != .writing {
                        fail(DualAudioFixture.FixtureError.writerFinishFailed(writer.error))
                        return
                    }
                    statusObservation = writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                        guard let self else { return }
                        self.queue.async { [self] in
                            guard !self.done, self.writer.status != .writing else { return }
                            self.fail(DualAudioFixture.FixtureError.writerFinishFailed(self.writer.error))
                        }
                    }
                    input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !done else { return }
                        while input.isReadyForMoreMediaData {
                            guard writer.status == .writing else {
                                fail(DualAudioFixture.FixtureError.writerFinishFailed(writer.error))
                                return
                            }
                            if index >= frameCount {
                                done = true
                                statusObservation?.invalidate()
                                statusObservation = nil
                                input.markAsFinished()
                                continuation.resume()
                                return
                            }
                            do {
                                let pb = try GIFExporterTests.makeSolidPixelBuffer(width: width, height: height, bgra: bgra)
                                let pts = CMTimeMultiply(frameDuration, multiplier: Int32(index))
                                if !adaptor.append(pb, withPresentationTime: pts) {
                                    fail(DualAudioFixture.FixtureError.writerFinishFailed(writer.error))
                                    return
                                }
                                index += 1
                            } catch {
                                fail(error)
                                return
                            }
                        }
                    }
                }
            }

            func cancel() {
                queue.async { [self] in
                    guard !done else { return }
                    done = true
                    statusObservation?.invalidate()
                    statusObservation = nil
                    if writer.status == .writing {
                        input.markAsFinished()
                    }
                    writer.cancelWriting()
                    continuation.resume(throwing: CancellationError())
                }
            }

            private func fail(_ error: Error) {
                guard !done else { return }
                done = true
                statusObservation?.invalidate()
                statusObservation = nil
                if writer.status == .writing {
                    input.markAsFinished()
                }
                continuation.resume(throwing: error)
            }
        }

        let slot = OSAllocatedUnfairLock<VideoWriteState?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let state = VideoWriteState(
                    writer: writer,
                    input: videoInput,
                    adaptor: adaptor,
                    width: width,
                    height: height,
                    bgra: bgra,
                    frameDuration: frameDuration,
                    frameCount: frameCount,
                    continuation: continuation
                )
                let alreadyCancelled = slot.withLock { current -> Bool in
                    if Task.isCancelled { return true }
                    current = state
                    return false
                }
                if alreadyCancelled {
                    state.cancel()
                } else {
                    state.start()
                }
            }
        } onCancel: {
            slot.withLock { current -> VideoWriteState? in
                let s = current
                current = nil
                return s
            }?.cancel()
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw DualAudioFixture.FixtureError.writerFinishFailed(writer.error)
        }
        return url
    }

    private static func makeSolidPixelBuffer(
        width: Int,
        height: Int,
        bgra: (b: UInt8, g: UInt8, r: UInt8, a: UInt8)
    ) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true,
             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pb else {
            throw DualAudioFixture.FixtureError.pixelBufferCreateFailed
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = base.advanced(by: y * bpr)
            for x in 0..<width {
                let offset = x * 4
                row[offset] = bgra.b
                row[offset + 1] = bgra.g
                row[offset + 2] = bgra.r
                row[offset + 3] = bgra.a
            }
        }
        return pb
    }

    private func sampleCenterRGBA(_ image: CGImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(
            image,
            in: CGRect(x: -(image.width / 2), y: -(image.height / 2), width: image.width, height: image.height)
        )
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }
}
