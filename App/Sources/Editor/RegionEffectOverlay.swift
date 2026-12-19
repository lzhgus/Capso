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
    @State private var activeGestureRect: NormalizedRect?

    private let handleSize: Double = 12
    private let minSide: Double = 0.04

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
                switch kind {
                case .blur: return .red
                case .spotlight: return .yellow
                case .sticker: return .orange
                case .htmlOverlay: return .teal
                case .zoom: return .blue
                case .motion3d: return .purple
                }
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

        var minSize: Double {
            isCrop ? 0.08 : 0.04
        }
    }

    private var activeTarget: ActiveTarget? {
        if coordinator.isCropModeActive {
            return .crop(coordinator.project.cropRect ?? .fullFrame)
        }
        guard let segment = coordinator.selectedEffectSegment else { return nil }
        switch segment.payload {
        case .blur(let payload):
            return .effect(id: segment.id, kind: .blur, rect: payload.rect)
        case .spotlight(let payload):
            return .effect(id: segment.id, kind: .spotlight, rect: payload.rect)
        case .sticker(let payload):
            return .effect(id: segment.id, kind: .sticker, rect: payload.rect)
        case .htmlOverlay(let payload):
            return .effect(id: segment.id, kind: .htmlOverlay, rect: payload.rect)
        case .zoom, .motion3d:
            return nil
        }
    }

    var body: some View {
        GeometryReader { proxy in
            if let target = activeTarget {
                let rect = target.rect.clamped(minSize: target.minSize)
                let frame = rectFrame(rect, in: proxy.size)

                ZStack {
                    if target.isCrop {
                        cropDimBackdrop(cutout: frame, in: proxy.size)
                            .allowsHitTesting(false)
                    }

                    ZStack {
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .gesture(moveGesture(target: target, rect: rect, size: proxy.size))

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
                                Button("Done") {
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

                        resizeHandle(.topLeading, target: target, rect: rect, size: proxy.size)
                        resizeHandle(.topTrailing, target: target, rect: rect, size: proxy.size)
                        resizeHandle(.bottomLeading, target: target, rect: rect, size: proxy.size)
                        resizeHandle(.bottomTrailing, target: target, rect: rect, size: proxy.size)

                        if target.isCrop {
                            resizeHandle(.top, target: target, rect: rect, size: proxy.size)
                            resizeHandle(.bottom, target: target, rect: rect, size: proxy.size)
                            resizeHandle(.leading, target: target, rect: rect, size: proxy.size)
                            resizeHandle(.trailing, target: target, rect: rect, size: proxy.size)
                        }
                    }
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                }
            }
        }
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

    private func rectFrame(_ rect: NormalizedRect, in size: CGSize) -> CGRect {
        CGRect(
            x: rect.x * size.width,
            y: rect.y * size.height,
            width: rect.width * size.width,
            height: rect.height * size.height
        )
    }

    private func moveGesture(
        target: ActiveTarget,
        rect: NormalizedRect,
        size: CGSize
    ) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                if activeGestureRect == nil {
                    coordinator.beginUndoGroup()
                }
                let startRect = activeGestureRect ?? rect
                activeGestureRect = startRect
                let next = NormalizedRect(
                    x: startRect.x + value.translation.width / size.width,
                    y: startRect.y + value.translation.height / size.height,
                    width: startRect.width,
                    height: startRect.height
                )
                applyRect(next, to: target)
            }
            .onEnded { _ in
                activeGestureRect = nil
                coordinator.commitUndoGroup()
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
        size: CGSize
    ) -> some View {
        Circle()
            .fill(Color.white)
            .frame(width: handleSize, height: handleSize)
            .overlay(Circle().strokeBorder(target.accentColor == .white ? Color.accentColor : target.accentColor, lineWidth: 2))
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .position(position(for: anchor, rect: rect, size: size))
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        guard size.width > 0, size.height > 0 else { return }
                        if activeGestureRect == nil {
                            coordinator.beginUndoGroup()
                        }
                        let startRect = activeGestureRect ?? rect
                        activeGestureRect = startRect
                        let next = resizedRect(
                            startRect,
                            anchor: anchor,
                            translation: CGSize(
                                width: value.translation.width / size.width,
                                height: value.translation.height / size.height
                            )
                        )
                        applyRect(next, to: target)
                    }
                    .onEnded { _ in
                        activeGestureRect = nil
                        coordinator.commitUndoGroup()
                    }
            )
    }

    private func position(for anchor: ResizeAnchor, rect: NormalizedRect, size: CGSize) -> CGPoint {
        let w = rect.width * size.width
        let h = rect.height * size.height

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
