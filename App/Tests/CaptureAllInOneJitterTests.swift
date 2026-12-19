import AppKit
import AnnotationKit
import CaptureKit
import SharedKit
import XCTest

@testable import Capso

@MainActor
final class CaptureAllInOneJitterTests: XCTestCase {
    // MARK: - A1: Canvas 1:1 alignment without 2pt inset

    func testCanvasWindowAligns1To1WithSelectionRectWithoutInset() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let selection = CGRect(x: 120, y: 140, width: 320, height: 200)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        overlay.show(
            sourceImage: try makeImage(width: 640, height: 400),
            selectionRect: selection
        )

        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        let expectedFrame = CGRect(
            x: screen.frame.minX + selection.minX,
            y: screen.frame.minY + selection.minY,
            width: selection.width,
            height: selection.height
        )
        XCTAssertEqual(canvasWindow.frame, expectedFrame)
    }

    func testCanvasWindowUpdatesOnSingleRetinaPixelHalfPointMove() throws {
        // SPEC-2: Default frame equality tolerance must NOT swallow 0.5pt (2x Retina)
        // or 0.333pt (3x Retina) moves/resizes.
        let base = CGRect(x: 100.0, y: 120.0, width: 200.0, height: 150.0)
        XCTAssertFalse(
            CaptureAllInOneAnnotationOverlay.framesApproximatelyEqual(
                base,
                CGRect(x: 100.5, y: 120.0, width: 200.0, height: 150.0)
            )
        )
        XCTAssertFalse(
            CaptureAllInOneAnnotationOverlay.framesApproximatelyEqual(
                base,
                CGRect(x: 100.333, y: 120.0, width: 200.0, height: 150.0)
            )
        )
        XCTAssertTrue(
            CaptureAllInOneAnnotationOverlay.framesApproximatelyEqual(
                base,
                CGRect(x: 100.005, y: 120.0, width: 200.0, height: 150.0)
            )
        )

        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        overlay.show(
            sourceImage: try makeImage(width: 400, height: 300),
            selectionRect: base
        )

        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        let initialFrame = canvasWindow.frame

        // Resizing by 0.5pt must invoke setFrame (not be swallowed by the old 0.5 tolerance).
        let halfPointResize = CGRect(x: 100.0, y: 120.0, width: 200.5, height: 150.5)
        overlay.update(
            sourceImage: try makeImage(width: 401, height: 301),
            selectionRect: halfPointResize,
            isLiveDrag: true
        )
        XCTAssertNotEqual(canvasWindow.frame, initialFrame)

        // All-in-One toolbar aligns fractional selections to whole points on 1x/2x/3x
        // screens so canvasWindow.frame matches selectionRect 1:1 without AppKit rounding.
        let halfPointShift = CGRect(x: 100.5, y: 120.5, width: 200.0, height: 150.0)
        let frozenImage = try makeImage(width: Int(screen.frame.width * 2), height: Int(screen.frame.height * 2))
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: halfPointShift,
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar.close() }
        toolbar.show()

        let alignedCanvasWindow = try XCTUnwrap(toolbar.annotationOverlay?.canvasWindow)
        let alignedSelection = try XCTUnwrap(toolbar.selectionOverlayView?.currentSelectionRect)
        XCTAssertEqual(
            alignedCanvasWindow.frame,
            CGRect(
                x: screen.frame.minX + alignedSelection.minX,
                y: screen.frame.minY + alignedSelection.minY,
                width: alignedSelection.width,
                height: alignedSelection.height
            )
        )
    }

    // MARK: - A3: Retina 2x objectOffset preserves screen-space position

    func testRetina2xMovePreservesAnnotationScreenPosition() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        // 2x Retina: 200x150 pt selection -> 400x300 px image (displayScale == 0.5).
        let initialRect = CGRect(x: 100, y: 100, width: 200, height: 150)
        overlay.show(
            sourceImage: try makeImage(width: 400, height: 300),
            selectionRect: initialRect
        )

        let document = try XCTUnwrap(overlay.annotationDocument)
        let rectObj = RectangleObject(rect: CGRect(x: 80, y: 60, width: 120, height: 80))
        document.addObject(rectObj)

        // Move selection right by +20pt (+40px) and up by +10pt (+20px).
        let movedRect = CGRect(x: 120, y: 110, width: 200, height: 150)
        overlay.update(
            sourceImage: try makeImage(width: 400, height: 300),
            selectionRect: movedRect
        )

        XCTAssertEqual(rectObj.rect.origin.x, 40, accuracy: 0.5)
        XCTAssertEqual(rectObj.rect.origin.y, 80, accuracy: 0.5)
    }

    // MARK: - A4: Synchronous canvas sourceImage/zoom update & transparent backdrop

    func testEmbeddedCanvasUsesTransparentBackdropAndSyncsSourceImageImmediatelyOnUpdate() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        let initialRect = CGRect(x: 100, y: 120, width: 200, height: 150)
        let image1 = try makeImage(width: 400, height: 300)
        overlay.show(sourceImage: image1, selectionRect: initialRect)

        let canvasWindow = try XCTUnwrap(overlay.canvasWindow)
        let canvasView = try XCTUnwrap(canvasWindow.contentView?.firstSubview(of: AnnotationCanvasNSView.self))
        XCTAssertTrue(canvasView.usesTransparentBackdrop)
        XCTAssertNil(canvasView.backdropLayerView.layer?.backgroundColor)
        XCTAssertTrue(canvasView.transparencyBackdropLayer.isHidden)

        // Resize synchronously: new image must be bound to sourceImageBackingLayer IMMEDIATELY
        // without waiting for SwiftUI's async @Published turn, and checkerboard stays hidden.
        let expandedRect = CGRect(x: 100, y: 120, width: 320, height: 220)
        let image2 = try makeImage(width: 640, height: 440)
        overlay.update(sourceImage: image2, selectionRect: expandedRect, isLiveDrag: true)

        XCTAssertTrue((canvasView.sourceImageBackingLayer.contents as AnyObject?) === (image2 as AnyObject))
        XCTAssertEqual(canvasView.zoomScale, 0.5, accuracy: 0.001)
        XCTAssertTrue(canvasView.transparencyBackdropLayer.isHidden)
        XCTAssertNil(canvasView.backdropLayerView.layer?.backgroundColor)
    }

    // MARK: - A5: Fractional selection aligns to native Retina displayScale

    func testAllInOneToolbarWindowPixelAlignsFractionalSelectionToNativeScale() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenWidth = Int(screen.frame.width * 2)
        let frozenHeight = Int(screen.frame.height * 2)
        let frozenImage = try makeImage(width: frozenWidth, height: frozenHeight)

        let fractionalSelection = CGRect(x: 100.3, y: 150.7, width: 240.4, height: 180.6)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: fractionalSelection,
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar.close() }

        toolbar.show()
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        XCTAssertEqual(session.displayScale, 0.5, accuracy: 0.0001)
    }

    // MARK: - Shared Contract: Unified 0.38 dimming alpha & synchronous show()

    func testAllInOneSelectionOverlayUsesUnified038DimAlpha() throws {
        let view = AllInOneSelectionOverlayView(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            minSelectionSize: CGSize(width: 24, height: 24),
            activePreset: .freeform
        )
        let fillAlpha = try XCTUnwrap(view.dimBackdropLayer.fillColor?.alpha)
        XCTAssertEqual(fillAlpha, 0.38, accuracy: 0.001)
    }

    func testAllInOneSelectionOverlayBorderMatchesCaptureOverlayStyle() throws {
        let view = AllInOneSelectionOverlayView(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            minSelectionSize: CGSize(width: 24, height: 24),
            activePreset: .freeform
        )
        XCTAssertEqual(view.selectionOuterBorderLayer.borderWidth, 1.5, accuracy: 0.01)
        XCTAssertEqual(view.selectionOuterBorderLayer.borderColor?.alpha ?? 0, 0.90, accuracy: 0.01)
        XCTAssertEqual(view.selectionOuterBorderLayer.shadowOpacity, 0.5, accuracy: 0.01)
        XCTAssertEqual(view.selectionOuterBorderLayer.shadowRadius, 5.0, accuracy: 0.01)

        let shadowPath = try XCTUnwrap(view.selectionOuterBorderLayer.shadowPath)
        let shadowBounds = view.selectionOuterBorderLayer.bounds
        XCTAssertFalse(
            shadowPath.contains(CGPoint(x: shadowBounds.midX, y: shadowBounds.midY), using: .winding),
            "Hollow shadowPath must keep selection interior unshadowed"
        )
        XCTAssertEqual(view.selectionInnerBorderLayer.borderWidth, 1.0, accuracy: 0.01)
        XCTAssertEqual(view.selectionInnerBorderLayer.borderColor?.alpha ?? 0, 0.30, accuracy: 0.01)
    }

    // MARK: - B1 + B2: Zero first-show jump & zero vertical hop / stranded height on subbar toggle

    func testUnifiedToolbarFirstShowFrameStableAndSubbarTogglePreservesMainBarAnchor() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        let selection = CGRect(
            x: max(100, (screen.frame.width - 360) / 2),
            y: max(220, (screen.frame.height - 240) / 2),
            width: 360,
            height: 240
        )
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selection,
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        defer { toolbar.close() }

        toolbar.show()
        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let toolbarWindow = try XCTUnwrap(overlay.toolbarWindow)
        let session = try XCTUnwrap(overlay.session)

        // B1: Frame immediately after show() must already match settled frame after run-loop pump.
        let initialFrame = toolbarWindow.frame
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(toolbarWindow.frame.origin.x, initialFrame.origin.x, accuracy: 0.5)
        XCTAssertEqual(toolbarWindow.frame.origin.y, initialFrame.origin.y, accuracy: 0.5)
        XCTAssertEqual(toolbarWindow.frame.width, initialFrame.width, accuracy: 0.5)
        XCTAssertEqual(toolbarWindow.frame.height, initialFrame.height, accuracy: 0.5)

        // B2: Opening a tool subbar keeps mainBar's anchor edge locked (maxY when .below, minY when .above).
        session.tapSlot(.shape)
        let openFrameImmediate = toolbarWindow.frame
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let openFrameSettled = toolbarWindow.frame

        if session.subbarPointsUp {
            XCTAssertEqual(openFrameImmediate.maxY, initialFrame.maxY, accuracy: 0.5)
            XCTAssertEqual(openFrameSettled.maxY, initialFrame.maxY, accuracy: 0.5)
        } else {
            XCTAssertEqual(openFrameImmediate.minY, initialFrame.minY, accuracy: 0.5)
            XCTAssertEqual(openFrameSettled.minY, initialFrame.minY, accuracy: 0.5)
        }
        XCTAssertGreaterThan(openFrameImmediate.height, initialFrame.height)

        // B3: Switching from narrow Counter to wide Arrow keeps panel width stable (no sideways main bar shift).
        session.tapSlot(.counter)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let counterFrame = toolbarWindow.frame

        session.tapSlot(.vector)
        session.selectSubtool(.arrow)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let arrowFrame = toolbarWindow.frame

        let counterMainBarLeft = counterFrame.minX + CaptureAllInOneAnnotationOverlay.shadowPadding.width + session.mainBarLeadInContent
        let arrowMainBarLeft = arrowFrame.minX + CaptureAllInOneAnnotationOverlay.shadowPadding.width + session.mainBarLeadInContent
        XCTAssertEqual(counterMainBarLeft, arrowMainBarLeft, accuracy: 1.0)

        // B2: Closing subbar immediately collapses back to initialFrame without getting stranded.
        session.tapSlot(.vector)
        let closedFrameImmediate = toolbarWindow.frame
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let closedFrameSettled = toolbarWindow.frame

        XCTAssertEqual(closedFrameImmediate.height, initialFrame.height, accuracy: 0.5)
        XCTAssertEqual(closedFrameSettled.height, initialFrame.height, accuracy: 0.5)
        XCTAssertEqual(closedFrameSettled.origin.y, initialFrame.origin.y, accuracy: 0.5)
    }

    // MARK: - Helpers

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: max(1, width),
            height: max(1, height),
            bitsPerComponent: 8,
            bytesPerRow: max(1, width) * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
