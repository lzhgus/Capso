import Accelerate
import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Testing
@testable import ExportKit

// MARK: - GIF & Media Frame Inspection

func readGIFDelays(in gif: CGImageSource) throws -> [Double] {
    let count = CGImageSourceGetCount(gif)
    var delays: [Double] = []
    delays.reserveCapacity(count)
    for index in 0..<count {
        let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
        let info = try #require(properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        let delay = (info[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            ?? (info[kCGImagePropertyGIFDelayTime] as? Double)
            ?? 0
        delays.append(delay)
    }
    return delays
}

func readGIFDelays(from url: URL) throws -> [Double] {
    let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try readGIFDelays(in: gif)
}

func readGIFTimings(from url: URL) throws -> (count: Int, delays: [Double], totalDelay: Double) {
    let delays = try readGIFDelays(from: url)
    return (delays.count, delays, delays.reduce(0, +))
}

/// Extracts a frame at `seconds` from either an animated GIF (by accumulating frame delays)
/// or a video file (via `CapsoTestSupport.extractFrame` with `.zero` tolerance).
///
/// When `strictBounds` is `true` for a GIF, requires accumulated frame delays to cover `seconds`
/// instead of clamping to the final frame.
func extractMediaFrame(
    from url: URL,
    at seconds: Double,
    strictBounds: Bool = false
) async throws -> CGImage {
    if url.pathExtension.lowercased() == "gif" {
        let gif = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let delays = try readGIFDelays(in: gif)
        guard !delays.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if strictBounds {
            let totalDuration = delays.reduce(0, +)
            guard seconds >= 0, seconds < totalDuration else {
                throw CapsoTestSupportError.invalidParameter(
                    "GIF total duration \(totalDuration)s does not cover requested timestamp \(seconds)s"
                )
            }
        }
        var index = 0
        var end = delays[0]
        while end <= seconds, index + 1 < delays.count {
            index += 1
            end += delays[index]
        }
        return try #require(CGImageSourceCreateImageAtIndex(gif, index, nil))
    }
    return try await extractFrame(from: url, at: seconds, tolerance: .zero)
}

// MARK: - Image Rasterization & Coordinate-Adapted Pixel Sampling

