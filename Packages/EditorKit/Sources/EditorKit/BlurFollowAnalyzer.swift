import AVFoundation

public enum BlurFollowAnalyzer {
    public enum Failure: Error, Equatable {
        case invalidRegion, unreadableVideo
        case noTrackableContent, nonUniqueContent, mixedDirections
    }

    public struct Duplicate: Error, Equatable {
        public let time: Double
        public let rect: NormalizedRect
    }

    /// The caller keeps its fixed blur until this returns a complete track.
    /// Times are unedited source seconds, including the frame used to draw the box.
    public static func analyze(
        source: URL, target: NormalizedRect,
        interval: ClosedRange<Double>, referenceTime: Double,
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws -> BlurFollowTrack {
        do {
            return try await analyzeForEditing(source: source, target: target, interval: interval,
                                               referenceTime: referenceTime, progress: progress)
        } catch is Duplicate {
            throw Failure.nonUniqueContent
        }
    }

    /// Unlike the simple API, reports the competing location when both copies
    /// are visible together. A failed reacquisition has no such evidence.
    public static func analyzeForEditing(
        source: URL, target: NormalizedRect,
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
        var vertical = try Pass(size: size, target: target, axis: .vertical)
        var horizontal = try Pass(size: size, target: target, axis: .horizontal)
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
        try read(asset, track, from: sample(at: referenceTime), through: end) { buffer, _ in
            try vertical.prepare(buffer)
            try horizontal.prepare(buffer)
            return false
        }
        var lastTime = -Double.infinity
        var verifiedReference: Double?
        try read(asset, track, from: sample(at: start), through: end) { buffer, pts in
            let time = max(start, pts)
            guard time > lastTime else { throw Failure.unreadableVideo }
            lastTime = time
            try vertical.process(buffer, time: time)
            try horizontal.process(buffer, time: time)
            // Verify the actual sample held under the user's box, before
            // neighbouring frames or uncertainty can expand it.
            if time <= referenceTime {
                verifiedReference = vertical.atTarget && horizontal.atTarget ? time : nil
            }
            progress((time - start) / duration)
            return true
        }
        try Task.checkCancellation()
        guard lastTime.isFinite else { throw Failure.unreadableVideo }
        guard let verifiedReference else { throw Failure.noTrackableContent }
        guard !vertical.moved || !horizontal.moved else { throw Failure.mixedDirections }
        let best = horizontal.visible > vertical.visible ? horizontal : vertical
        let result = BlurFollowTrack(axis: best.strip.vertical ? .vertical : .horizontal,
                                     target: target, interval: interval, length: best.strip.length,
                                     breadth: best.strip.breadth, frames: best.frames,
                                     referenceTime: verifiedReference)
        progress(1)
        try Task.checkCancellation()
        return result
    }

    struct Pass {
        let strip: Strip
        var matcher: BlurFollowMatcher?
        var frames: [BlurFollowTrack.Frame] = []
        // Keep only a short, byte-bounded window of unrecognized strips.
        // Never retain decoder buffers or grow with the length of the video.
        private var pending: [[UInt8]] = []
        var visible = 0
        var moved = false

        init(size: CGSize, target: NormalizedRect, axis: BlurFollowTrack.Axis) throws {
            strip = try Strip(size: size, target: target, axis: axis)
        }

        var atTarget: Bool { matcher?.matchedRow == strip.rows.lowerBound }

        mutating func prepare(_ buffer: CVPixelBuffer) throws {
            matcher = BlurFollowMatcher(reference: try strip.pixels(buffer, referenceOnly: true),
                                        width: strip.columns.count)
        }

        mutating func process(_ buffer: CVPixelBuffer, time: Double) throws {
            let pixels = try strip.pixels(buffer)
            guard let frame = matcher?.process(pixels, time: time) else { throw Failure.unreadableVideo }
            try Task.checkCancellation()
            // Either axis can reveal a duplicate, even if the other one wins.
            if let (a, b) = matcher?.duplicateRows {
                // The fixed mask stays at the drawn position. Outline the
                // competing copy farther from that position, in source space.
                let origin = strip.rows.lowerBound
                let other = abs(a - origin) > abs(b - origin) ? a : b
                throw Duplicate(time: time, rect: strip.rect(at: other))
            }
            if matcher?.ambiguous == true { throw Failure.nonUniqueContent }
            if frame.state == .unknown {
                let capacity = min(12, 6_000_000 / pixels.count)
                if capacity > 0 {
                    if pending.count == capacity { pending.removeFirst() }
                    pending.append(pixels)
                }
            } else if frame.state == .visible, !pending.isEmpty, var reverse = matcher {
                for (offset, prior) in pending.reversed().enumerated() {
                    try Task.checkCancellation()
                    let i = frames.count - 1 - offset
                    let estimate = reverse.extend(to: prior, time: frames[i].time)
                    guard estimate.state == .lost else { break }
                    frames[i] = estimate
                }
                pending.removeAll(keepingCapacity: true)
            }
            frames.append(frame)
            if let row = matcher?.matchedRow {
                visible += 1
                if abs(row - strip.rows.lowerBound) > 2 { moved = true }
            }
        }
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

        func rect(at row: Int) -> NormalizedRect {
            let start = Double(row) / Double(length)
            let extent = Double(rows.count) / Double(length)
            let cross = Double(columns.lowerBound) / Double(breadth)
            let width = Double(columns.count) / Double(breadth)
            return vertical ? .init(x: cross, y: start, width: width, height: extent)
                            : .init(x: start, y: cross, width: extent, height: width)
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
