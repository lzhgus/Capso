import Foundation

/// All positions are in source pixels, measured from the top or left of the video.
public struct BlurFollowTrack: Codable, Equatable, Sendable {
    public enum Axis: String, Codable, Sendable { case vertical, horizontal }
    public enum State: UInt8, Sendable { case visible, lost, unknown }

    struct Frame: Equatable, Sendable {
        let time: Double
        let span: Range<Int>
        let state: State
    }

    public let axis: Axis
    public let target: NormalizedRect
    /// The user's original box is meaningful on this source frame, even
    /// after extending a segment or splitting it into several parts.
    public let referenceTime: Double?
    public let start: Double
    public let end: Double
    let length: Int
    private let breadth: Int
    private let changes: [Frame]

    init(axis: Axis, target: NormalizedRect, interval: ClosedRange<Double>,
         length: Int, breadth: Int, frames: [Frame], referenceTime: Double? = nil) {
        self.axis = axis
        self.target = target
        self.referenceTime = referenceTime
        start = interval.lowerBound
        end = interval.upperBound
        self.length = length
        self.breadth = breadth

        // Expand before collapsing runs. A held position has different neighbours
        // on its first and last frame, even in a variable-frame-rate recording.
        var runs: [Frame] = []
        for i in frames.indices {
            let window = frames[max(0, i - 1)...min(i + 1, frames.count - 1)]
            let span = window.reduce(frames[i].span) { $0.covering($1.span) }
            // Neighbours can widen the mask, but only the current sample
            // can be discarded when shortening the segment.
            var state = frames[i].state
            if state == .visible && window.contains(where: { $0.state != .visible }) {
                state = .lost
            }
            if runs.last?.span != span || runs.last?.state != state {
                runs.append(Frame(time: frames[i].time, span: span, state: state))
            }
        }
        changes = runs
    }

    private func change(at time: Double) -> Frame? {
        guard time >= start, time <= end else { return nil }
        var low = 0, high = changes.count
        while low < high {
            let mid = (low + high) / 2
            if changes[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : changes[low - 1]
    }

    public func state(at time: Double) -> State { change(at: time)?.state ?? .unknown }

    /// Coalesce changes of position within each status. Extensions beyond
    /// the analyzed interval have no measurements and use the entire strip.
    public struct Run: Equatable, Sendable {
        public let state: State
        public let range: Range<Double>
        public var duration: Double { range.upperBound - range.lowerBound }
    }

    public func runs(in interval: Range<Double>) -> [Run] {
        var result: [Run] = []
        var cursor = interval.lowerBound
        var state = cursor < end ? self.state(at: cursor) : .unknown
        func transition(at time: Double, to next: State) {
            guard time > cursor, time < interval.upperBound, next != state else { return }
            result.append(Run(state: state, range: cursor..<time))
            state = next
            cursor = time
        }
        for change in changes where change.time > interval.lowerBound && change.time < end {
            if change.time >= interval.upperBound { break }
            transition(at: change.time, to: change.state)
        }
        transition(at: end, to: .unknown)
        if cursor < interval.upperBound {
            result.append(Run(state: state, range: cursor..<interval.upperBound))
        }
        return result
    }

    public func rect(at time: Double, sampleTime: Double, displayTime: Double? = nil) -> NormalizedRect {
        var span = change(at: time)?.span ?? 0..<length
        if sampleTime != time { span = span.covering(change(at: sampleTime)?.span ?? 0..<length) }
        if let displayTime { span = span.covering(change(at: displayTime)?.span ?? 0..<length) }
        return rect(span)
    }

    var strip: NormalizedRect { rect(0..<length) }

    var envelope: NormalizedRect {
        guard let first = changes.first, first.time <= start else { return strip }
        return rect(changes.reduce(first.span) { $0.covering($1.span) })
    }

    func rect(_ span: Range<Int>) -> NormalizedRect {
        let a = Double(span.lowerBound) / Double(length)
        let b = Double(span.count) / Double(length)
        let origin = axis == .vertical ? target.x : target.y
        let size = axis == .vertical ? target.width : target.height
        let margin = 2 / Double(breadth)
        let c = max(0, origin - margin)
        let d = min(1, origin + size + margin) - c
        return axis == .vertical
            ? NormalizedRect(x: c, y: a, width: d, height: b)
            : NormalizedRect(x: a, y: c, width: b, height: d)
    }

    // Fixed-width records keep even pretty-printed projects small. Each record is
    // an exact source PTS (IEEE 754), two UInt16 endpoints (little endian) and state.
    private enum CodingKeys: CodingKey { case axis, target, start, end, length, breadth, records, referenceTime }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(axis, forKey: .axis)
        try c.encode(target, forKey: .target)
        try c.encodeIfPresent(referenceTime, forKey: .referenceTime)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encode(length, forKey: .length)
        try c.encode(breadth, forKey: .breadth)
        var data = Data(capacity: changes.count * 13)
        for change in changes {
            withUnsafeBytes(of: change.time.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(change.span.lowerBound).littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(change.span.upperBound).littleEndian) { data.append(contentsOf: $0) }
            data.append(change.state.rawValue)
        }
        try c.encode(data, forKey: .records)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        axis = try c.decode(Axis.self, forKey: .axis)
        target = try c.decode(NormalizedRect.self, forKey: .target)
        referenceTime = try c.decodeIfPresent(Double.self, forKey: .referenceTime)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        length = try c.decode(Int.self, forKey: .length)
        breadth = try c.decode(Int.self, forKey: .breadth)
        let data = try c.decode(Data.self, forKey: .records)
        let invalid = DecodingError.dataCorruptedError(forKey: .records, in: c, debugDescription: "Invalid blur track")
        guard start >= 0, start <= end, (1...65535).contains(length), breadth > 0,
              target.width > 0, target.height > 0, target == target.clamped(minSize: 0),
              !data.isEmpty, data.count % 13 == 0 else { throw invalid }
        if let referenceTime, !(start...end).contains(referenceTime) { throw invalid }
        var runs: [Frame] = []
        let minimum = (axis == .vertical ? target.height : target.width) * Double(length)
        try data.withUnsafeBytes { [start, end, length] bytes in
            for i in stride(from: 0, to: data.count, by: 13) {
                let time = Double(bitPattern: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self)))
                let lo = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: i + 8, as: UInt16.self)))
                let hi = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: i + 10, as: UInt16.self)))
                guard time >= start, time <= end, time > (runs.last?.time ?? -.infinity),
                      hi > lo, hi <= length, Double(hi - lo) + 1e-8 >= minimum,
                      let state = State(rawValue: bytes[i + 12]),
                      state != .unknown || (lo == 0 && hi == length) else { throw invalid }
                runs.append(Frame(time: time, span: lo..<hi, state: state))
            }
        }
        changes = runs
    }
}

private extension Range where Bound == Int {
    func covering(_ other: Self) -> Self {
        Swift.min(lowerBound, other.lowerBound)..<Swift.max(upperBound, other.upperBound)
    }
}
