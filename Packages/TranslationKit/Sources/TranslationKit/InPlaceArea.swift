import Foundation

extension InPlaceLayout {
    struct Area {
        let original: CGRect
        let expanded: CGRect
        let firstHeight: CGFloat
        let alignment: Alignment
        let pitch: CGFloat?
        let maxLines: Int
        let padding: CGFloat

        init(_ region: Region, style: Style, obstacles: [CGRect], pixels: InPlacePixels, scale: CGFloat) {
            let masks = region.masks
            let height = region.height
            firstHeight = masks[0].height
            pitch = region.pitch
            maxLines = region.uneven ? masks.count + 2 : .max
            padding = region.uneven ? ceil(3 * scale) : 0
            var align = style.button ? Alignment.center : .left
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
            original = rect
            if align == .center {
                let l = pixels.margin(rect, edge: .minXEdge, limit: left, color: bg)
                rect = rect.insetBy(dx: -max(0, min(l, r) - pad), dy: 0)
            } else if align == .left {
                rect.size.width += max(0, r - pad)
            }
            var below = pixels.bounds.height - rect.maxY
            for other in obstacles where other.minX < rect.maxX && other.maxX > rect.minX && other.maxY > rect.maxY {
                below = min(below, other.minY - rect.maxY)
            }
            if textured { below = min(below, ceil(3 * style.size) + pad) }
            let down = pixels.margin(rect, edge: .maxYEdge, limit: below, color: bg, textured: textured)
            rect.size.height += max(0, down - pad)
            expanded = rect
        }
    }
}
