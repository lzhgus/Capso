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

    func testCropAreaViewDoesNotOverwriteCropRectWhileDragging() {
        let nsView = CropAreaNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        nsView.imageSize = CGSize(width: 400, height: 300)
        nsView.zoomScale = 1.0
        nsView.cropRect = CGRect(x: 50, y: 50, width: 200, height: 150)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = nsView

        XCTAssertFalse(nsView.isDragging)

        // Simulate mouseDown on bottom-right handle (250, 200 in flipped coords -> y = 100 in window coords).
        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 250, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )!
        nsView.mouseDown(with: downEvent)
        XCTAssertTrue(nsView.isDragging)

        // Simulate drag to (290, 230 in flipped coords -> y = 70 in window coords).
        let dragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 290, y: 70),
            modifierFlags: [],
            timestamp: 0.016,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        )!
        nsView.mouseDragged(with: dragEvent)
        let draggedRect = nsView.cropRect
        XCTAssertNotEqual(draggedRect, CGRect(x: 50, y: 50, width: 200, height: 150))

        // Verify mouseUp ends dragging state cleanly.
        let upEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 290, y: 70),
            modifierFlags: [],
            timestamp: 0.032,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        )!
        nsView.mouseUp(with: upEvent)
        XCTAssertFalse(nsView.isDragging)
        XCTAssertEqual(nsView.cropRect, draggedRect)
    }
}