/// Rasterizes `image` into a contiguous top-down sRGB RGBA8 byte array (`width * height * 4` bytes).
func rasterizeRGBA(_ image: CGImage) throws -> [UInt8] {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0 else {
        throw CapsoTestSupportError.invalidDimensions(width: width, height: height)
    }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    try bytes.withUnsafeMutableBytes { buf in
        let baseAddress = try #require(buf.baseAddress)
        let context = try #require(CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: defaultTestRGBABitmapInfo
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

/// Rasterizes `image` into a contiguous top-down 8-bit grayscale byte array (`width * height` bytes).
func rasterizeGrayscale(_ image: CGImage) throws -> [UInt8] {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0 else {
        throw CapsoTestSupportError.invalidDimensions(width: width, height: height)
    }
    var bytes = [UInt8](repeating: 0, count: width * height)
    try bytes.withUnsafeMutableBytes { buf in
        let baseAddress = try #require(buf.baseAddress)
        let context = try #require(CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

/// Samples a pixel using CoreGraphics bottom-left coordinates (`y = 0` at bottom)
/// by converting to top-left coordinates for `CapsoTestSupport.samplePixel`.
func samplePixelBottomLeft(
    _ image: CGImage,
    x: CGFloat,
    y: CGFloat
) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    let px = min(max(Int(x), 0), image.width - 1)
    let py = min(max(image.height - 1 - Int(y), 0), image.height - 1)
    return samplePixel(image, x: px, y: py)
}

// MARK: - Audio & Compressed Video Inspection

func readAudioPCMSamples(
    of url: URL,
    channels: Int = 2,
    sampleRate: Double? = nil,
    timeRange: CMTimeRange? = nil
) async throws -> [Float] {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let reader = try AVAssetReader(asset: asset)
    var outputSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVNumberOfChannelsKey: channels,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    if let sampleRate {
        outputSettings[AVSampleRateKey] = sampleRate
    }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
    reader.add(output)
    if let timeRange {
        reader.timeRange = timeRange
    }
    guard reader.startReading() else {
        throw CapsoTestSupportError.audioBufferCreationFailed(
            "AVAssetReader failed to start reading \(url.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown")"
        )
    }
    var samples: [Float] = []
    var scratch: [Float] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        let totalBytes = CMBlockBufferGetDataLength(block)
        let floatCount = totalBytes / MemoryLayout<Float>.size
        guard floatCount > 0 else { continue }
        let copyBytes = floatCount * MemoryLayout<Float>.size
        if scratch.count < floatCount {
            scratch = [Float](repeating: 0, count: floatCount)
        }
        let status = scratch.withUnsafeMutableBytes { rawBuf in
            CMBlockBufferCopyDataBytes(
                block,
                atOffset: 0,
                dataLength: copyBytes,
                destination: rawBuf.baseAddress!
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw CapsoTestSupportError.audioBufferCreationFailed("CMBlockBufferCopyDataBytes failed: \(status)")
        }
        samples.append(contentsOf: scratch.prefix(floatCount))
    }
    guard reader.status == .completed else {
        throw CapsoTestSupportError.audioBufferCreationFailed(
            "AVAssetReader did not complete (status=\(reader.status.rawValue)): \(reader.error?.localizedDescription ?? "unknown")"
        )
    }
    return samples
}

/// Computes the RMS level in dBFS of interleaved PCM `samples` between `start` and `end` seconds.
func audioLevelDBFS(
    _ samples: [Float],
    from start: Double,
    to end: Double,
    sampleRate: Double = 48_000,
    channels: Int = 2
) -> Double {
    guard !samples.isEmpty, channels > 0, sampleRate > 0, end > start else {
        Issue.record("audioLevelDBFS called with empty samples or invalid window [\(start), \(end)] (count=\(samples.count))")
        return .nan
    }
    let lo = max(0, Int(start * sampleRate) * channels)
    let hi = min(samples.count, Int(end * sampleRate) * channels)
    guard lo < hi else {
        Issue.record("audioLevelDBFS window [\(start), \(end)] out of range for \(samples.count) samples")
        return .nan
    }
    let slice = samples[lo..<hi]
    let energy = slice.reduce(0.0) { $0 + Double($1) * Double($1) }
    return 10.0 * log10(energy / Double(slice.count))
}

func audioPeakDBFS(_ samples: [Float]) -> Double {
    20.0 * log10(Double(samples.map(abs).max() ?? 0))
}

/// Measures both RMS and peak amplitude (in `0...1`) of the audio mix in `url`.
///
/// Requires at least one audio track, `reader.status == .completed`, and non-empty decoded samples.
func measureAudioRMSAndPeak(
    url: URL,
    timeRange: CMTimeRange? = nil
) async throws -> (rms: Float, peak: Float) {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    guard !tracks.isEmpty else {
        throw CapsoTestSupportError.audioBufferCreationFailed("No audio tracks in \(url.lastPathComponent)")
    }
    let reader = try AVAssetReader(asset: asset)
    if let timeRange {
        reader.timeRange = timeRange
    }
    let output = AVAssetReaderAudioMixOutput(
        audioTracks: tracks,
        audioSettings: AudioMixHelper.pcmMixSettings
    )
    reader.add(output)
    guard reader.startReading() else {
        throw CapsoTestSupportError.audioBufferCreationFailed(
            "AVAssetReader failed to start reading \(url.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown")"
        )
    }

    var sumSq: Double = 0
    var count = 0
    var peak: Float = 0
    var scratch: [Float] = []
    while reader.status == .reading {
        guard let sb = output.copyNextSampleBuffer() else {
            break
        }
        guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
        let totalBytes = CMBlockBufferGetDataLength(block)
        let floats = totalBytes / MemoryLayout<Float>.size
        guard floats > 0 else { continue }
        let copyBytes = floats * MemoryLayout<Float>.size
        if scratch.count < floats {
            scratch = [Float](repeating: 0, count: floats)
        }
        let status = scratch.withUnsafeMutableBytes { rawBuf in
            CMBlockBufferCopyDataBytes(
                block,
                atOffset: 0,
                dataLength: copyBytes,
                destination: rawBuf.baseAddress!
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw CapsoTestSupportError.audioBufferCreationFailed("CMBlockBufferCopyDataBytes failed: \(status)")
        }
        scratch.withUnsafeBufferPointer { buf in
            guard let fPtr = buf.baseAddress else { return }
            var chunk: Float = 0
            vDSP_svesq(fPtr, 1, &chunk, vDSP_Length(floats))
            sumSq += Double(chunk)
            count += floats

            var chunkPeak: Float = 0
            vDSP_maxmgv(fPtr, 1, &chunkPeak, vDSP_Length(floats))
            if chunkPeak > peak {
                peak = chunkPeak
            }
        }
    }
    guard reader.status == .completed else {
        throw CapsoTestSupportError.audioBufferCreationFailed(
            "AVAssetReader did not complete (status=\(reader.status.rawValue)): \(reader.error?.localizedDescription ?? "unknown")"
        )
    }
    guard count > 0 else {
        throw CapsoTestSupportError.audioBufferCreationFailed("Decoded zero audio samples from \(url.lastPathComponent)")
    }
    let rms = Float(sqrt(sumSq / Double(count)))
    return (rms, peak)
}

/// Reads raw compressed video packets from `url` to verify passthrough copy fidelity.
func readCompressedVideoPackets(of url: URL) async throws -> [Data] {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    #expect(reader.startReading())
    var packets: [Data] = []
    while let sample = output.copyNextSampleBuffer() {
        if let block = CMSampleBufferGetDataBuffer(sample) {
            packets.append(try block.dataBytes())
        }
    }
    return packets
}

// MARK: - Event-Driven Custom Video Fixtures (Zero Sleep)

/// One media lane driven by `runAssetWriterLanes(writer:lanes:)`.
struct AssetWriterLane: @unchecked Sendable {
    let input: AVAssetWriterInput
    /// Called on the pump's serial queue while `input.isReadyForMoreMediaData` is true.
    /// Return `true` when this lane has finished appending all data, or `false` to wait for the next readiness callback.
    let drainReady: () throws -> Bool
}

/// Drives one or more `AVAssetWriterInput` lanes via `requestMediaDataWhenReady(on:)` with
/// task cancellation handling, KVO monitoring of `writer.status`, `writer.cancelWriting()` on failure/cancel,
/// and serialized single-resume guarantees.
func runAssetWriterLanes(
    writer: AVAssetWriter,
    label: String = "com.capso.exportkit.asset-writer-pump",
    lanes: [AssetWriterLane]
) async throws {
    guard !lanes.isEmpty else { return }

    final class LanePump: @unchecked Sendable {
        private let queue: DispatchQueue
        private let writer: AVAssetWriter
        private let lanes: [AssetWriterLane]
        private var laneFinished: [Bool]
        private var remaining: Int
        private var didResume = false
        private var pendingError: (any Error)?
        private var continuation: CheckedContinuation<Void, any Error>?
        private var statusObservation: NSKeyValueObservation?

        init(writer: AVAssetWriter, label: String, lanes: [AssetWriterLane]) {
            self.queue = DispatchQueue(label: label)
            self.writer = writer
            self.lanes = lanes
            self.laneFinished = Array(repeating: false, count: lanes.count)
            self.remaining = lanes.count
        }

        func run() async throws {
            if Task.isCancelled {
                if writer.status == .writing {
                    writer.cancelWriting()
                }
                throw CancellationError()
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    queue.async {
                        if self.didResume {
                            cont.resume(throwing: self.pendingError ?? CancellationError())
                            return
                        }
                        self.continuation = cont
                        if Task.isCancelled {
                            self.fail(CancellationError(), cancelWriter: true)
                            return
                        }
                        self.statusObservation = self.writer.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                            guard let self else { return }
                            self.queue.async {
                                if self.writer.status == .failed || self.writer.status == .cancelled {
                                    self.fail(CapsoTestSupportError.assetWriterFailed(self.writer.error), cancelWriter: false)
                                }
                            }
                        }
                        if self.writer.status == .failed || self.writer.status == .cancelled {
                            self.fail(CapsoTestSupportError.assetWriterFailed(self.writer.error), cancelWriter: false)
                            return
                        }
                        for laneIndex in self.lanes.indices {
                            let input = self.lanes[laneIndex].input
                            input.requestMediaDataWhenReady(on: self.queue) { [self] in
                                self.drainLane(laneIndex)
                            }
                        }
                        // Immediate post-registration status check in case writer transitioned while registering lanes.
                        if self.writer.status == .failed || self.writer.status == .cancelled {
                            self.fail(CapsoTestSupportError.assetWriterFailed(self.writer.error), cancelWriter: false)
                        }
                    }
                }
            } onCancel: {
                queue.async {
                    self.fail(CancellationError(), cancelWriter: true)
                }
            }
        }

        private func drainLane(_ laneIndex: Int) {
            guard !didResume, !laneFinished[laneIndex] else { return }
            if writer.status == .failed || writer.status == .cancelled {
                fail(CapsoTestSupportError.assetWriterFailed(writer.error), cancelWriter: false)
                return
            }
            do {
                let isDone = try lanes[laneIndex].drainReady()
                if isDone, !laneFinished[laneIndex], !didResume {
                    laneFinished[laneIndex] = true
                    lanes[laneIndex].input.markAsFinished()
                    remaining -= 1
                    if remaining == 0 {
                        finishSuccess()
                    }
                }
            } catch {
                fail(error, cancelWriter: true)
            }
        }

        private func finishSuccess() {
            guard !didResume else { return }
            didResume = true
            statusObservation?.invalidate()
            statusObservation = nil
            let cont = continuation
            continuation = nil
            cont?.resume(returning: ())
        }

        private func fail(_ error: any Error, cancelWriter: Bool) {
            guard !didResume else { return }
            didResume = true
            statusObservation?.invalidate()
            statusObservation = nil
            for idx in lanes.indices where !laneFinished[idx] {
                laneFinished[idx] = true
                lanes[idx].input.markAsFinished()
            }
            if cancelWriter, writer.status == .writing {
                writer.cancelWriting()
            }
            if let cont = continuation {
                continuation = nil
                cont.resume(throwing: error)
            } else {
                pendingError = error
            }
        }
    }

    let pump = LanePump(writer: writer, label: label, lanes: lanes)
    try await pump.run()
}

