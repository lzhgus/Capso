import SwiftUI
import EditorKit

struct BlurRegionOverlay: View {
    @Bindable var coordinator: EditorCoordinator
    @GestureState private var dragging = false
    @State private var activeGestureRect: NormalizedRect?
    @State private var proposedRect: (rect: NormalizedRect, time: Double)?
    @State private var confirmMove = false

    private let handleSize: Double = 12
    private let minSide: Double = 0.04

    var body: some View {
        GeometryReader { proxy in
            if let segment = coordinator.selectedEffectSegment,
               case .blur(let payload) = segment.payload,
               let current = payload.follow == nil ? payload.rect : coordinator.blurFollow.previewRect {
                let rect = proposedRect?.rect ?? current
                let zoom = payload.follow == nil ? coordinator.currentZoomTransform : coordinator.blurFollow.previewZoom
                if let duplicate = coordinator.blurFollow.duplicate,
                   abs(duplicate.time - coordinator.currentTime) < 0.001 {
                    let other = viewFrame(of: duplicate.rect.transformed(by: zoom), in: proxy.size)
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(.orange, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                        .frame(width: other.width, height: other.height)
                        .position(x: other.midX, y: other.midY)
                        .allowsHitTesting(false)
                }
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
        .onChange(of: dragging) {
            // System interruptions don't necessarily call onEnded.
            if !dragging, activeGestureRect != nil {
                activeGestureRect = nil
                if proposedRect == nil { coordinator.endEditTransaction() }
                proposedRect = nil
            }
        }
        .onChange(of: coordinator.selectedEffectSegment) {
            if confirmMove { confirmMove = false; proposedRect = nil }
        }
        .alert("Moving this box turns off Follow Content.", isPresented: $confirmMove) {
            Button("Cancel", role: .cancel) { proposedRect = nil }
            Button("Move and Stop Following") {
                if let proposedRect, let segment = coordinator.selectedEffectSegment, segment.blurTrack != nil {
                    coordinator.setBlurRect(id: segment.id, rect: proposedRect.rect, at: proposedRect.time)
                }
                proposedRect = nil
            }
        }
    }

    private func drag(_ rect: NormalizedRect, id: UUID) {
        if coordinator.selectedEffectSegment?.blurTrack != nil {
            proposedRect = (rect.clamped(minSize: minSide), coordinator.currentTime)
        } else {
            coordinator.beginEditTransaction()
            coordinator.setBlurRect(id: id, rect: rect)
        }
    }

    private func finishDrag() {
        activeGestureRect = nil
        if proposedRect != nil { confirmMove = true }
        else { coordinator.endEditTransaction() }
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
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                let startRect = activeGestureRect ?? rect
                activeGestureRect = startRect
                var next = startRect.transformed(by: zoom)
                next.x += value.translation.width / size.width
                next.y += value.translation.height / size.height
                drag(next.untransformed(by: zoom), id: segmentID)
            }
            .onEnded { _ in finishDrag() }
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
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { value in
                        guard size.width > 0, size.height > 0 else { return }
                        let startRect = activeGestureRect ?? rect
                        activeGestureRect = startRect
                        let next = resizedRect(
                            startRect.transformed(by: zoom),
                            corner: corner,
                            translation: CGSize(
                                width: value.translation.width / size.width,
                                height: value.translation.height / size.height
                            )
                        )
                        drag(next.untransformed(by: zoom), id: segmentID)
                    }
                    .onEnded { _ in finishDrag() }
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
