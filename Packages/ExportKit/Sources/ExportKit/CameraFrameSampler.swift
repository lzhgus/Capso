import AVFoundation
import CoreImage
import os

/// Reads the camera video alongside an export, one frame per requested source time.
///
/// Requests mostly move forward, so frames are decoded in order and only the latest few
/// are kept. Going further back, or far ahead across a cut, restarts the reader.
final class CameraFrameSampler: Sendable {
    private struct Frame {
        let time: TimeInterval
        let image: CIImage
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

    private let asset: AVURLAsset
    private let transform: CGAffineTransform
    private let duration: TimeInterval
    private let state: OSAllocatedUnfairLock<State>

    init(url: URL) async throws {
        asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.frameExtractionFailed
        }
        state = OSAllocatedUnfairLock(uncheckedState: State(track: track))
        duration = try await asset.load(.duration).seconds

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
            return state.recent.last { $0.time <= time }?.image
        }
    }

    private func start(at time: TimeInterval, _ state: inout State) throws {
        state.reader?.cancelReading()
        state = State(track: state.track)
        state.readerStart = time
        state.isFinished = true

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: state.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.alwaysCopiesSampleData = false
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
                state.upcoming = nextFrame(from: state.output)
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
            let image = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: transform)
            return Frame(time: time, image: image.transformed(
                by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
            ))
        }
        return nil
    }
}
