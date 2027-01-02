import Foundation

extension InPlaceLayout {
    struct Area {
        let redrawMarker: String
        let original: CGRect
        let expanded: CGRect
        let vertical: CGRect
        let firstCenter: CGFloat
        let baseline: CGFloat?
        let alignment: Alignment
        let control: Bool
        let pitch: CGFloat?
        let maxLines: Int
        let padding: CGFloat

        init(_ region: Region, style: Style, obstacles: [CGRect], pixels: InPlacePixels, scale: CGFloat) {
            redrawMarker = region.redrawMarker
            let masks = region.masks
            let height = region.height
            control = style.button
            baseline = style.baseline
            pitch = region.pitch
            maxLines = region.uneven ? masks.count + 2 : .max
            padding = region.uneven ? ceil(3 * scale) : 0
            var align = style.button || style.centered ? Alignment.center : .left
            if masks.count > 1 && region.block.source.listPrefix.isEmpty {
                func spread(_ key: KeyPath<CGRect, CGFloat>) -> CGFloat {
                    let xs = masks.map { $0[keyPath: key] }
                    return xs.max()! - xs.min()!
                }
                if spread(\.minX) > height * 0.35 {
                    if spread(\.midX) < height * 0.3 { align = .center }
                    else if spread(\.maxX) < height * 0.3 { align = .right }
                }
            }
            alignment = align
            if style.button, let badge = region.badge {
                let inset = badge.insetBy(dx: ceil(scale * 2), dy: 0)
                if !inset.isEmpty && !obstacles.contains(where: { $0.intersects(inset) }) {
                    firstCenter = badge.midY
                    original = inset
                    vertical = inset
                    expanded = inset
                    return
                }
            }
            firstCenter = masks[0].midY
            var rect = region.original
            var left = rect.minX, right = pixels.bounds.width - rect.maxX
            for other in obstacles where other.minY < rect.maxY && other.maxY > rect.minY {
                if other.midX < rect.midX { left = min(left, rect.minX - other.maxX) }
                else { right = min(right, other.minX - rect.maxX) }
            }
            let bg = region.background
            let textured = region.uneven
            let r = pixels.margin(rect, edge: .maxXEdge, limit: right, color: bg, textured: textured)
            let pad = ceil((textured ? 3 : 8) * scale)
            if align == .left {
                let requested = style.left - rect.minX
                let shift: CGFloat
                if requested < 0 {
                    let room = pixels.margin(rect, edge: .minXEdge, limit: min(-requested, left), color: bg)
                    shift = -room
                } else {
                    shift = min(requested, max(0, rect.width - 1))
                }
                rect.origin.x += shift
                rect.size.width -= shift
            }
            if masks.count == 1 && (!textured || rect.height < 9 * scale) {
                // Tight OCR boxes often omit the top and bottom of small
                // glyphs. Borrow only clear rows, centred on the same ink.
                let extra = max(0, ceil((style.size + 2 - rect.height) / 2)) + (baseline == nil ? 0 : ceil(2 * scale))
                for top in [true, false] {
                    for _ in 0..<Int(extra) {
                        let strip = CGRect(x: rect.minX, y: top ? rect.minY - 1 : rect.maxY, width: rect.width, height: 1)
                        guard pixels.bounds.contains(strip), !obstacles.contains(where: { $0.intersects(strip) }),
                              pixels.clearOrSparse(strip, on: bg) else { break }
                        rect = rect.union(strip)
                    }
                }
            }
            original = rect
            func extendDown(_ frame: CGRect) -> CGRect {
                var below = pixels.bounds.height - frame.maxY
                for other in obstacles where other.minX < frame.maxX && other.maxX > frame.minX && other.maxY > frame.maxY {
                    let gap = other.minY - frame.maxY
                    let reserve = masks.count > 1 ? min(gap, height * 1.5) : pad
                    below = min(below, gap - max(0, reserve - pad))
                }
                if textured { below = min(below, ceil(3 * style.size) + pad) }
                let down = pixels.margin(frame, edge: .maxYEdge, limit: below, color: bg, textured: textured)
                var result = frame
                result.size.height += max(0, down - pad)
                return result
            }
            vertical = masks.count > 1 ? extendDown(rect) : rect
            if align == .center {
                let l = pixels.margin(rect, edge: .minXEdge, limit: left, color: bg, textured: textured)
                rect = rect.insetBy(dx: -max(0, min(l, r) - pad), dy: 0)
            } else if align == .left {
                let gutter = masks.count > 1 ? max(pad, min(height, r * 0.5)) : pad
                rect.size.width += max(0, r - gutter)
            }
            expanded = extendDown(rect)
        }
    }
}
