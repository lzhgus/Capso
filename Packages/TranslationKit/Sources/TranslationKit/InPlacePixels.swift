import CoreGraphics
import Foundation

struct Pixel: Sendable {
    let red: Int
    let green: Int
    let blue: Int

    init(_ r: Int, _ g: Int, _ b: Int) {
        red = r
        green = g
        blue = b
    }

    func color(alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: InPlacePixels.space, components: [
            CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, alpha
        ])!
    }

    func distance(_ other: Pixel) -> Int {
        max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
    }

    var luminance: Double {
        func linear(_ channel: Int) -> Double {
            let v = Double(channel) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func readable(on background: Pixel) -> Pixel {
        let base = background.luminance + 0.05
        func contrast(_ p: Pixel) -> Double {
            let value = p.luminance + 0.05
            return max(value, base) / min(value, base)
        }
        if contrast(self) >= 3 { return self }
        let black = Pixel(0, 0, 0), white = Pixel(255, 255, 255)
        let fallback = contrast(black) > contrast(white) ? black : white
        guard distance(background) >= 8 else { return fallback }
        var end = luminance < background.luminance ? black : white
        if contrast(end) < 3 { end = fallback }
        // A uniform RGB mix with black or white keeps the hue. Choose the
        // smallest change that meets the text contrast target.
        var lo = 0, hi = 255
        func mix(_ t: Int) -> Pixel {
            func channel(_ value: Int) -> Int { (value * (255 - t) + end.red * t + 127) / 255 }
            return Pixel(channel(red), channel(green), channel(blue))
        }
        while lo < hi {
            let mid = (lo + hi) / 2
            if contrast(mix(mid)) >= 3 { hi = mid } else { lo = mid + 1 }
        }
        return mix(hi)
    }
}

/// Normalize channel order, row stride and color space once. Memory row zero
/// corresponds to the top of the source image, like the OCR rectangles.
struct InPlacePixels {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let bounds: CGRect
    private let context: CGContext
    private let bytes: UnsafePointer<UInt8>

    static func canvas(_ image: CGImage) throws -> CGContext {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { throw InPlaceLayout.Failure.invalidImage }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }

    init(_ image: CGImage) throws {
        context = try Self.canvas(image)
        guard let data = context.data else { throw InPlaceLayout.Failure.invalidImage }
        bytes = UnsafePointer(data.assumingMemoryBound(to: UInt8.self))
        bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    }

    private func pixel(_ x: Int, _ y: Int) -> Pixel {
        let i = 4 * (y * Int(bounds.width) + x)
        return Pixel(Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }

    // All input rectangles have already been rounded outwards and clipped.
    func background(_ frames: [CGRect]) -> (color: Pixel, uneven: Bool) {
        var ring: [Pixel] = []
        for r in frames {
            let left = Int(r.minX), top = Int(r.minY), right = Int(r.maxX), bottom = Int(r.maxY)
            for x in left..<right {
                if top > 0 { ring.append(pixel(x, top - 1)) }
                if bottom < context.height { ring.append(pixel(x, bottom)) }
            }
            for y in top..<bottom {
                if left > 0 { ring.append(pixel(left - 1, y)) }
                if right < context.width { ring.append(pixel(right, y)) }
            }
        }
        if ring.isEmpty { return (pixel(0, 0), true) }
        func median(_ key: KeyPath<Pixel, Int>) -> Int {
            ring.map { $0[keyPath: key] }.sorted()[ring.count / 2]
        }
        let color = Pixel(median(\.red), median(\.green), median(\.blue))
        return (color, ring.count(where: { $0.distance(color) > 12 }) * 8 > ring.count)
    }

    func foreground(_ frames: [CGRect], on background: Pixel) -> Pixel {
        // Antialiasing mixes edges with the background. Sample the small
        // plateau at the centre of the strokes, ignoring isolated outliers.
        var bins = Array(repeating: (r: 0, g: 0, b: 0, count: 0), count: 256)
        var ink = 0
        for rect in frames {
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in Int(rect.minX)..<Int(rect.maxX) {
                    let p = pixel(x, y)
                    let i = p.distance(background)
                    if i < 8 { continue }
                    bins[i].r += p.red
                    bins[i].g += p.green
                    bins[i].b += p.blue
                    bins[i].count += 1
                    ink += 1
                }
            }
        }
        var red = 0, green = 0, blue = 0, count = 0
        for bin in bins.reversed() where bin.count > 0 {
            red += bin.r
            green += bin.g
            blue += bin.b
            count += bin.count
            if count >= max(2, ink / 50) { break }
        }
        guard count >= 2 else { return background.readable(on: background) }
        let peak = Pixel(red / count, green / count, blue / count)
        if min(peak.red, peak.green, peak.blue) > 242 { return Pixel(255, 255, 255).readable(on: background) }
        return peak.readable(on: background)
    }

    /// Actual ink is less sensitive than Vision's padding to ascenders,
    /// descenders and short labels. Area divided by the number of horizontal
    /// and vertical strokes approximates pen width across different words.
    func strokes(_ r: CGRect, on bg: Pixel, foreground: Pixel? = nil) -> (height: CGFloat, width: CGFloat)? {
        var first = Int.max, last = 0, area = 0.0, runs = 0
        var above = Array(repeating: false, count: Int(r.width))
        let contrast = Double(max(1, foreground?.distance(bg) ?? 190))
        for y in Int(r.minY)..<Int(r.maxY) {
            var left = false
            for x in above.indices {
                let coverage = Double(pixel(x + Int(r.minX), y).distance(bg)) / contrast
                let ink = coverage > 0.42
                if foreground != nil { area += min(1, coverage) }
                if ink {
                    first = min(first, y)
                    last = y
                    if foreground == nil { area += 1 }
                    if !left { runs += 1 }
                    if !above[x] { runs += 1 }
                }
                left = ink
                above[x] = ink
            }
        }
        guard runs > 0 else { return nil }
        return (CGFloat(last - first + 1), 2 * area / CGFloat(runs))
    }

    // A small filled icon can be read as a single letter. Unlike a letter,
    // a triangle, disc or square has one solid span on each scanline.
    private func filledSymbol(_ r: CGRect, on bg: Pixel) -> Bool {
        guard r.width >= r.height * 0.35, r.width <= r.height * 1.3 else { return false }
        var widths: [Int] = []
        for y in Int(r.minY)..<Int(r.maxY) {
            let xs = (Int(r.minX)..<Int(r.maxX)).filter { pixel($0, y).distance(bg) > 60 }
            guard let first = xs.first, let last = xs.last else { continue }
            if last - first + 1 > xs.count { return false }
            widths.append(xs.count)
        }
        guard widths.count >= 4, let widest = widths.max() else { return false }
        return CGFloat(widest) >= CGFloat(widths.count) * 0.7 && widths.reduce(0, +) * 2 >= widths.count * widest
    }

    /// Locate the gap after a list marker from the projection of its ink.
    /// OCR sometimes includes an icon as a bullet, or just as an extra letter.
    func textFrame(_ r: CGRect, color bg: Pixel, prefix: String, nextLine: CGRect? = nil) -> CGRect {
        let marker = prefix.trimmingCharacters(in: .whitespaces)
        let numbered = marker.first?.isNumber == true
        let h = r.height
        let end = min(r.maxX, r.minX + h * (2.2 + CGFloat(marker.count) * 0.6))
        var firstInk: Int?
        var lastInk: Int?
        // OCR padding can include ink from the next line, filling an
        // otherwise clean gap in the projection. Only trim the scan, not
        // the erasure mask.
        var bottom = r.maxY
        if !marker.isEmpty, let nextLine, nextLine.midY > r.midY {
            bottom = min(bottom, ((r.midY + nextLine.midY) / 2).rounded())
        }
        let ys = Int(r.minY)..<Int(bottom)
        var components = 0
        var start: Int?
        var componentLeft = 0
        var digitHeight: CGFloat = 0
        var componentTop = bottom, componentBottom = r.minY
        for x in Int(r.minX)..<Int(end) {
            guard let top = ys.first(where: { pixel(x, $0).distance(bg) > 25 }) else { continue }
            if let lastInk {
                let gap = CGFloat(x - lastInk - 1) / h
                if !marker.isEmpty, gap > 0 {
                    // The gap between a digit and its period can be wider
                    // than the single clear pixel before the first glyph.
                    components += 1
                    if numbered {
                        let height = componentBottom - componentTop + 1
                        if components < marker.count {
                            // Joined digits can make us count the dot as a digit.
                            digitHeight = max(digitHeight, height)
                            guard height > digitHeight / 2 else { return .null }
                        } else {
                            // A merged run can shift the count into the body.
                            // Compare with digit ink, since OCR padding varies.
                            let width = CGFloat(lastInk - componentLeft + 1)
                            let paren = marker.last == ")" || marker.last == "）"
                            guard width <= ceil(digitHeight / 2),
                                  paren ? height >= digitHeight : height <= ceil(digitHeight / 2)
                            else { return .null }
                        }
                    }
                    if components == marker.count {
                        start = x
                        break
                    }
                    componentTop = bottom
                    componentBottom = r.minY
                } else if marker.isEmpty, gap > 0.16, CGFloat(lastInk) - r.minX < 1.35 * h,
                          gap > 0.48 || filledSymbol(r.divided(atDistance: CGFloat(lastInk + 1) - r.minX,
                                                               from: .minXEdge).slice, on: bg) {
                    start = x
                    break
                }
            }
            if numbered {
                if componentTop == bottom { componentLeft = x }
                componentTop = min(componentTop, CGFloat(top))
                let low = ys.last(where: { pixel(x, $0).distance(bg) > 25 }) ?? top
                componentBottom = max(componentBottom, CGFloat(low))
            }
            if firstInk == nil { firstInk = x }
            lastInk = x
        }
        var left = r.minX
        if let start {
            left = CGFloat(start) - 1
        } else if !marker.isEmpty {
            // The caller will typeset the marker with the translation.
            return .null
        } else if let firstInk, CGFloat(firstInk) - r.minX > h * 0.2 {
            left = CGFloat(firstInk) - 1
        }
        return CGRect(x: left, y: r.minY, width: r.maxX - left, height: h)
    }

    /// A compact chip has the same surrounding surface beyond all four
    /// sides. Its geometric centre need not match the OCR ink centre.
    func badge(_ rect: CGRect, color: Pixel) -> CGRect? {
        let y = Int(rect.midY)
        var left = Int(rect.minX), right = Int(rect.maxX)
        while left > 0 && CGFloat(left) > rect.minX - rect.height * 2.5 && pixel(left - 1, y).distance(color) < 10 {
            left -= 1
        }
        while right < context.width && CGFloat(right) < rect.maxX + rect.height * 2.5 && pixel(right, y).distance(color) < 10 {
            right += 1
        }
        let l = Int(rect.minX) - left, r = right - Int(rect.maxX)
        guard left >= 2, right + 1 < context.width, min(l, r) >= 3,
              CGFloat(abs(l - r)) < rect.height * 0.55 else { return nil }
        let outer = pixel(left - 2, y)
        let other = pixel(right + 1, y)
        // The surface behind a light control may be a mild gradient.
        let tolerance = min(32, min(outer.distance(color), other.distance(color)) / 3)
        guard tolerance > 5, other.distance(outer) < tolerance else { return nil }
        // Probe the straight portion, avoiding the rounded ends.
        let xs = [Int(rect.minX + rect.width * 0.2), Int(rect.midX), Int(rect.maxX - rect.width * 0.2)]
        func boundary(_ direction: Int) -> Int? {
            for d in Int(rect.height * 0.33)...Int(rect.height * 1.4) {
                let v = y + direction * d
                guard v >= 0 && v < context.height else { break }
                if xs.allSatisfy({ pixel($0, v).distance(outer) < tolerance }) { return v }
            }
            return nil
        }
        guard let top = boundary(-1), let bottom = boundary(1),
              bottom - top >= Int(rect.height * 0.85) else { return nil }
        return CGRect(x: left, y: top + 1, width: right - left, height: bottom - top - 1)
    }

    /// Whitespace alone is weak evidence of a button. Look for a finite,
    /// continuous edge above and below as well as on both sides.
    func enclosed(_ rect: CGRect, color: Pixel, left: CGFloat, right: CGFloat) -> Bool {
        guard left < rect.minX, right < bounds.maxX - rect.maxX else { return false }
        let xs = [rect.minX, rect.midX, rect.maxX - 1].map { Int($0) }
        for above in [true, false] {
            let start = Int(above ? rect.minY - 1 : rect.maxY)
            let delta = above ? -1 : 1
            let edge = (0...Int(1.6 * rect.height)).first { d in
                let y = start + delta * d
                return y >= 0 && y < context.height && xs.allSatisfy { pixel($0, y).distance(color) > 12 }
            }
            guard let edge, edge > 0 else { return false }
        }
        return true
    }

    // A dense baseline can colour most columns but, unlike a rule,
    // still has short runs of ink separated by gaps between the letters.
    func clearOrSparse(_ strip: CGRect, on color: Pixel, requireInk: Bool = false) -> Bool {
        let xs = Int(strip.minX)..<Int(strip.maxX)
        var run = 0, ink = 0
        for x in xs {
            if pixel(x, Int(strip.minY)).distance(color) > 2 {
                run += 1
                ink += 1
                if run * 2 >= xs.count { return false }
            } else {
                run = 0
            }
        }
        return (!requireInk || ink > 0) && ink * 10 < xs.count * 9
    }

    // OCR occasionally cuts through the top of an ascender or the bottom
    // of a descender. Follow only sparse ink, stopping before horizontal rules.
    func cover(_ r: CGRect, color: Pixel, uneven: Bool, scale: CGFloat, obstacles: [CGRect]) -> CGRect {
        var mask = r
        for above in [true, false] {
            for _ in 0..<Int(ceil(2 * scale)) {
                let y = above ? mask.minY - 1 : mask.maxY
                let strip = CGRect(x: r.minX, y: y, width: r.width, height: 1)
                guard bounds.contains(strip), !obstacles.contains(where: { $0.intersects(strip) }) else { break }
                if !uneven && !clearOrSparse(strip, on: color, requireInk: true) { break }
                mask = mask.union(strip)
            }
        }
        return mask
    }

    /// First non-matching pixel stops expansion, including thin rules or icons
    /// which have no OCR box. The limit also accounts for other translations.
    func margin(_ rect: CGRect, edge: CGRectEdge, limit: CGFloat, color: Pixel,
                textured: Bool = false) -> CGFloat {
        let vertical = edge == .maxYEdge
        let start = Int(vertical ? rect.maxY : edge == .minXEdge ? rect.minX - 1 : rect.maxX)
        let step = edge == .minXEdge ? -1 : 1
        let range = vertical ? Int(rect.minX)..<Int(rect.maxX) : Int(rect.minY)..<Int(rect.maxY)
        for offset in 0..<max(0, Int(limit)) {
            let axis = start + step * offset
            var run = 0
            for cross in range {
                let p = vertical ? pixel(cross, axis) : pixel(axis, cross)
                if !textured {
                    if p.distance(color) > 8 { return CGFloat(offset) }
                    continue
                }
                // A gradient is traversable. Stop at a coherent edge rather
                // than a single high-frequency pixel in photographic detail.
                let previous = vertical ? pixel(cross, axis - step) : pixel(axis - step, cross)
                run = p.distance(previous) > 48 ? run + 1 : 0
                if run >= 3 { return CGFloat(offset) }
            }
        }
        return max(0, floor(limit))
    }
}

extension InPlacePixels {
    /// Require repeated columns and corroborating heavier strokes across
    /// the row. One dark, short or unusually dense word is not a heading.
    func boldHeaders(_ boxes: [CGRect]) -> Set<Int> {
        guard boxes.count >= 6, let first = boxes.filter({ !$0.isEmpty }).min(by: { $0.midY < $1.midY }) else {
            return []
        }
        let row = boxes.indices.filter { abs(boxes[$0].midY - first.midY) < first.height * 0.5 }
        guard row.count >= 2 else { return [] }
        func weight(_ box: CGRect) -> (width: CGFloat, light: Bool)? {
            let (bg, uneven) = background([box])
            guard !uneven, let stroke = strokes(box, on: bg) else { return nil }
            return (stroke.width, foreground([box], on: bg).luminance > bg.luminance)
        }
        var ratios: [CGFloat] = []
        for index in row {
            let header = boxes[index]
            let cells = boxes.filter {
                $0.minY > header.maxY && abs($0.minX - header.minX) < header.height * 0.4
                    && abs($0.height - header.height) < header.height * 0.4
            }.prefix(4)
            guard let top = weight(header) else { continue }
            let weights = cells.compactMap(weight).filter { $0.light == top.light }.map(\.width).sorted()
            if weights.count >= 2 {
                ratios.append(top.width / weights[weights.count / 2])
            }
        }
        let corroborated = ratios.count >= 3 && ratios.allSatisfy { $0 > 1.1 }
        let threshold = corroborated ? 1.15 : 1.25
        guard ratios.count >= 2, ratios.count(where: { $0 >= threshold }) * 2 > row.count else { return [] }
        return Set(row)
    }
}
