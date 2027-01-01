import AVFoundation

public enum BlurFollowAnalyzer {
    public enum Failure: Error { case invalidRegion, unreadableVideo }

    /// The caller keeps its fixed blur until this returns a complete track.
    /// Times are unedited source seconds, including the frame used to draw the box.
    public static func analyze(
        source: URL, target: NormalizedRect, axis: BlurFollowTrack.Axis,
        interval: ClosedRange<Double>, referenceTime: Double,
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws -> BlurFollowTrack {
        try Task.checkCancellation()
        guard interval.lowerBound >= 0, interval.upperBound.isFinite, interval.lowerBound < interval.upperBound,
              interval.contains(referenceTime), target.width > 0, target.height > 0,
              target.x >= 0, target.y >= 0, target.x + target.width <= 1, target.y + target.height <= 1
        else { throw Failure.invalidRegion }

        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.preferredTransform) == .identity else { throw Failure.unreadableVideo }
        let size = try await track.load(.naturalSize)
        let strip = try Strip(size: size, target: target, axis: axis)
        let duration = interval.upperBound - interval.lowerBound
        let start = interval.lowerBound
        let end = interval.upperBound
        // A time range starting between samples can skip the held image entirely.
        // Sample cursors address media time, while AVAssetReader uses movie time.
        let edits = try await track.load(.segments).filter { !$0.isEmpty }
        guard edits.count == 1, let mapping = edits.first?.timeMapping,
              mapping.source.duration == mapping.target.duration else { throw Failure.unreadableVideo }
        func sample(at time: Double) throws -> CMTime {
            let requested = CMTime(seconds: time, preferredTimescale: 1_000_000_000)
            let offset = mapping.target.start - mapping.source.start
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: requested - offset)
            else { throw Failure.unreadableVideo }
            // CMTime conversion can truncate a fractional tick. Resolve the boundary
            // in the original timebase, including at the exact start of a frame.
            var current = cursor.presentationTimeStamp + offset
            while current.seconds > time, cursor.stepInPresentationOrder(byCount: -1) == -1 {
                current = cursor.presentationTimeStamp + offset
            }
            while cursor.stepInPresentationOrder(byCount: 1) == 1 {
                let next = cursor.presentationTimeStamp + offset
                if next.seconds > time { break }
                current = next
            }
            return current
        }
        var template: [UInt8] = []
        try read(asset, track, from: sample(at: referenceTime), through: end) { buffer, _ in
            template = try strip.pixels(buffer, referenceOnly: true)
            return false
        }
        guard !template.isEmpty else { throw Failure.unreadableVideo }
        var matcher = BlurFollowMatcher(reference: template, width: strip.columns.count)
        var frames: [BlurFollowTrack.Frame] = []
        try read(asset, track, from: sample(at: start), through: end) { buffer, pts in
            let time = max(start, pts)
            guard time > (frames.last?.time ?? -.infinity) else { throw Failure.unreadableVideo }
            frames.append(matcher.process(try strip.pixels(buffer), time: time))
            progress((time - start) / duration)
            return true
        }
        guard !frames.isEmpty else { throw Failure.unreadableVideo }
        let result = BlurFollowTrack(axis: axis, target: target, interval: interval,
                                     length: strip.length, breadth: strip.breadth, frames: frames)
        try Task.checkCancellation()
        progress(1)
        try Task.checkCancellation()
        return result
    }

    private static func read(_ asset: AVAsset, _ track: AVAssetTrack, from start: CMTime, through end: Double,
                             consume: (CVPixelBuffer, Double) throws -> Bool) throws {
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadableVideo }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        guard reader.startReading() else { throw reader.error ?? Failure.unreadableVideo }
        defer { reader.cancelReading() }
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else {
                    guard reader.status == .completed else { throw reader.error ?? Failure.unreadableVideo }
                    return false
                }
                let pts = sample.presentationTimeStamp.seconds
                guard pts.isFinite, let buffer = sample.imageBuffer else { throw Failure.unreadableVideo }
                guard pts <= end else { return false }
                return try consume(buffer, pts)
            }
            if !more { break }
        }
    }

    struct Strip {
        let vertical: Bool
        let length: Int
        let breadth: Int
        let columns: Range<Int>
        let rows: Range<Int>

        init(size: CGSize, target: NormalizedRect, axis: BlurFollowTrack.Axis) throws {
            vertical = axis == .vertical
            length = Int(vertical ? size.height : size.width)
            breadth = Int(vertical ? size.width : size.height)
            guard (1...65535).contains(length), (1...65535).contains(breadth) else { throw Failure.invalidRegion }
            func bounds(_ start: Double, _ size: Double, _ total: Int) -> Range<Int> {
                let first = Int(floor(start * Double(total)))
                return first..<min(total, Int(ceil((start + size) * Double(total))))
            }
            columns = vertical ? bounds(target.x, target.width, breadth) : bounds(target.y, target.height, breadth)
            rows = vertical ? bounds(target.y, target.height, length) : bounds(target.x, target.width, length)
            guard !columns.isEmpty, !rows.isEmpty else { throw Failure.invalidRegion }
        }

        func pixels(_ buffer: CVPixelBuffer, referenceOnly: Bool = false) throws -> [UInt8] {
            guard CVPixelBufferGetWidth(buffer) == (vertical ? breadth : length),
                  CVPixelBufferGetHeight(buffer) == (vertical ? length : breadth),
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw Failure.unreadableVideo }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self)
            else { throw Failure.unreadableVideo }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let range = referenceOnly ? rows : 0..<length
            return Array(unsafeUninitializedCapacity: range.count * columns.count) { buffer, count in
                for row in range {
                    let dst = buffer.baseAddress! + count
                    if vertical {
                        dst.initialize(from: base + row * stride + columns.lowerBound, count: columns.count)
                    } else {
                        for (index, column) in columns.enumerated() { dst[index] = base[column * stride + row] }
                    }
                    count += columns.count
                }
            }
        }
    }
}
