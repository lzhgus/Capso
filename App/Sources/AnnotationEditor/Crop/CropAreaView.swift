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
            coordinator?.scheduleThrottledSync(newRect)
        }
        view.onDragEnded = { [weak coordinator, weak view] oldRect in
            guard let coordinator else { return }
            let finalRect = view?.cropRect
            coordinator.flushFinalSync(finalRect, oldRect: oldRect)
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
        private static let dragSyncInterval: TimeInterval = 0.08

        var parent: CropAreaView
        var pendingDispatchedCount = 0
        private var pendingDragRect: CGRect?
        private nonisolated(unsafe) var throttleWorkItem: DispatchWorkItem?

        init(parent: CropAreaView) {
            self.parent = parent
        }

        deinit {
            throttleWorkItem?.cancel()
        }

        /// Coalesces 60–120 Hz AppKit drag updates into at most ~12 Hz SwiftUI
        /// binding syncs so `CropAreaNSView` stays smooth without cascading
        /// full-res SwiftUI re-renders on every dragged pixel.
        func scheduleThrottledSync(_ rect: CGRect) {
            pendingDragRect = rect
            guard throttleWorkItem == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.throttleWorkItem = nil
                    guard let rect = self.pendingDragRect else { return }
                    self.pendingDragRect = nil
                    if self.parent.cropRect != rect {
                        self.parent.cropRect = rect
                    }
                }
            }
            throttleWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.dragSyncInterval, execute: item)
        }

        /// Commits the final settled rect on `mouseUp` via a single async hop so
        /// `updateNSView` stays guarded by `pendingDispatchedCount` until SwiftUI
        /// absorbs the settled state, then records the single undo entry.
        func flushFinalSync(_ finalRect: CGRect?, oldRect: CGRect) {
            throttleWorkItem?.cancel()
            throttleWorkItem = nil
            let rectToCommit = finalRect ?? pendingDragRect
            pendingDragRect = nil
            pendingDispatchedCount += 1
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer { self.pendingDispatchedCount = max(0, self.pendingDispatchedCount - 1) }
                if let rectToCommit, self.parent.cropRect != rectToCommit {
                    self.parent.cropRect = rectToCommit
                }
                self.parent.onDragEnded?(oldRect)
            }
        }
    }
}
