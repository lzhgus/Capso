import AppKit
import SwiftUI
import XCTest
import AnnotationKit
import SharedKit
@testable import Capso

@MainActor
final class AnnotationEditorJitterTests: XCTestCase {
    // MARK: - B6: InlineAnnotationEditorWindow

    func testInlineBackdropDimmingAlphaMatchesUnifiedContract() {
        XCTAssertEqual(InlineAnnotationEditorWindow.backdropDimmingAlpha, 0.38, accuracy: 0.0001)
    }

    func testInlineToolbarUsesExpandedHeightBudgetAndKeepsPrimaryRowStationaryBelow() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // 38pt notch/menubar at top, 62pt Dock at bottom.
        let visibleFrame = CGRect(x: 0, y: 62, width: 1512, height: 882)
        let visibleTopLeft = InlineAnnotationToolbarLayout.visibleRectTopLeft(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(visibleTopLeft, CGRect(x: 0, y: 38, width: 1512, height: 882))

        // Ample room below canvas.
        let canvas = CGRect(x: 300, y: 200, width: 600, height: 300)
        let compact = InlineAnnotationToolbarLayout.placement(
            canvasRect: canvas,
            visibleRectTopLeft: visibleTopLeft,
            isExpanded: false
        )
        let expanded = InlineAnnotationToolbarLayout.placement(
            canvasRect: canvas,
            visibleRectTopLeft: visibleTopLeft,
            isExpanded: true
        )

        XCTAssertEqual(compact.edge, .below)
        XCTAssertEqual(expanded.edge, .below)
        XCTAssertEqual(compact.primaryRowRect, expanded.primaryRowRect)
        XCTAssertEqual(compact.rect.height, InlineAnnotationToolbarLayout.compactHeight)
        XCTAssertEqual(expanded.rect.height, InlineAnnotationToolbarLayout.expandedHeight)
        XCTAssertEqual(compact.rect.minY, expanded.rect.minY, accuracy: 0.001)
    }

    func testInlineToolbarNearBottomDoesNotTeleportWhenTogglingTextMode() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visibleFrame = CGRect(x: 0, y: 62, width: 1512, height: 882)
        let visibleTopLeft = InlineAnnotationToolbarLayout.visibleRectTopLeft(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )
        // safeMaxY = 38 + 882 - 16 = 904.
        // Place canvas.maxY = 810 -> 94pt room below (used to fit 58pt compact
        // but NOT 102pt expanded, teleporting from below to above on `.text`).
        let canvas = CGRect(x: 300, y: 510, width: 600, height: 300)

        let compact = InlineAnnotationToolbarLayout.placement(
            canvasRect: canvas,
            visibleRectTopLeft: visibleTopLeft,
            isExpanded: false
        )
        let expanded = InlineAnnotationToolbarLayout.placement(
            canvasRect: canvas,
            visibleRectTopLeft: visibleTopLeft,
            isExpanded: true
        )

