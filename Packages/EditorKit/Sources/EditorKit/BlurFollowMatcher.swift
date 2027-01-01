import Foundation

/// One row per possible offset along the scroll axis. Horizontal strips are
/// transposed on input, so both directions have exactly the same safety rules.
struct BlurFollowMatcher {
    private let width: Int
    private let height: Int
    private let reference: [UInt8]
    private let probes: [Int]
    private var previous: [UInt8] = []
    private var lastSeen: Range<Int>?
    private var travel = 0

    init(reference: [UInt8], width: Int) {
        self.reference = reference
        self.width = width
        height = reference.count / width
        // Probe contrasting pixels throughout the template to skip blank rows.
        // A probe can only reject a position, never authorize a narrow mask.
        var probes: [Int] = []
        let step = max(1, reference.count / 16)
        for start in stride(from: 0, to: reference.count, by: step) {
            let range = start..<min(reference.count, start + step)
            let dark = range.min { reference[$0] < reference[$1] }!
            let light = range.max { reference[$0] < reference[$1] }!
            if Int(reference[light]) - Int(reference[dark]) > 32 {
                probes += [dark, light]
            }
        }
        self.probes = probes
    }

    mutating func process(_ pixels: [UInt8], time: Double) -> BlurFollowTrack.Frame {
        let length = pixels.count / width
        defer { previous = pixels }

        if let y = uniqueMatch(in: pixels) {
            travel = 0
            let span = max(0, y - 2)..<min(length, y + height + 2)
            lastSeen = span
            return .init(time: time, span: span, state: .visible)
        }

        guard let lastSeen, let distance = movement(in: pixels, near: lastSeen) else {
            // Once continuity breaks, only a fresh unique match may narrow the mask.
            self.lastSeen = nil
            return .init(time: time, span: 0..<length, state: .unknown)
        }
        travel = min(length, travel + distance)
        let reach = height + travel
        let span = max(0, lastSeen.lowerBound - reach)..<min(length, lastSeen.upperBound + reach)
        return .init(time: time, span: span, state: .lost)
    }

    private func uniqueMatch(in pixels: [UInt8]) -> Int? {
        guard !probes.isEmpty else { return nil }
        var match: Int?
        var peak: Int?
        for y in 0...(pixels.count / width - height) {
            let offset = y * width
            var misses = 0
            for index in probes {
                if abs(Int(reference[index]) - Int(pixels[offset + index])) > 48 {
                    misses += 1
                    if misses > probes.count / 4 { break }
                }
            }
            guard misses <= probes.count / 4 else { continue }
            if Task.isCancelled { return nil }
            let candidate = similarity(pixels, offset: offset)
            guard candidate.score >= 0.9 else { continue }
            // Adjacent peaks can be the same rasterized text. Distinct matches
            // or a changed glyph, pointer or background are never trusted.
            if let peak, y - peak > 2 { return nil }
            if peak == nil { peak = y }
            if candidate.unchanged { match = y }
        }
        return match
    }

    private func similarity(_ pixels: [UInt8], offset: Int) -> (score: Double, unchanged: Bool) {
        var x = 0, y = 0, xx = 0, yy = 0, xy = 0, error = 0, peak = 0
        for i in reference.indices {
            let a = Int(reference[i]), b = Int(pixels[offset + i])
            x += a
            y += b
            xx += a * a
            yy += b * b
            xy += a * b
            let difference = abs(a - b)
            error += difference
            peak = max(peak, difference)
        }
        let n = Double(reference.count)
        let covariance = Double(xy) - Double(x) * Double(y) / n
        let varianceX = Double(xx) - Double(x) * Double(x) / n
        let varianceY = Double(yy) - Double(y) * Double(y) / n
        guard varianceX > 0, varianceY > 0 else { return (0, false) }
        let score = covariance / sqrt(varianceX * varianceY)
        // An isolated compression edge can have a large residual on an otherwise
        // nearly identical frame. Reject local substitutions even on a long label.
        let sameEdges = peak <= 48 || (peak <= 64 && score >= 0.998)
        return (score, sameEdges && error <= reference.count * 6)
    }

    /// Only changed, textured rows next to the protected content vote. Stationary
    /// headers cannot outvote scrolling text. Reject conflicting or repeated offsets.
    private func movement(in pixels: [UInt8], near span: Range<Int>) -> Int? {
        let length = pixels.count / width
        let radius = 2 * height + travel
        let lo = max(0, span.lowerBound - radius)
        let hi = min(length, span.upperBound + radius)
        var votes = 0, changed = 0
        var displacement: Int?
        for row in lo..<hi {
            if Task.isCancelled { return nil }
            let start = row * width
            var delta = 0, dark = start, light = start
            for i in start..<(start + width) {
                delta = max(delta, abs(Int(previous[i]) - Int(pixels[i])))
                if previous[i] < previous[dark] { dark = i }
                if previous[i] > previous[light] { light = i }
            }
            guard delta > 16 else { continue }
            changed += 1
            guard Int(previous[light]) - Int(previous[dark]) > 48 else { continue }
            var offset: Int?
            for destination in 0..<length {
                let shift = (destination - row) * width
                guard abs(Int(previous[dark]) - Int(pixels[dark + shift])) <= 16,
                      abs(Int(previous[light]) - Int(pixels[light + shift])) <= 16 else { continue }
                var error = 0
                for i in start..<(start + width) {
                    error += abs(Int(previous[i]) - Int(pixels[i + shift]))
                    if error > width * 4 { break }
                }
                guard error <= width * 4 else { continue }
                if offset != nil { offset = nil; break }
                offset = destination - row
            }
            guard let offset, offset != 0 else { continue }
            if let displacement, displacement != offset { return nil }
            displacement = offset
            votes += 1
        }
        if changed == 0 && previous == pixels { return 0 }
        guard let displacement, votes >= 4, votes * 4 >= changed else { return nil }
        return abs(displacement) + 2
    }
}