/// Writes an H.264 `.mov` repeating a custom-drawn `CVPixelBuffer` for `frameCount` frames at `fps`
/// using event-driven `requestMediaDataWhenReady(on:)` (zero polling sleeps).
@discardableResult
func makeCustomPixelBufferVideo(
    url: URL,
    width: Int,
    height: Int,
    fps: Int32 = 30,
    frameCount: Int,
    transform: CGAffineTransform = .identity,
    pixelBuffer: CVPixelBuffer
) async throws -> URL {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ])
    videoInput.expectsMediaDataInRealTime = false
    videoInput.transform = transform
    guard writer.canAdd(videoInput) else {
        throw CapsoTestSupportError.assetWriterSetupFailed("Cannot add video input")
    }
    writer.add(videoInput)

    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoInput,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
    )

    guard writer.startWriting() else {
        throw CapsoTestSupportError.assetWriterFailed(writer.error)
    }
    writer.startSession(atSourceTime: .zero)

    var index = 0
    try await runAssetWriterLanes(
        writer: writer,
        label: "com.capso.exportkit.custom-video-pump",
        lanes: [
            AssetWriterLane(input: videoInput) {
                while videoInput.isReadyForMoreMediaData {
                    if index >= frameCount { return true }
                    let pts = CMTime(value: CMTimeValue(index), timescale: fps)
                    index += 1
                    guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                        throw CapsoTestSupportError.assetWriterFailed(writer.error)
                    }
                }
                return false
            },
        ]
    )

    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: fps))
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw CapsoTestSupportError.assetWriterFailed(writer.error)
    }
    return url
}

