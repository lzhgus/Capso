import AVFoundation
@preconcurrency import ScreenCaptureKit

public struct SubtitleScreenSelection: Sendable {
    public let captureRect: CGRect
    public let firstFrame: CGImage?

    public init(rect: CGRect, screenSize: CGSize, frozenImage: CGImage?) throws {
        let selection = rect.intersection(CGRect(origin: .zero, size: screenSize))
        guard selection.width >= 2, selection.height >= 2 else { throw SubtitleStack.Failure.invalidFrame }
        if let frozenImage {
            let crop = CaptureDisplayGeometry.frozenImageCropRect(
                screenLocalRect: selection, screenSize: screenSize,
                imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
            )
            guard let image = frozenImage.cropping(to: crop) else { throw SubtitleStack.Failure.invalidFrame }
            firstFrame = image
            // The selection can land between pixels when a preset constrains its aspect ratio.
            captureRect = crop.applying(CGAffineTransform(
                scaleX: screenSize.width / CGFloat(frozenImage.width),
                y: screenSize.height / CGFloat(frozenImage.height)
            ))
        } else {
            firstFrame = nil
            captureRect = ScrollCaptureGeometry.topLeftCaptureRect(
                screenLocalSelection: selection, screenHeight: screenSize.height
            )
        }
    }
}

@MainActor
public struct SubtitleSource {
    /// Live captures have no timeline. File captures use the original, oriented pixels.
    public let duration: TimeInterval?
    private let frameInterval: TimeInterval
    private var stepBySample: ((TimeInterval, Int) -> TimeInterval?)?
    public private(set) var videoAsset: AVURLAsset?
    public private(set) var videoStart: CMTime = .zero
    let frame: @MainActor (TimeInterval) async throws -> CGImage
    var scanVideo: (
        @MainActor (
            _ start: TimeInterval,
            _ duration: TimeInterval,
            _ body: @MainActor (TimeInterval, CGImage) async throws -> Bool
        ) async throws -> Void
    )?

    public init(
        duration: TimeInterval?, frameInterval: TimeInterval,
        frame: @escaping @MainActor (TimeInterval) async throws -> CGImage
    ) {
        self.duration = duration
        self.frameInterval = frameInterval
        self.frame = frame
    }

    public func steppedTime(from time: TimeInterval, by direction: Int) -> TimeInterval? {
        guard let duration, frameInterval > 0 else { return nil }
        if let target = stepBySample?(time, direction) {
            return min(duration, max(0, target))
        }
        // Include frame starts rounded just below an integer and exclude the end boundary.
        let current = min((time / frameInterval).nextUp, (duration / frameInterval).nextDown).rounded(.down)
        return max(0, min(duration, (current + Double(direction)) * frameInterval))
    }

    public static func screen(displayID: CGDirectDisplayID, selection: SubtitleScreenSelection) -> Self {
        let rect = selection.captureRect
        let pixelSize = selection.firstFrame.map { CGSize(width: $0.width, height: $0.height) }
        var cachedFilter: SCContentFilter?
        return Self(duration: nil, frameInterval: 0) { _ in
            let filter: SCContentFilter
            if let cachedFilter {
                filter = cachedFilter
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    throw CaptureError.noDisplayFound
                }
                // Exclude the toolbar and any preview opened later over the player.
                let capso = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                filter = SCContentFilter(display: display, excludingApplications: capso, exceptingWindows: [])
                if !capso.isEmpty { cachedFilter = filter }
            }
            let config = SCStreamConfiguration()
            config.captureResolution = .best
            config.showsCursor = false
            config.sourceRect = rect
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(pixelSize?.width ?? (rect.width * scale).rounded())
            config.height = Int(pixelSize?.height ?? (rect.height * scale).rounded())
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
    }

    public static func video(url: URL) async throws -> Self {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // An audio lead-in or tail can extend beyond the frames AVFoundation can decode.
        let segments = try await track.load(.segments).filter { !$0.isEmpty }
        let trackRange = try await track.load(.timeRange)
        let start = segments.first?.timeMapping.target.start ?? trackRange.start
        let end = segments.last?.timeMapping.target.end ?? trackRange.end
        let duration = (end - start).seconds
        guard duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let fps = try await track.load(.nominalFrameRate)
        let scale = max(1, try await track.load(.naturalTimeScale))
        let timeScale = scale * max(1, 60_000 / scale)
        func timestamp(_ seconds: TimeInterval) -> CMTime {
            let offset = CMTime(seconds: seconds, preferredTimescale: timeScale)
            return min(start + offset, end - CMTime(value: 1, timescale: timeScale))
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        func singleFrame(at time: CMTime) async throws -> CGImage {
            var frames = generator.images(for: [time])
            guard let result = await frames.next() else { throw CocoaError(.fileReadCorruptFile) }
            return try result.image
        }
        var source = Self(duration: duration, frameInterval: fps > 0 ? 1 / Double(fps) : 1 / 30) { seconds in
            try await singleFrame(at: timestamp(seconds))
        }
        source.videoAsset = asset
        source.videoStart = start
        source.scanVideo = { startSeconds, totalDuration, body in
            // Request sorted chunks so AVAssetImageGenerator decodes sequentially
            // within each GOP instead of re-seeking from keyframes per 1/3s sample,
            // while keeping only one decoded frame in memory at a time.
            let chunkSize = 30
            var sample = 0
            var reachedEnd = false
            while !reachedEnd {
                try Task.checkCancellation()
                var times: [TimeInterval] = []
                var cmTimes: [CMTime] = []
                times.reserveCapacity(chunkSize)
                cmTimes.reserveCapacity(chunkSize)
                for _ in 0..<chunkSize {
                    let time = min(totalDuration, startSeconds + Double(sample) / 3)
                    times.append(time)
                    cmTimes.append(timestamp(time))
                    if time >= totalDuration {
                        reachedEnd = true
                        break
                    }
                    sample += 1
                }
                var index = 0
                for await result in generator.images(for: cmTimes) {
                    try Task.checkCancellation()
                    let image: CGImage
                    do {
                        image = try result.image
                    } catch let error as AVError where error.code == .decodeFailed {
                        // A batch can fail when two timestamps land on the same video frame.
                        image = try await singleFrame(at: result.requestedTime)
                    }
                    let sampleTime = times[min(index, times.count - 1)]
                    index += 1
                    if !(try await body(sampleTime, image)) {
                        return
                    }
                }
            }
        }
        if try await track.load(.canProvideSampleCursors) {
            // Sample cursors use media timestamps, which may differ from the movie's
            // presentation timeline due to edits and reordered frames.
            source.stepBySample = { seconds, direction in
                let time = timestamp(seconds)
                guard let mapping = segments.first(where: { $0.timeMapping.target.containsTime(time) })?.timeMapping
                else { return nil }
                let media = CMTimeMapTimeFromRangeToRange(time, fromRange: mapping.target, toRange: mapping.source)
                guard let cursor = track.makeSampleCursor(presentationTimeStamp: media) else { return nil }
                if cursor.stepInPresentationOrder(byCount: Int64(direction)) == 0 {
                    return direction < 0 ? 0 : duration
                }
                let next = CMTimeMapTimeFromRangeToRange(
                    cursor.presentationTimeStamp, fromRange: mapping.source, toRange: mapping.target
                )
                return (next - start).seconds
            }
        }
        return source
    }
}
