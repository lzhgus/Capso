import Foundation

/// Frame offsets in the encoder's interleaved stereo PCM stream. Compute
/// offsets from the actual composition so speed changes cannot move a fade.
struct AudioSeamFade {
    static let sampleRate = 48_000
    static let length = sampleRate / 200
    let joins: [Int]

    init(timeline: CompositionTimeline) {
        joins = zip(timeline.segments, timeline.segments.dropFirst()).compactMap { left, right in
            guard right.sourceStart > left.sourceStart + left.sourceDuration + 1e-9 else { return nil }
            return Int((right.compositionStart * Double(Self.sampleRate)).rounded())
        }
    }

    /// Only buffers touching the five milliseconds on either side need copying.
    func overlapping(start: Int, count: Int) -> ArraySlice<Int> {
        let first = joins.firstIndex { $0 + Self.length > start } ?? joins.endIndex
        let after = joins[first...].firstIndex { $0 - Self.length >= start + count } ?? joins.endIndex
        return joins[first..<after]
    }

    static func apply(to samples: inout [Float], start: Int, joins: ArraySlice<Int>) {
        for join in joins {
            let first = max(start, join - length)
            let after = min(start + samples.count / 2, join + length)
            guard first < after else { continue }
            for frame in first..<after {
                let distance = frame < join ? join - frame - 1 : frame - join
                let gain = Float(distance) / Float(length - 1)
                let offset = (frame - start) * 2
                samples[offset] *= gain
                samples[offset + 1] *= gain
            }
        }
    }
}