        // Must choose `.above` up front for BOTH states, and keep primary row anchored!
        XCTAssertEqual(compact.edge, .above)
        XCTAssertEqual(expanded.edge, .above)
        XCTAssertEqual(compact.primaryRowRect, expanded.primaryRowRect)
        XCTAssertEqual(compact.rect.maxY, expanded.rect.maxY, accuracy: 0.001)
    }

    func testInlineToolbarClampsAgainstNotchMenuBarAndDock() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // 38pt notch/menubar at top, 62pt Dock at bottom, 70pt left Dock.
        let visibleFrame = CGRect(x: 70, y: 62, width: 1442, height: 882)
        let visibleTopLeft = InlineAnnotationToolbarLayout.visibleRectTopLeft(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame
        )
        let safeMinY = visibleTopLeft.minY + InlineAnnotationToolbarLayout.margin
        let safeMaxY = visibleTopLeft.maxY - InlineAnnotationToolbarLayout.margin
        let safeMinX = visibleTopLeft.minX + InlineAnnotationToolbarLayout.margin
        let safeMaxX = visibleTopLeft.maxX - InlineAnnotationToolbarLayout.margin

        // Canvas spanning almost the entire screen height near top-left.
        let canvas = CGRect(x: 10, y: 40, width: 500, height: 860)
        for isExpanded in [false, true] {
            let placement = InlineAnnotationToolbarLayout.placement(
                canvasRect: canvas,
                visibleRectTopLeft: visibleTopLeft,
                isExpanded: isExpanded
            )
            XCTAssertGreaterThanOrEqual(placement.rect.minY, safeMinY - 0.001)
            XCTAssertLessThanOrEqual(placement.rect.maxY, safeMaxY + 0.001)
            XCTAssertGreaterThanOrEqual(placement.rect.minX, safeMinX - 0.001)
            XCTAssertLessThanOrEqual(placement.rect.maxX, safeMaxX + 0.001)
        }
    }

    func testInlineStyleDefaultsSeedPersistedLineWidthPerTool() {
        let suiteName = "InlineAnnotationStyleDefaultsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(AnnotationTool.text.rawValue, forKey: "annotationLastTool")
        defaults.set(72.0, forKey: "annotationTextFontSize")
        defaults.set(28.0, forKey: "annotationBlockSize")
        defaults.set(34.0, forKey: "annotationCounterSize")
        defaults.set(50.0, forKey: "annotationHighlighterWidth")
        defaults.set(9.0, forKey: "annotationShapeWidth")
        defaults.set(StrokePattern.dashed.rawValue, forKey: "annotationStrokePattern")

        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedTool(defaults: defaults), .text)
        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedLineWidth(for: .text, defaults: defaults), 72)
        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedLineWidth(for: .pixelate, defaults: defaults), 28)
        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedLineWidth(for: .counter, defaults: defaults), 34)
        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedLineWidth(for: .highlighter, defaults: defaults), 50)
        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedLineWidth(for: .arrow, defaults: defaults), 9)
        XCTAssertEqual(InlineAnnotationStyleDefaults.persistedStrokePattern(defaults: defaults), .dashed)
    }

    func testInlineCanvasGeometryPreservesNativeRetinaScaleUnderIntegralCropExpansion() {
        // Fractional selection (300.4 x 200.3 pt) on 2x display -> `.integral`
        // crop produces 602 x 402 px (+1.2 / +1.4 px). Should snap to exact 0.5
        // display scale instead of 0.4985 resampling drift.
        let scale = InlineAnnotationCanvasGeometry.displayScale(
            imageSize: CGSize(width: 602, height: 402),
            screenLocalRect: CGRect(x: 100.3, y: 200.7, width: 300.4, height: 200.3),
            backingScaleFactor: 2
        )
        XCTAssertEqual(scale, 0.5, accuracy: 0.0001)

        // Non-native image size (e.g., unit-test 100x100 image in 100x100 rect
        // on 2x screen) falls back to CaptureDisplayGeometry.displayScale.
        let fallbackScale = InlineAnnotationCanvasGeometry.displayScale(
            imageSize: CGSize(width: 100, height: 100),
            screenLocalRect: CGRect(x: 0, y: 0, width: 100, height: 100),
            backingScaleFactor: 2
        )
        XCTAssertEqual(fallbackScale, 1.0, accuracy: 0.0001)
    }

    // MARK: - B7: Full AnnotationToolbar width stability

    func testFullAnnotationToolbarFittingWidthIsStableAcrossTools() {
        let dummyImage = NSImage(size: NSSize(width: 16, height: 16))
        var widths: [AnnotationTool: CGFloat] = [:]

        for tool in [AnnotationTool.counter, .highlighter, .rectangle, .line, .arrow, .text, .pixelate] {
            let view = AnnotationToolbar(
                currentTool: .constant(tool),
                currentColor: .constant(.red),
                lineWidth: .constant(4),
                strokePattern: .constant(.solid),
                arrowHead: .constant(.standard),
                filled: .constant(false),
                textFillEnabled: .constant(false),
                textOutlineEnabled: .constant(false),
                textStrokeEnabled: .constant(true),
                redactionMode: .constant(tool == .pixelate ? .solid : .pixelate),
                showBeautifyPanel: .constant(false),
                canUndo: false,
                canRedo: false,
                onUndo: {},
                onRedo: {},
                onSave: {},
                onCopy: {},
                onPin: {},
                dragThumbnail: dummyImage,
                onDragFileURL: { nil },
                onDragPreviewImage: { nil },
                onDragStarted: {},
                onDragEnded: {},
                isDragDisabled: false,
                onCancel: {},
                onCrop: {}
            )
            let hosting = NSHostingView(rootView: view)
            hosting.layoutSubtreeIfNeeded()
            widths[tool] = hosting.fittingSize.width
        }

        let reference = try! XCTUnwrap(widths[.arrow])
        for (tool, width) in widths {
            XCTAssertEqual(
                width,
                reference,
                accuracy: 1.0,
                "Toolbar fitting width changed for tool \(tool): \(width) vs arrow \(reference)"
            )
        }
    }

    // MARK: - C5: CropEditorView, CropAreaView & ZoomableScrollContainer

    func testCropEditorFitScaleUsesSymmetricPaddingWithoutDuplicateToolbarSubtraction() {
        let imageSize = CGSize(width: 2000, height: 1000)
        let viewport = CGSize(width: 1000, height: 500)

        let cropScale = CropEditorView.fitScale(imageSize: imageSize, available: viewport)
        let editorScale = AnnotationEditorWindowGeometry.fitZoomScale(
            contentPixelSize: imageSize,
            availableViewportSize: viewport
        )

        // Must match AnnotationEditorView's fit scale (0.48) rather than
        // subtracting an extra 80pt toolbar height ((500 - 80) / 1000 = 0.42).
        XCTAssertEqual(cropScale, editorScale, accuracy: 0.0001)
        XCTAssertEqual(cropScale, 0.48, accuracy: 0.0001)
    }

    func testZoomableScrollViewCompensatesClipOriginWhenCanvasOriginExpandsTopLeft() {
        let scrollView = FocalZoomScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        scrollView.documentView = docView
        scrollView.currentScale = 2.0
        scrollView.lastCanvasOrigin = .zero

        // Pan to (100, 80) in document coordinates.
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 100, y: 80))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        // User draws an annotation extending 40px left and 25px above (0, 0).
        // At zoomScale 2.0, document grows by (+80, +50) and canvasOrigin shifts
        // from (0, 0) to (-40, -25).
        scrollView.syncDocumentSize(
            CGSize(width: 1080, height: 850),
            canvasOrigin: CGPoint(x: -40, y: -25)
        )

        // Clip origin must shift by -ΔcanvasOrigin * scale = (+80, +50) -> (180, 130)
        // so image pixel (0, 0) remains at the exact same viewport location.
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 180, accuracy: 0.5)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 130, accuracy: 0.5)

        // Shrinking back to origin (0, 0) restores clip origin to (100, 80).
        scrollView.syncDocumentSize(
            CGSize(width: 1000, height: 800),
            canvasOrigin: .zero
        )
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 100, accuracy: 0.5)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 80, accuracy: 0.5)
    }

    func testZoomableScrollViewPreservesImagePositionWhenShrinkingFromRightBottomLimit() {
        let scrollView = FocalZoomScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        // 500x400 image at 2.0x (1000x800) with overflowing top-left annotation (-40, -25) -> 1080x850.
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 1080, height: 850))
        scrollView.documentView = docView
        scrollView.currentScale = 2.0
        scrollView.lastCanvasOrigin = CGPoint(x: -40, y: -25)

        // Scroll all the way to the right/bottom limit (680, 550):
        // viewport top-left shows image pixel (680/2 - 40, 550/2 - 25) = (300, 250).
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 680, y: 550))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        // Delete the overflowing annotation: canvasOrigin returns to (0, 0), doc shrinks to 1000x800.
        // Reading previousOrigin BEFORE setFrameSize ensures we land at (600, 500) -> image pixel (300, 250),
        // rather than letting setFrameSize clamp to (600, 500) and then subtracting (80, 50) a second time to (520, 450).
        scrollView.syncDocumentSize(
            CGSize(width: 1000, height: 800),
            canvasOrigin: .zero
        )

        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 600, accuracy: 0.5)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 500, accuracy: 0.5)
    }

    func testZoomableScrollViewPreservesImagePositionWhenGrowingOutOfCenteredState() {
        let scrollView = FocalZoomScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scrollView.contentView = CenteringClipView()
        // Image fits inside viewport: 360x260 at 1.0x -> centered clip origin is (-20, -20).
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 260))
        scrollView.documentView = docView
        scrollView.currentScale = 1.0
        scrollView.lastCanvasOrigin = .zero
        scrollView.layoutSubtreeIfNeeded()
        scrollView.recenterIfContentFits()
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, -20, accuracy: 0.5)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, -20, accuracy: 0.5)

        // Annotation expands 60px top/left and 40px bottom/right -> 460x360 (> viewport), canvasOrigin (-60, -60).
        // Image (0, 0) was at viewport (+20, +20); at doc (+60, +60), clip origin must be (+40, +40) so
        // image (0, 0) stays at viewport (60 - 40, 60 - 40) = (+20, +20) instead of jumping to (0, 0).
        scrollView.syncDocumentSize(
            CGSize(width: 460, height: 360),
            canvasOrigin: CGPoint(x: -60, y: -60)
        )

        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 40, accuracy: 0.5)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 40, accuracy: 0.5)
    }

    func testCropAreaViewUpdateNSViewIgnoresStaleBindingWhileDraggingAndWhileDispatchPending() throws {
        let initialRect = CGRect(x: 50, y: 50, width: 200, height: 150)
        let model = CropAreaTestHostModel(cropRect: initialRect)
        let hostingView = NSHostingView(rootView: CropAreaTestHostView(model: model))
        hostingView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()

        let nsView = try XCTUnwrap(hostingView.firstSubview(of: CropAreaNSView.self))
        XCTAssertEqual(nsView.cropRect, initialRect)
        XCTAssertFalse(nsView.isDragging)

        // 1. Start dragging the bottom-right handle (250, 200 in flipped coords -> y = 100 in window coords).
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 250, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        nsView.mouseDown(with: downEvent)
        XCTAssertTrue(nsView.isDragging)

        let dragEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 290, y: 70),
            modifierFlags: [],
            timestamp: 0.016,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        nsView.mouseDragged(with: dragEvent)
        let draggedRect = nsView.cropRect
        XCTAssertNotEqual(draggedRect, initialRect)
        // Binding is still stale N-1 (`initialRect`) because onCropRectChanged dispatches async.
        XCTAssertEqual(model.cropRect, initialRect)

        // Force SwiftUI to run CropAreaView.updateNSView while dragging with stale binding.
        model.zoomScale = 1.01
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            nsView.cropRect,
            draggedRect,
            "updateNSView must not snap cropRect back to stale N-1 binding while isDragging is true"
        )

        // 2. End drag: isDragging becomes false, but pendingDispatchedCount is still > 0 until main queue drains.
        let upEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 290, y: 70),
            modifierFlags: [],
            timestamp: 0.032,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))
        nsView.mouseUp(with: upEvent)
        XCTAssertFalse(nsView.isDragging)
        XCTAssertEqual(model.cropRect, initialRect)

        // Force SwiftUI updateNSView again BEFORE draining DispatchQueue.main.async.
        model.zoomScale = 1.02
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            nsView.cropRect,
            draggedRect,
            "updateNSView must not snap cropRect backwards while async binding updates are still pending"
        )

        // 3. Drain main queue: binding catches up to draggedRect, and subsequent external updates apply cleanly.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(model.cropRect, draggedRect)

        let externalRect = CGRect(x: 20, y: 20, width: 300, height: 220)
        model.cropRect = externalRect
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            nsView.cropRect,
            externalRect,
            "External binding updates (e.g. undo/preset) must apply once drag and pending dispatches finish"
        )
    }
}

@MainActor
private final class CropAreaTestHostModel: ObservableObject {
    @Published var cropRect: CGRect
    @Published var zoomScale: CGFloat = 1.0

    init(cropRect: CGRect) {
        self.cropRect = cropRect
    }
}

private struct CropAreaTestHostView: View {
    @ObservedObject var model: CropAreaTestHostModel

    var body: some View {
        CropAreaView(
            cropRect: $model.cropRect,
            imageSize: CGSize(width: 400, height: 300),
            zoomScale: model.zoomScale,
            aspectRatio: nil,
            snapEnabled: false
        )
        .frame(width: 400, height: 300)
    }
}