/// Writes an H.264 `.mov` with audio tracks tagged via `AVMetadataIdentifier.commonIdentifierTitle`,
/// reusing `CapsoTestSupport.makeBGRAPixelBuffer` and `CapsoTestSupport.makeAudioSampleBuffer`
/// with event-driven `requestMediaDataWhenReady(on:)`.
@discardableResult
func makeTitledToneVideo(
    url: URL,
    width: Int = 160,
    height: Int = 120,
    durationSeconds: Double = 1.0,
    fps: Int32 = 30,
    color: TestRGBA = TestRGBA(r: 200, g: 80, b: 40),
    trackAmplitudes: [Float],
    trackFrequencies: [Double] = [440, 880],
    trackTitles: [String?]
) async throws -> URL {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ])
    videoInput.expectsMediaDataInRealTime = false
    guard writer.canAdd(videoInput) else {
        throw CapsoTestSupportError.assetWriterSetupFailed("Cannot add video input")
    }
    writer.add(videoInput)

    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoInput,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
    )

    let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ]
    var audioInputs: [AVAssetWriterInput] = []
    for idx in trackAmplitudes.indices {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = false
        if idx < trackTitles.count, let title = trackTitles[idx] {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierTitle
            item.value = title as NSString
            input.metadata = [item]
        }
        guard writer.canAdd(input) else {
            throw CapsoTestSupportError.assetWriterSetupFailed("Cannot add audio input \(idx)")
        }
        writer.add(input)
        audioInputs.append(input)
    }

    guard writer.startWriting() else {
        throw CapsoTestSupportError.assetWriterFailed(writer.error)
    }
    writer.startSession(atSourceTime: .zero)

    let pixelBuffer = try makeBGRAPixelBuffer(width: width, height: height, fill: color)
    let frameCount = max(2, Int((Double(fps) * durationSeconds).rounded()))
    let totalAudioFrames = Int((48_000.0 * durationSeconds).rounded())

    var videoIndex = 0
    var lanes: [AssetWriterLane] = [
        AssetWriterLane(input: videoInput) {
            while videoInput.isReadyForMoreMediaData {
                if videoIndex >= frameCount { return true }
                let pts = CMTime(value: CMTimeValue(videoIndex), timescale: fps)
                videoIndex += 1
                guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                    throw CapsoTestSupportError.assetWriterFailed(writer.error)
                }
            }
            return false
        },
    ]

    for idx in audioInputs.indices {
        let input = audioInputs[idx]
        let amp = trackAmplitudes[idx]
        let freq = idx < trackFrequencies.count ? trackFrequencies[idx] : 440.0
        var written = 0
        lanes.append(AssetWriterLane(input: input) {
            while input.isReadyForMoreMediaData {
                if written >= totalAudioFrames { return true }
                let frames = min(1024, totalAudioFrames - written)
                let pts = CMTime(value: CMTimeValue(written), timescale: 48_000)
                let startFrame = written
                written += frames
                let sb = try makeAudioSampleBuffer(
                    sampleRate: 48_000,
                    channels: 2,
                    frameCount: frames,
                    pts: pts,
                    value: { frameIndex, _ in
                        let t = Double(startFrame + frameIndex) / 48_000.0
                        return amp * Float(sin(2.0 * Double.pi * freq * t))
                    },
                    interleaved: true
                )
                guard input.append(sb) else {
                    throw CapsoTestSupportError.assetWriterFailed(writer.error)
                }
            }
            return false
        })
    }

    try await runAssetWriterLanes(
        writer: writer,
        label: "com.capso.exportkit.titled-tone-pump",
        lanes: lanes
    )

    writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw CapsoTestSupportError.assetWriterFailed(writer.error)
    }
    return url
}
