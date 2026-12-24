import EditorKit
import SwiftUI

/// Unified interactive canvas drag/resize bounding-box overlay serving:
/// - `Blur` redaction regions
/// - `Spotlight` highlight cutout regions
/// - Video `Crop` mode (`project.cropRect`)
/// - `Sticker` placement regions
/// - `HTML Overlay` bounding boxes
struct RegionEffectOverlay: View {
    @Bindable var coordinator: EditorCoordinator
    var videoContentRect: NormalizedRect = .fullFrame
    @State private var activeGestureRect: NormalizedRect?

    private let handleSize: Double = 12

    private enum ActiveTarget {
        case crop(NormalizedRect)
        case effect(id: UUID, kind: RecordingEffectKind, rect: NormalizedRect)

        var rect: NormalizedRect {
            switch self {
            case .crop(let r): r
            case .effect(_, _, let r): r
            }
        }

        var accentColor: Color {
            switch self {
            case .crop:
                return .white
            case .effect(_, let kind, _):
                return kind.accentColor
            }
        }

        var badgeTitle: String {
            switch self {
            case .crop:
                return "Crop"
            case .effect(_, let kind, _):
                return kind.displayName
            }
        }

        var isCrop: Bool {
            if case .crop = self { return true }
            return false
        }

        var isBlur: Bool {
            if case .effect(_, .blur, _) = self { return true }
            return false
        }

        /// Blur, Spotlight, and Crop operate in video-content space (inside `frameRect` and
        /// `deviceLayout.contentRect`); Sticker and HTML Overlay operate across the full canvas.
        var usesVideoContentCoordinateSpace: Bool {
            switch self {
            case .crop:
                return true
            case .effect(_, let kind, _):
                switch kind {
                case .blur, .spotlight:
                    return true
                case .sticker, .htmlOverlay, .zoom, .motion3d, .speed:
                    return false
                }
            }
        }

        var minSize: Double {
            isCrop ? 0.08 : 0.04
        }
    }

    private var activeTarget: ActiveTarget? {
        let canvas = coordinator.canvasSlice
        if canvas.isCropModeActive {
            return .crop(canvas.cropRect ?? .fullFrame)
        }
        guard let segment = coordinator.timelineSlice.selectedEffectSegment,
              let rect = segment.payload.regionRect else {
            return nil
        }
        return .effect(id: segment.id, kind: segment.kind, rect: rect)
    }

    static func coordinateBounds(
        usesVideoContentSpace: Bool,
        videoContentRect: NormalizedRect,
        in canvasSize: CGSize
    ) -> CGRect {
        guard usesVideoContentSpace else {
            return CGRect(origin: .zero, size: canvasSize)
        }
        return CGRect(
            x: videoContentRect.x * canvasSize.width,
            y: videoContentRect.y * canvasSize.height,
            width: videoContentRect.width * canvasSize.width,
            height: videoContentRect.height * canvasSize.height
        )
    }

    static func rectFrame(_ rect: NormalizedRect, in bounds: CGRect) -> CGRect {
        CGRect(
            x: bounds.origin.x + rect.x * bounds.width,
            y: bounds.origin.y + rect.y * bounds.height,
            width: rect.width * bounds.width,
            height: rect.height * bounds.height
        )
    }

