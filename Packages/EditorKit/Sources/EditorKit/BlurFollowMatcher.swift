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
    private(set) var duplicateRows: (Int, Int)?
    private(set) var matchedRow: Int?

    init(reference: [UInt8], width: Int) {
        self.width = width
        height = reference.count / width
        template = BlurTemplate(reference)
    }

    mutating func process(_ pixels: [UInt8], time: Double) -> BlurFollowTrack.Frame {
        let length = pixels.count / width
        matchedRow = nil
        if ambiguous { return .init(time: time, span: 0..<length, state: .unknown) }
        let match = template.search(pixels, step: width)
        if let rows = match.copies {
            duplicateRows = rows
            ambiguous = true
        }
        if let y = match.row {
            let span = max(0, y - 2)..<min(length, y + height + 2)
            if let lostSpan, !lostSpan.contains(y..<(y + height)) {
                ambiguous = true
                return .init(time: time, span: 0..<length, state: .unknown)
            }
            previous = pixels
            position = y
            matchedRow = y
            lostSpan = nil
            uncertainty = 0
            lead = 0
            return .init(time: time, span: span, state: .visible)
        }

        return extend(to: pixels, time: time)
    }

    /// Predict only across an unrecognized sample. Reverse traversal uses the
    /// same bounds, uncertainty and stopping conditions as forward traversal.
    mutating func extend(to pixels: [UInt8], time: Double) -> BlurFollowTrack.Frame {
        defer { previous = pixels }
        let length = pixels.count / width
        if !ambiguous, let y = position,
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
        var changedOutside = 0, stationaryOutside = 0
        for row in lo..<hi {
            if Task.isCancelled { return nil }
            let start = row * width
            var delta = 0, dark = start, light = start
            for i in start..<(start + width) {
                delta = max(delta, abs(Int(previous[i]) - Int(pixels[i])))
                if previous[i] < previous[dark] { dark = i }
                if previous[i] > previous[light] { light = i }
            }
            let textured = Int(previous[light]) - Int(previous[dark]) > 48
            if delta > 16 { changed += 1 }
            // Occluding the target can make its own rows match a similar
            // neighbour. Only independent rows can establish page motion.
            guard !span.contains(row), textured else { continue }
            guard delta > 16 else {
                stationaryOutside += 1
                continue
            }
            changedOutside += 1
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
        // A highlight or cursor can change the entire target without scrolling.
        // Require evidence both in the target and in the surrounding list.
        if stationaryOutside > changedOutside, stationaryOutside >= 8, votes.isEmpty,
           follows(pixels, span: span, shift: 0) || follows(pixels, span: span, shift: 0, fromTemplate: true) {
            return (0, 0)
        }
        // Require at least eight independently located rows and an 80% majority.
        // A tiny patch in an otherwise replaced view is not a scroll estimate.
        guard let best = votes.max(by: { $0.value < $1.value }),
              best.value >= 8, best.value * 5 >= total * 4, best.value * 8 >= changed else { return nil }
        let dissent = votes.keys.map { abs($0 - best.key) }.max() ?? 0
        // A pinned header and its scrolling neighbours can disagree. Only
        // translate the centre when the target's own strokes moved too.
        guard follows(pixels, span: span, shift: best.key, fromTemplate: true),
              follows(pixels, span: span, shift: best.key),
              !follows(pixels, span: span, shift: 0),
              !follows(pixels, span: span, shift: 0, fromTemplate: true) else {
            return (0, abs(best.key) + 2 + dissent)
        }
        return (best.key, 2 + dissent)
    }

    /// Compare the positions of strong edges, independently of polarity or
    /// background colour. A cursor may cover a minority of the strokes.
    private func follows(_ pixels: [UInt8], span: Range<Int>, shift: Int, fromTemplate: Bool = false) -> Bool {
        guard span.lowerBound + shift >= 0, span.upperBound + shift <= pixels.count / width else { return false }
        let source = fromTemplate ? template.reference : previous
        let start = fromTemplate ? span.lowerBound * width : 0
        var textured = 0, aligned = 0
        for row in span {
            var edges = 0, retained = 0
            for i in (row * width + 1)..<((row + 1) * width) {
                guard abs(Int(source[i - start]) - Int(source[i - start - 1])) > 48 else { continue }
                edges += 1
                let j = i + shift * width
                if abs(Int(pixels[j]) - Int(pixels[j - 1])) > 32 { retained += 1 }
            }
            guard edges >= 4 else { continue }
            textured += 1
            if retained * 4 >= edges * 3 { aligned += 1 }
        }
        return aligned >= 4 && aligned * 3 >= textured * 2
    }
}

