import Accelerate
import Foundation

/// One row per possible offset along the scroll axis. Horizontal strips are
/// transposed on input, so both directions have exactly the same safety rules.
struct BlurFollowMatcher {
    private let width: Int
    private let height: Int
    private let template: BlurTemplate
    private var previous: [UInt8] = []
    private var position: Int?
    private var lostSpan: Range<Int>?
    private var uncertainty = 0
    private var lead = 0
    private(set) var ambiguous = false
    private(set) var matchedRow: Int?

    init(reference: [UInt8], width: Int) {
        self.width = width
        height = reference.count / width
        template = BlurTemplate(reference)
    }

    mutating func process(_ pixels: [UInt8], time: Double) -> BlurFollowTrack.Frame {
        let length = pixels.count / width
        defer { previous = pixels }
        matchedRow = nil
        if ambiguous { return .init(time: time, span: 0..<length, state: .unknown) }
        let match = template.search(pixels, step: width)
        if match.duplicate { ambiguous = true }
        if let y = match.row {
            let span = max(0, y - 2)..<min(length, y + height + 2)
            if let lostSpan, !lostSpan.contains(y..<(y + height)) {
                ambiguous = true
                return .init(time: time, span: 0..<length, state: .unknown)
            }
            position = y
            matchedRow = y
            lostSpan = nil
            uncertainty = 0
            lead = 0
            return .init(time: time, span: span, state: .visible)
        }

        if !match.duplicate, let y = position,
           let motion = movement(in: pixels, near: y..<(y + height)) {
            let next = y + motion.delta
            // Allow another step in the direction of travel. Accumulate rounding
            // error and dissent even across a reversal; never extrapolate offscreen.
            // Small displacements can also be local animation. Include the
            // stationary position in the uncertainty budget for those steps.
            let small = abs(motion.delta) <= height / 4
            if motion.delta != 0 { lead = small ? 0 : motion.delta }
            uncertainty = min(length, uncertainty + motion.extra + (small ? abs(motion.delta) : 0))
            let margin = height / 4 + 4 + uncertainty
            let lo = next - margin + min(0, lead)
            let hi = next + height + margin + max(0, lead)
            if lo >= 0 && hi <= length {
                position = next
                lostSpan = lo..<hi
                return .init(time: time, span: lo..<hi, state: .lost)
            }
        }
        position = nil
        lostSpan = nil
        return .init(time: time, span: 0..<length, state: .unknown)
    }

    /// Only changed, textured rows near the target vote. A row with multiple
    /// destinations provides no evidence for any of them.
    private func movement(in pixels: [UInt8], near span: Range<Int>) -> (delta: Int, extra: Int)? {
        let length = pixels.count / width
        let radius = 3 * height
        let lo = max(0, span.lowerBound - radius)
        let hi = min(length, span.upperBound + radius)
        var votes: [Int: Int] = [:]
        var changed = 0, total = 0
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
            votes[offset, default: 0] += 1
            total += 1
        }
        if changed == 0 { return (0, 0) }
        // Require at least eight independently located rows and an 80% majority.
        // A tiny patch in an otherwise replaced view is not a scroll estimate.
        guard let best = votes.max(by: { $0.value < $1.value }),
              best.value >= 8, best.value * 5 >= total * 4, best.value * 8 >= changed else { return nil }
        let dissent = votes.keys.map { abs($0 - best.key) }.max() ?? 0
        return (best.key, 2 + dissent)
    }
}

/// Normalized correlation detects a second copy even after a background change
/// or contrast inversion. Only a positive, pixel-consistent match may narrow a mask.
private struct BlurTemplate {
    private let reference: [UInt8]
    private let contrast: Int
    private let threshold = 0.9
    private struct Block {
        let range: Range<Int>
        let sum: Double
        let squares: Double
        var energy: Double { squares - sum * sum / Double(range.count) }
    }
    private let blocks: [Block]
    private let samples: [Float]
    private let allowedError: Double

    init(_ reference: [UInt8]) {
        self.reference = reference
        contrast = Int(reference.max()!) - Int(reference.min()!)
        let values = reference.map { Float($0) - 128 }
        samples = values
        // At most 1024 signed bytes per block: sums and dot products are exact
        // in Float. Evaluate high-contrast blocks first to reject blank rows early.
        var parts: [Block] = []
        for i in stride(from: 0, to: reference.count, by: 1024) {
            let range = i..<min(i + 1024, reference.count)
            let sum = values[range].reduce(0, +)
            let squares = values[range].reduce(Float.zero) { $0 + $1 * $1 }
            parts.append(Block(range: range, sum: Double(sum), squares: Double(squares)))
        }
        blocks = parts.sorted { $0.energy > $1.energy }
        let sum = parts.reduce(0.0) { $0 + $1.sum }
        let squares = parts.reduce(0.0) { $0 + $1.squares }
        let variance = squares - sum * sum / Double(reference.count)
        allowedError = variance * (1 - threshold * threshold)
    }

    func search(_ pixels: [UInt8], step: Int) -> (row: Int?, duplicate: Bool) {
        guard contrast > 32 else { return (nil, false) }
        var match: Int?, peak: Int?
        var best = 0.0
        var values = vDSP.integerToFloatingPoint(pixels, floatingPointType: Float.self)
        vDSP.add(-128, values, result: &values)
        return values.withUnsafeBufferPointer { buffer in
            for offset in stride(from: 0, through: pixels.count - reference.count, by: step) {
                if Task.isCancelled { return (nil, false) }
                let score = similarity(buffer.baseAddress! + offset)
                guard abs(score) >= threshold else { continue }
                let y = offset / step
                if let peak, y - peak > 2 { return (nil, true) }
                if peak == nil { peak = y }
                if score > best && unchanged(pixels, offset: offset, score: score) {
                    match = y
                    best = score
                }
            }
            return (match, false)
        }
    }

    private func similarity(_ candidate: UnsafePointer<Float>) -> Double {
        samples.withUnsafeBufferPointer { template in
            var n = 0.0, x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
            for block in blocks {
                let offset = block.range.lowerBound
                let count = vDSP_Length(block.range.count)
                var sum: Float = 0, square: Float = 0, dot: Float = 0
                vDSP_sve(candidate + offset, 1, &sum, count)
                vDSP_svesq(candidate + offset, 1, &square, count)
                vDSP_dotpr(candidate + offset, 1, template.baseAddress! + offset, 1, &dot, count)
                n += Double(count)
                x += block.sum
                xx += block.squares
                y += Double(sum)
                yy += Double(square)
                xy += Double(dot)

                // The best affine fit has squared error (1-r²) * template energy.
                // Error on a subset is a lower bound for the full fit. Pruning
                // here preserves both positive and inverted matches.
                let vx = xx - x * x / n
                let vy = yy - y * y / n
                let covariance = xy - x * y / n
                if vx > allowedError + 1e-6,
                   vy <= 0 || covariance * covariance < (vx - allowedError - 1e-6) * vy { return 0 }
            }
            let product = (xx - x * x / n) * (yy - y * y / n)
            return product > 0 ? (xy - x * y / n) / sqrt(product) : 0
        }
    }

    private func unchanged(_ pixels: [UInt8], offset: Int, score: Double) -> Bool {
        let limit = contrast / (score >= 0.998 ? 3 : 5)
        var error = 0
        for i in reference.indices {
            let delta = abs(Int(reference[i]) - Int(pixels[offset + i]))
            if delta > limit { return false }
            error += delta
        }
        return error <= reference.count * min(6, contrast / 12)
    }
}
