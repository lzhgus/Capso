import SwiftUI
import AnnotationKit

struct CropAreaView: NSViewRepresentable {
    @Binding var cropRect: CGRect
    let imageSize: CGSize
    let zoomScale: CGFloat
    let aspectRatio: CGFloat?
    let snapEnabled: Bool
    var isInteractionDisabled: Bool = false
    /// Called with the rect that was in effect BEFORE the gesture. The owner
    /// uses it to push a single undo entry per drag.
    var onDragEnded: ((CGRect) -> Void)?
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> CropAreaNSView {
        let view = CropAreaNSView()
        let coordinator = context.coordinator
        view.imageSize = imageSize
        view.zoomScale = zoomScale
        view.cropRect = cropRect
        view.aspectRatio = aspectRatio
        view.snapEnabled = snapEnabled
        view.isInteractionDisabled = isInteractionDisabled
        view.onCropRectChanged = { [weak coordinator] newRect in
            guard let coordinator else { return }
            coordinator.pendingDispatchedCount += 1
            DispatchQueue.main.async {
                defer { coordinator.pendingDispatchedCount = max(0, coordinator.pendingDispatchedCount - 1) }
                if coordinator.parent.cropRect != newRect {
                    coordinator.parent.cropRect = newRect
                }
            }
        }
        view.onDragEnded = { [weak coordinator] oldRect in
            DispatchQueue.main.async {
                coordinator?.parent.onDragEnded?(oldRect)
            }
        }
        view.onCommitRequested = onCommit
        view.onCancelRequested = onCancel
        return view
    }

    func updateNSView(_ nsView: CropAreaNSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if nsView.imageSize != imageSize {
            nsView.imageSize = imageSize
        }
        if nsView.zoomScale != zoomScale {
            nsView.zoomScale = zoomScale
        }
        if nsView.aspectRatio != aspectRatio {
            nsView.aspectRatio = aspectRatio
        }
        if nsView.snapEnabled != snapEnabled {
            nsView.snapEnabled = snapEnabled
        }
        if nsView.isInteractionDisabled != isInteractionDisabled {
            nsView.isInteractionDisabled = isInteractionDisabled
        }
        nsView.onCommitRequested = onCommit
        nsView.onCancelRequested = onCancel
        // Never overwrite `nsView.cropRect` backwards with stale N-1 SwiftUI
        // state while a drag is in progress or emitted async updates are still
        // draining through the main queue.
        if !nsView.isDragging,
           coordinator.pendingDispatchedCount == 0,
           nsView.cropRect != cropRect {
            nsView.cropRect = cropRect
        }
    }

    @MainActor
    final class Coordinator {
        var parent: CropAreaView
        var pendingDispatchedCount = 0

        init(parent: CropAreaView) {
            self.parent = parent
        }
    }
}