    var body: some View {
        GeometryReader { proxy in
            if let target = activeTarget {
                let rect = target.rect.clamped(minSize: target.minSize)
                let zoom = target.isBlur ? coordinator.currentZoomTransform : .identity
                let displayRect = target.isBlur ? rect.transformed(by: zoom) : rect
                let coordBounds = Self.coordinateBounds(
                    usesVideoContentSpace: target.usesVideoContentCoordinateSpace,
                    videoContentRect: videoContentRect,
                    in: proxy.size
                )
                let frame = Self.rectFrame(displayRect, in: coordBounds)

                ZStack {
                    if target.isCrop {
                        cropDimBackdrop(cutout: frame, in: proxy.size)
                            .allowsHitTesting(false)
                    }

                    ZStack {
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .gesture(moveGesture(target: target, rect: rect, zoom: zoom, size: coordBounds.size))

                        if target.isCrop {
                            ruleOfThirdsGrid
                                .allowsHitTesting(false)
                        }

                        RoundedRectangle(cornerRadius: target.isCrop ? 2 : 4)
                            .strokeBorder(
                                target.accentColor,
                                style: StrokeStyle(
                                    lineWidth: 2,
                                    dash: target.isCrop ? [] : [6, 3]
                                )
                            )
                            .background(
                                RoundedRectangle(cornerRadius: target.isCrop ? 2 : 4)
                                    .fill(target.isCrop ? Color.clear : target.accentColor.opacity(0.08))
                            )
                            .allowsHitTesting(false)

                        // Floating mode label
                        HStack(spacing: 4) {
                            Text(target.badgeTitle)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(target.isCrop ? .black : .white)
                            if target.isCrop {
                                Button("Done", systemImage: "checkmark") {
                                    coordinator.isCropModeActive = false
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(target.isCrop ? Color.white.opacity(0.92) : target.accentColor.opacity(0.88))
                        )
                        .position(x: frame.width / 2, y: max(12, 12))

                        resizeHandle(.topLeading, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                        resizeHandle(.topTrailing, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                        resizeHandle(.bottomLeading, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                        resizeHandle(.bottomTrailing, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)

                        if target.isCrop {
                            resizeHandle(.top, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                            resizeHandle(.bottom, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                            resizeHandle(.leading, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                            resizeHandle(.trailing, target: target, rect: rect, zoom: zoom, frame: frame, size: coordBounds.size)
                        }
                    }
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        // A zoomed blur region may extend beyond the canvas bounds; clip both drawing and hits.
        .clipped()
        .contentShape(Rectangle())
        .allowsHitTesting(activeTarget != nil)
    }

    private func cropDimBackdrop(cutout: CGRect, in size: CGSize) -> some View {
        Path { path in
            path.addRect(CGRect(origin: .zero, size: size))
            path.addRect(cutout)
        }
        .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
    }

    private var ruleOfThirdsGrid: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                for frac in [1.0 / 3.0, 2.0 / 3.0] {
                    path.move(to: CGPoint(x: w * frac, y: 0))
                    path.addLine(to: CGPoint(x: w * frac, y: h))
                    path.move(to: CGPoint(x: 0, y: h * frac))
                    path.addLine(to: CGPoint(x: w, y: h * frac))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.75)
        }
    }

    private func applyRect(_ rect: NormalizedRect, to target: ActiveTarget) {
        switch target {
        case .crop:
            coordinator.setCropRect(rect)
        case .effect(let id, _, _):
            coordinator.setEffectRect(id: id, rect: rect)
        }
    }

    private func moveGesture(
        target: ActiveTarget,
        rect: NormalizedRect,
        zoom: FrameTransform,
        size: CGSize
    ) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                if activeGestureRect == nil {
                    coordinator.beginUndoGroup(owner: .canvasRegionDrag)
                }
                let startRect = activeGestureRect ?? rect
                activeGestureRect = startRect
                if target.isBlur {
                    var next = startRect.transformed(by: zoom)
                    next.x += value.translation.width / size.width
                    next.y += value.translation.height / size.height
                    applyRect(next.untransformed(by: zoom), to: target)
                } else {
                    let next = NormalizedRect(
                        x: startRect.x + value.translation.width / size.width,
                        y: startRect.y + value.translation.height / size.height,
                        width: startRect.width,
                        height: startRect.height
                    )
                    applyRect(next, to: target)
                }
            }
            .onEnded { _ in
                activeGestureRect = nil
                coordinator.commitUndoGroup(owner: .canvasRegionDrag)
            }
    }

    private enum ResizeAnchor {
        case topLeading
        case topTrailing
        case bottomLeading
        case bottomTrailing
        case top
        case bottom
        case leading
        case trailing
    }

    private func resizeHandle(
        _ anchor: ResizeAnchor,
        target: ActiveTarget,
        rect: NormalizedRect,
        zoom: FrameTransform,
        frame: CGRect,
        size: CGSize
    ) -> some View {
        Circle()
            .fill(Color.white)
            .frame(width: handleSize, height: handleSize)
            .overlay(Circle().strokeBorder(target.accentColor == .white ? Color.accentColor : target.accentColor, lineWidth: 2))
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .position(position(for: anchor, in: frame.size))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        guard size.width > 0, size.height > 0 else { return }
                        if activeGestureRect == nil {
                            coordinator.beginUndoGroup(owner: .canvasRegionDrag)
                        }
                        let startRect = activeGestureRect ?? rect
                        activeGestureRect = startRect
                        let translation = CGSize(
                            width: value.translation.width / size.width,
                            height: value.translation.height / size.height
                        )
                        if target.isBlur {
                            let next = resizedRect(
                                startRect.transformed(by: zoom),
                                anchor: anchor,
                                translation: translation
                            )
                            applyRect(next.untransformed(by: zoom), to: target)
                        } else {
                            let next = resizedRect(
                                startRect,
                                anchor: anchor,
                                translation: translation
                            )
                            applyRect(next, to: target)
                        }
                    }
                    .onEnded { _ in
                        activeGestureRect = nil
                        coordinator.commitUndoGroup(owner: .canvasRegionDrag)
                    }
            )
    }

    private func position(for anchor: ResizeAnchor, in size: CGSize) -> CGPoint {
        let w = size.width
        let h = size.height

        switch anchor {
        case .topLeading: return CGPoint(x: 0, y: 0)
        case .topTrailing: return CGPoint(x: w, y: 0)
        case .bottomLeading: return CGPoint(x: 0, y: h)
        case .bottomTrailing: return CGPoint(x: w, y: h)
        case .top: return CGPoint(x: w / 2, y: 0)
        case .bottom: return CGPoint(x: w / 2, y: h)
        case .leading: return CGPoint(x: 0, y: h / 2)
        case .trailing: return CGPoint(x: w, y: h / 2)
        }
    }

    private func resizedRect(
        _ rect: NormalizedRect,
        anchor: ResizeAnchor,
        translation: CGSize
    ) -> NormalizedRect {
        var x = rect.x
        var y = rect.y
        var width = rect.width
        var height = rect.height

        switch anchor {
        case .topLeading:
            x += translation.width
            y += translation.height
            width -= translation.width
            height -= translation.height
        case .topTrailing:
            y += translation.height
            width += translation.width
            height -= translation.height
        case .bottomLeading:
            x += translation.width
            width -= translation.width
            height += translation.height
        case .bottomTrailing:
            width += translation.width
            height += translation.height
        case .top:
            y += translation.height
            height -= translation.height
        case .bottom:
            height += translation.height
        case .leading:
            x += translation.width
            width -= translation.width
        case .trailing:
            width += translation.width
        }

        return NormalizedRect(x: x, y: y, width: width, height: height)
    }
}
