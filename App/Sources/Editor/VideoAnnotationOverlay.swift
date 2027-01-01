import EditorKit
import SwiftUI

struct VideoAnnotationOverlay: View {
    @Bindable var coordinator: EditorCoordinator
    @State private var initialShape: VideoAnnotation.Shape?
    @GestureState private var dragging = false

    var body: some View {
        GeometryReader { proxy in
            if let mark = coordinator.selectedAnnotation {
                let size = proxy.size
                let zoom = coordinator.currentZoomTransform
                let points = mark.shape.handles.map { point in
                    let p = NormalizedRect(x: point.x, y: point.y, width: 0, height: 0).transformed(by: zoom)
                    return CGPoint(x: p.x * size.width, y: p.y * size.height)
                }
                // Show a guide even at the first (fully transparent) instant.
                let outline = Path { path in
                    path.addLines(points)
                    if case .box = mark.shape { path.closeSubpath() }
                }
                outline.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .contentShape(points.count == 2 ? outline.strokedPath(.init(lineWidth: 16)) : outline)
                    .gesture(drag(mark, handle: nil, size: size, zoom: zoom))
                ForEach(points.indices, id: \.self) { index in
                    Circle().fill(.white)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                        .position(points[index])
                        .gesture(drag(mark, handle: index, size: size, zoom: zoom))
                }
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .allowsHitTesting(coordinator.selectedAnnotation != nil)
        .onChange(of: dragging) { _, active in
            if !active, initialShape != nil { finishDrag() }
        }
    }

    private func finishDrag() {
        initialShape = nil
        coordinator.endEditTransaction()
    }

    private func drag(_ mark: VideoAnnotation, handle: Int?, size: CGSize, zoom: FrameTransform) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                let start = initialShape ?? mark.shape
                initialShape = start
                coordinator.beginEditTransaction()
                coordinator.updateAnnotation(mark.id) {
                    $0.shape = start.dragged(handle: handle, by: value.translation, size: size, zoom: zoom)
                }
            }
            .onEnded { _ in finishDrag() }
    }
}

extension VideoAnnotation.Shape {
    var handles: [CGPoint] {
        switch self {
        case .box(let r):
            [CGPoint(x: r.x, y: r.y), CGPoint(x: r.x + r.width, y: r.y),
             CGPoint(x: r.x + r.width, y: r.y + r.height), CGPoint(x: r.x, y: r.y + r.height)]
        case let .arrow(start, end): [start, end]
        }
    }

    func dragged(handle: Int?, by translation: CGSize, size: CGSize, zoom: FrameTransform) -> Self {
        guard size.width > 0, size.height > 0, zoom.scale > 0 else { return self }
        // Focus cancels out for a delta. Use the original shape for the entire gesture.
        let dx = translation.width / (size.width * zoom.scale)
        let dy = translation.height / (size.height * zoom.scale)
        switch self {
        case .box(let r):
            guard let handle else {
                return .box(NormalizedRect(x: r.x + dx, y: r.y + dy, width: r.width, height: r.height).clamped())
            }
            let left = handle == 0 || handle == 3
            let top = handle < 2
            let x = left ? min(r.x + r.width - 0.04, max(0, r.x + dx)) : r.x
            let y = top ? min(r.y + r.height - 0.04, max(0, r.y + dy)) : r.y
            let right = left ? r.x + r.width : max(x + 0.04, min(1, r.x + r.width + dx))
            let bottom = top ? r.y + r.height : max(y + 0.04, min(1, r.y + r.height + dy))
            return .box(.init(x: x, y: y, width: right - x, height: bottom - y))
        case let .arrow(start, end):
            let tx = handle == nil ? min(1 - max(start.x, end.x), max(-min(start.x, end.x), dx)) : dx
            let ty = handle == nil ? min(1 - max(start.y, end.y), max(-min(start.y, end.y), dy)) : dy
            func move(_ p: CGPoint) -> CGPoint {
                CGPoint(x: min(1, max(0, p.x + tx)), y: min(1, max(0, p.y + ty)))
            }
            return .arrow(start: handle == 1 ? start : move(start), end: handle == 0 ? end : move(end))
        }
    }
}
