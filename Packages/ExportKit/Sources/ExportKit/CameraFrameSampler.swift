import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import os

/// Reads the camera video alongside an export, one frame per requested source time.
///
/// Requests mostly move forward, so frames are decoded in order and only the latest few
/// are kept. Going further back, or far ahead across a cut, restarts the reader.
final class CameraFrameSampler: Sendable {
    private struct Frame {
        let time: TimeInterval
        let pixelBuffer: CVPixelBuffer
        var cachedImage: CIImage?
    }

    private struct State {
        let track: AVAssetTrack
        var reader: AVAssetReader?
        var output: AVAssetReaderTrackOutput?
        var readerStart: TimeInterval = 0
        /// The latest frames up to the last requested time, oldest first.
        var recent: [Frame] = []
        /// Decoded, but not due yet.
        var upcoming: Frame?
        var hasDroppedFrames = false
        var isFinished = false
    }

    /// Requested times come from rounded composition times.
    private static let tolerance: TimeInterval = 0.002
    private static let cacheSize = 4
    /// Decoding through a shorter stretch is quicker than starting over.
    private static let maxForwardDecode: TimeInterval = 5
    /// Restarts begin early, so that the frame on screen at the requested time is included.
    private static let preroll: TimeInterval = 1

    private static let rec709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709)

    private let asset: AVURLAsset
    private let transform: CGAffineTransform
    private let duration: TimeInterval
    private let hasExplicitColorPrimaries: Bool
    private let state: OSAllocatedUnfairLock<State>

    init(url: URL) async throws {
        asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }
        state = OSAllocatedUnfairLock(uncheckedState: State(track: track))
        duration = try await asset.load(.duration).seconds
        if let desc = (try? await track.load(.formatDescriptions))?.first {
            hasExplicitColorPrimaries = CMFormatDescriptionGetExtension(
                desc,
                extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
            ) != nil
        } else {
            hasExplicitColorPrimaries = false
        }

        // Track transforms are y-down, Core Image is y-up.
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        transform = flip.concatenating(try await track.load(.preferredTransform)).concatenating(flip)
        try state.withLockUnchecked { try start(at: 0, &$0) }
    }

    deinit {
        state.withLockUnchecked { $0.reader?.cancelReading() }
    }

    /// The frame on screen at `sourceTime`. The last one stays once the camera video has ended.
    func frame(at sourceTime: TimeInterval) -> CIImage? {
        state.withLockUnchecked { state in
            let time = sourceTime + Self.tolerance
            let restartTime = max(0, min(time, duration) - Self.preroll)

            let isBehind = state.recent.first.map { time < $0.time } ?? false
            if isBehind, state.hasDroppedFrames || state.readerStart > 0 {
                try? start(at: restartTime, &state)
            } else if !state.isFinished, (state.upcoming?.time ?? 0) <= time,
                      restartTime - (state.recent.last?.time ?? state.readerStart) > Self.maxForwardDecode {
                try? start(at: restartTime, &state)
            }

            advance(to: time, &state)
            if state.recent.isEmpty, state.readerStart > 0 {
                // No frame arrived during the preroll; the one on screen is older.
                try? start(at: 0, &state)
                advance(to: time, &state)
            }
            guard let index = state.recent.lastIndex(where: { $0.time <= time }) else { return nil }
            if let existing = state.recent[index].cachedImage {
                return existing
            }
            let image = makeOrientedImage(from: state.recent[index].pixelBuffer)
            state.recent[index].cachedImage = image
            return image
        }
    }

    private func makeOrientedImage(from pixelBuffer: CVPixelBuffer) -> CIImage {
        // Untagged SD NV12 buffers otherwise default to NTSC SMPTE-C primaries in CoreImage,
        // shifting pure green toward yellow/red compared to Rec. 709 composition rendering.
        let base: CIImage
        if !hasExplicitColorPrimaries, let rec709 = Self.rec709ColorSpace {
            base = CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: rec709])
        } else {
            base = CIImage(cvPixelBuffer: pixelBuffer)
        }
        if transform.isIdentity {
            let origin = base.extent.origin
            return origin == .zero ? base : base.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }
        let oriented = base.transformed(by: transform)
        let origin = oriented.extent.origin
        return origin == .zero ? oriented : oriented.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
    }

    private func start(at time: TimeInterval, _ state: inout State) throws {
        state.reader?.cancelReading()
        state = State(track: state.track)
        state.readerStart = time
        state.isFinished = true

        let reader = try AVAssetReader(asset: asset)
        // Native NV12 (420YpCbCr8BiPlanarVideoRange) avoids VTPixelTransfer YUV->BGRA conversion
        // and cuts camera decode memory bandwidth by 2.67x; CoreImage samples NV12 directly on GPU.
        let output = AVAssetReaderTrackOutput(track: state.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        // Always copy decoded NV12 surfaces out of the VideoToolbox decoder pool because up to
        // `cacheSize` (4) recent + 1 upcoming frames stay cached; pinning 5 hardware decoder
        // surfaces can starve/deadlock VideoToolbox.
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else { throw ExportError.frameExtractionFailed }
        reader.add(output)
        if time > 0 {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: time, preferredTimescale: 600), duration: .positiveInfinity
            )
        }
        guard reader.startReading() else { throw reader.error ?? ExportError.frameExtractionFailed }
        state.reader = reader
        state.output = output
        state.isFinished = false
    }

    private func advance(to time: TimeInterval, _ state: inout State) {
        while true {
            if state.upcoming == nil, !state.isFinished {
                state.upcoming = autoreleasepool { nextFrame(from: state.output) }
                state.isFinished = state.upcoming == nil
            }
            guard let frame = state.upcoming, frame.time <= time else { return }
            state.upcoming = nil
            state.recent.append(frame)
            if state.recent.count > Self.cacheSize {
                state.recent.removeFirst()
                state.hasDroppedFrames = true
            }
        }
    }

    private func nextFrame(from output: AVAssetReaderTrackOutput?) -> Frame? {
        while let sample = output?.copyNextSampleBuffer() {
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard time.isFinite, let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            return Frame(time: time, pixelBuffer: pixelBuffer, cachedImage: nil)
        }
        return nil
    }
}