/// Normalized correlation detects a second copy even after a background change
/// or contrast inversion. Only a positive, pixel-consistent match may narrow a mask.
private struct BlurTemplate {
    let reference: [UInt8]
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
    private let pairs: [(dark: Int, light: Int)]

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
        // sameContent permits at most contrast / 3 error per pixel. Two
        // samples further than twice that apart must keep their order after
        // the affine fit. An inverted copy reverses every such pair together.
        var pairs: [(Int, Int)] = []
        for block in blocks.prefix(32) {
            let dark = block.range.min { reference[$0] < reference[$1] }!
            let light = block.range.max { reference[$0] < reference[$1] }!
            if 3 * (Int(reference[light]) - Int(reference[dark])) > 2 * contrast {
                pairs.append((dark, light))
            }
        }
        self.pairs = pairs
        let sum = parts.reduce(0.0) { $0 + $1.sum }
        let squares = parts.reduce(0.0) { $0 + $1.squares }
        let variance = squares - sum * sum / Double(reference.count)
        allowedError = variance * (1 - threshold * threshold)
    }

    func search(_ pixels: [UInt8], step: Int) -> (row: Int?, copies: (Int, Int)?) {
        guard contrast > 32 else { return (nil, nil) }
        // Known limitation: an identical copy can take over if it and the
        // unobstructed target never appear clearly in the same frame.
        // Only separate runs with a pixel-consistent instance in each are duplicates.
        var match: Int?
        var firstCopy: Int?
        var inCopy = false
        var best = 0.0
        var values = vDSP.integerToFloatingPoint(pixels, floatingPointType: Float.self)
        vDSP.add(-128, values, result: &values)
        return values.withUnsafeBufferPointer { buffer in
            for offset in stride(from: 0, through: pixels.count - reference.count, by: step) {
                if Task.isCancelled { return (nil, nil) }
                let candidate = buffer.baseAddress! + offset
                // Once inside a copy, only the full score may end its run.
                // A high-scoring but inexact neighbour can bridge two peaks.
                if !inCopy && !canMatch(candidate) { continue }
                let fit = similarity(candidate)
                let score = fit.score
                guard abs(score) >= threshold else {
                    inCopy = false
                    continue
                }
                let y = offset / step
                let exact = score > 0 && sameContent(candidate, fit: (score, 1, 0))
                if !inCopy, exact || sameContent(candidate, fit: fit) {
                    if let firstCopy { return (nil, (firstCopy, y)) }
                    firstCopy = y
                    inCopy = true
                }
                if exact && score > best {
                    match = y
                    best = score
                }
            }
            return (match, nil)
        }
    }

    private func canMatch(_ candidate: UnsafePointer<Float>) -> Bool {
        var polarity: Float = 0
        for pair in pairs {
            let delta = candidate[pair.light] - candidate[pair.dark]
            if delta == 0 || delta * polarity < 0 { return false }
            polarity = delta
        }
        return true
    }

    private typealias Fit = (score: Double, scale: Double, bias: Double)

    private func similarity(_ candidate: UnsafePointer<Float>) -> Fit {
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
                   vy <= 0 || covariance * covariance < (vx - allowedError - 1e-6) * vy { return (0, 0, 0) }
            }
            let variance = yy - y * y / n
            let product = (xx - x * x / n) * variance
            guard product > 0 else { return (0, 0, 0) }
            let covariance = xy - x * y / n
            let scale = covariance / variance
            return (covariance / sqrt(product), scale, (x - scale * y) / n)
        }
    }

    // Fit the candidate to the reference, including inversions. A single
    // changed glyph must fail even when the rest of the line correlates well.
    private func sameContent(_ candidate: UnsafePointer<Float>, fit: Fit) -> Bool {
        let limit = Double(contrast) / (abs(fit.score) >= 0.998 ? 3 : 5)
        var error = 0.0
        for i in samples.indices {
            let delta = abs(Double(samples[i]) - (fit.scale * Double(candidate[i]) + fit.bias))
            if delta > limit { return false }
            error += delta
        }
        return error <= Double(reference.count * min(6, contrast / 12))
    }
}
