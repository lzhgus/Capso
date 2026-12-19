import SwiftUI
import EditorKit

struct BlurRegionOverlay: View {
    @Bindable var coordinator: EditorCoordinator
    @State private var activeGestureRect: NormalizedRect?

    private let handleSize: Double = 12
    private let minSide: Double = 0.04

    var body: some View {
        GeometryReader { proxy in
            if let segment = coordinator.selectedEffectSegment,
               case .blur(let payload) = segment.payload {
                let rect = payload.rect.clamped(minSize: minSide)
                let zoom = coordinator.currentZoomTransform
                let frame = viewFrame(of: rect.transformed(by: zoom), in: proxy.size)

                ZStack {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .gesture(moveGesture(segmentID: segment.id, rect: rect, zoom: zoom, size: proxy.size))

                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.accentColor.opacity(0.08))
                        )
                        .allowsHitTesting(false)

                    resizeHandle(.topLeading, segmentID: segment.id, rect: rect, zoom: zoom, frame: frame, size: proxy.size)
                    resizeHandle(.topTrailing, segmentID: segment.id, rect: rect, zoom: zoom, frame: frame, size: proxy.size)
                    resizeHandle(.bottomLeading, segmentID: segment.id, rect: rect, zoom: zoom, frame: frame, size: proxy.size)
                    resizeHandle(.bottomTrailing, segmentID: segment.id, rect: rect, zoom: zoom, frame: frame, size: proxy.size)
                }
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
            }
        }
        // The zoomed region may reach far beyond the video. Clipping alone only hides it.
        .clipped()
        .contentShape(Rectangle())
        .allowsHitTesting(coordinator.selectedEffectSegment?.kind == .blur)
    }

    private func viewFrame(of rect: NormalizedRect, in size: CGSize) -> CGRect {
        CGRect(
            x: rect.x * size.width,
            y: rect.y * size.height,
            width: rect.width * size.width,
            height: rect.height * size.height
        )
    }

    private func moveGesture(
        segmentID: UUID,
        rect: NormalizedRect,
        zoom: FrameTransform,
        size: CGSize
    ) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                let startRect = activeGestureRect ?? rect
                activeGestureRect = startRect
                coordinator.beginEditTransaction()
                var next = startRect.transformed(by: zoom)
                next.x += value.translation.width / size.width
                next.y += value.translation.height / size.height
                coordinator.setBlurRect(id: segmentID, rect: next.untransformed(by: zoom))
            }
            .onEnded { _ in
                activeGestureRect = nil
                coordinator.endEditTransaction()
            }
    }

    private enum ResizeCorner {
        case topLeading
        case topTrailing
        case bottomLeading
        case bottomTrailing
    }

    private func resizeHandle(
        _ corner: ResizeCorner,
        segmentID: UUID,
        rect: NormalizedRect,
        zoom: FrameTransform,
        frame: CGRect,
        size: CGSize
    ) -> some View {
        Circle()
            .fill(Color.white)
            .frame(width: handleSize, height: handleSize)
            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
            .position(position(for: corner, in: frame.size))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        guard size.width > 0, size.height > 0 else { return }
                        let startRect = activeGestureRect ?? rect
                        activeGestureRect = startRect
                        coordinator.beginEditTransaction()
                        let next = resizedRect(
                            startRect.transformed(by: zoom),
                            corner: corner,
                            translation: CGSize(
                                width: value.translation.width / size.width,
                                height: value.translation.height / size.height
                            )
                        )
                        coordinator.setBlurRect(id: segmentID, rect: next.untransformed(by: zoom))
                    }
                    .onEnded { _ in
                        activeGestureRect = nil
                        coordinator.endEditTransaction()
                    }
            )
    }

    private func position(for corner: ResizeCorner, in size: CGSize) -> CGPoint {
        let x: Double
        let y: Double

        switch corner {
        case .topLeading, .bottomLeading:
            x = 0
        case .topTrailing, .bottomTrailing:
            x = size.width
        }

        switch corner {
        case .topLeading, .topTrailing:
            y = 0
        case .bottomLeading, .bottomTrailing:
            y = size.height
        }

        return CGPoint(x: x, y: y)
    }

    private func resizedRect(
        _ rect: NormalizedRect,
        corner: ResizeCorner,
        translation: CGSize
    ) -> NormalizedRect {
        var x = rect.x
        var y = rect.y
        var width = rect.width
        var height = rect.height

        switch corner {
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
        }

        return NormalizedRect(x: x, y: y, width: width, height: height)
    }
}
