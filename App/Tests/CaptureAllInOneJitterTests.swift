import AppKit
import AnnotationKit
import CaptureKit
import Combine
import SharedKit
import SwiftUI
import Synchronization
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
        XCTAssertFalse(view.dimBackdropLayer is CAShapeLayer, "All-in-One dim backdrop must use 4 GPU strip CALayers")
        XCTAssertEqual(view.dimBackdropStripLayers.count, 4)
        for strip in view.dimBackdropStripLayers {
            XCTAssertFalse(strip is CAShapeLayer)
            let fillAlpha = try XCTUnwrap(strip.backgroundColor?.alpha)
            XCTAssertEqual(fillAlpha, 0.38, accuracy: 0.001)
            XCTAssertFalse(strip.isHidden)
        }
        // Moving selection without resizing must reuse the cached hollow shadowPath.
        let initialShadowPath = try XCTUnwrap(view.selectionOuterBorderLayer.shadowPath)
        view.setSelectionRect(CGRect(x: 140, y: 130, width: 200, height: 150))
        XCTAssertTrue(view.selectionOuterBorderLayer.shadowPath === initialShadowPath)
    }

    func testDirectCanvasSyncDoesNotEmitCanvasGeometryObjectWillChange() throws {
        let image1 = try makeImage(width: 400, height: 300)
        let image2 = try makeImage(width: 420, height: 310)
        let session = AllInOneAnnotationSession(sourceImage: image1, displayScale: 0.5)

        var willChangeCount = 0
        let cancellable = session.canvasGeometry.objectWillChange.sink { _ in
            willChangeCount += 1
        }
        defer { cancellable.cancel() }

        session.replaceSourceImage(image2, displayScale: 0.5, isLiveDrag: true, syncedCanvasDirectly: true)
        XCTAssertEqual(willChangeCount, 0, "Direct canvas sync during live drag must not trigger SwiftUI objectWillChange")

        session.replaceSourceImage(image1, displayScale: 0.5, isLiveDrag: false, syncedCanvasDirectly: false)
        XCTAssertEqual(willChangeCount, 1, "Non-direct updates must still trigger canvasRefreshTrigger")
    }

    func testSelectionMouseMonitorsOnlyActiveWhenPassingThroughSelectionBody() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let frozenImage = try makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        var activeMasks: [Int: NSEvent.EventTypeMask] = [:]
        var nextToken = 1
        let registrar = EventMonitorRegistrar(
            addGlobal: { mask, _ in
                let token = nextToken
                nextToken += 1
                activeMasks[token] = mask
                return token
            },
            addLocal: { mask, _ in
                let token = nextToken
                nextToken += 1
                activeMasks[token] = mask
                return token
            },
            remove: { token in
                if let id = token as? Int {
                    activeMasks.removeValue(forKey: id)
                }
            }
        )

        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            screen: screen,
            presets: [.freeform],
            activePreset: .freeform,
            frozenImage: frozenImage
        )
        toolbar.eventMonitorRegistrar = registrar
        defer { toolbar.close() }

        toolbar.show()
        // Idle (no tool active): only the 3 keyboard monitors should be installed, no mouse monitors.
        XCTAssertFalse(activeMasks.values.contains(where: { $0.contains(.mouseMoved) }))

        // Activating a tool enables pass-through and installs global + local selection mouse monitors.
        let session = try XCTUnwrap(toolbar.annotationOverlay?.session)
        session.tapSlot(.shape)
        XCTAssertEqual(activeMasks.values.filter { $0.contains(.mouseMoved) }.count, 2)

        // Deactivating the tool uninstalls the selection mouse monitors.
        session.deactivateTool()
        XCTAssertFalse(activeMasks.values.contains(where: { $0.contains(.mouseMoved) }))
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

    func testStagedStillRowUsesSelectionLeadingEdgeAndMeasuredSlotCenters() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let selection = CGRect(x: visible.minX + 24, y: visible.minY + 150, width: 300, height: 180)
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selection, screen: screen, presets: [.freeform], activePreset: .freeform,
            frozenImage: try makeImage(width: Int(screen.frame.width), height: Int(screen.frame.height))
        )
        defer { toolbar.close() }
        toolbar.onOpenStudio = { _, _, _ in }
        toolbar.onSubtitles = { _ in }
        toolbar.show()

        let overlay = try XCTUnwrap(toolbar.annotationOverlay)
        let session = try XCTUnwrap(overlay.session)
        let panel = try XCTUnwrap(overlay.toolbarWindow)
        let padding = CaptureAllInOneAnnotationOverlay.shadowPadding
        let row = panel.frame.insetBy(dx: padding.width, dy: padding.height)
        XCTAssertEqual(row.height, 44)
        XCTAssertEqual(row.minX, screen.frame.minX + selection.minX, accuracy: 0.5)
        XCTAssertEqual(row.width, session.measuredMainBarWidth, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(panel.contentView).fittingSize.width, panel.frame.width, accuracy: 1)

        let rail = NSHostingView(rootView: CaptureStageModeSwitcher(activeMode: .still, onSelect: { _ in }))
        // 8pt inset, two 2pt gaps around a 7pt divider, then half a 30pt slot.
        let firstCenter = rail.fittingSize.width + 34
        for (index, slot) in AllInOneToolSlot.allCases.enumerated() {
            XCTAssertEqual(try XCTUnwrap(session.slotCenters[slot]), firstCenter + CGFloat(index) * 32, accuracy: 1)
        }

        session.tapSlot(.shape)
        XCTAssertEqual(panel.frame.height - 2 * padding.height, 44 + 4 + 48)
        let atRight = CGRect(x: visible.maxX - 300, y: selection.minY, width: 300, height: 180)
        overlay.repositionToolbar(selectionRect: atRight)
        let content = panel.frame.insetBy(dx: padding.width, dy: padding.height)
        let mainLeft = content.minX + session.mainBarLeadInContent
        XCTAssertEqual(mainLeft + session.measuredMainBarWidth, screen.visibleFrame.maxX - 12, accuracy: 0.5)
        let anchor = try XCTUnwrap(session.slotCenters[session.subbarAnchorSlot])
        let subbarWidth: CGFloat = 580
        let layout = CaptureChromeLayout.subbarHorizontalLayout(
            containerWidth: content.width, mainBarWidth: session.measuredMainBarWidth,
            subbarWidth: subbarWidth, anchorXInMainBar: anchor,
            mainBarLeftInContainer: session.mainBarLeadInContent
        )
        let tip = content.midX + layout.subbarOffsetX - subbarWidth / 2 + layout.caretXInSubbar
        XCTAssertEqual(tip, mainLeft + firstCenter + 32, accuracy: 1)
    }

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
        let counterLead = session.mainBarLeadInContent

        session.tapSlot(.vector)
        session.selectSubtool(.arrow)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let arrowFrame = toolbarWindow.frame

        let counterMainBarLeft = counterFrame.minX + CaptureAllInOneAnnotationOverlay.shadowPadding.width + counterLead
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

    // MARK: - P0-9: Drag short-circuit, local handle layers, fast toolbar origin move, toolbar isolation

    func testSelectionDragShortCircuitsUnchangedAlignedRectAndUsesLocalHandleLayers() throws {
        let view = AllInOneSelectionOverlayView(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            selectionRect: CGRect(x: 100, y: 100, width: 200, height: 150),
            minSelectionSize: CGSize(width: 24, height: 24),
            activePreset: .freeform
        )
        view.alignSelectionRect = { rect in
            CGRect(
                x: rect.origin.x.rounded(),
                y: rect.origin.y.rounded(),
                width: rect.size.width.rounded(),
                height: rect.size.height.rounded()
            )
        }

        // Handle layers must be local 7×7pt layers with a fixed circular shadowPath.
        XCTAssertEqual(view.selectionHandleLayers.count, 8)
        for handle in view.selectionHandleLayers {
            XCTAssertEqual(handle.bounds, CGRect(x: 0, y: 0, width: 7, height: 7))
            XCTAssertNotNil(handle.path)
            XCTAssertNotNil(handle.shadowPath)
        }

        var previewCalls = 0
        var finalCalls = 0
        view.onSelectionPreviewChanged = { _ in previewCalls += 1 }
        view.onSelectionChanged = { _ in finalCalls += 1 }

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 200, y: 175),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        view.mouseDown(with: down)

        // Sub-pixel jitter that rounds back to the identical selection rect must short-circuit.
        for dx in [0.1, 0.2, 0.3, 0.1] {
            let drag = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: 200 + dx, y: 175),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
            view.mouseDragged(with: drag)
        }
        XCTAssertEqual(previewCalls, 0)

        // A real 5pt move triggers exactly one preview callback.
        let moved = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 205, y: 175),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        view.mouseDragged(with: moved)
        XCTAssertEqual(previewCalls, 1)

        // mouseUp still delivers .final even if the rect hasn't changed since the last .live drag.
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 205, y: 175),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        view.mouseUp(with: up)
        XCTAssertEqual(finalCalls, 1)
    }

    func testLiveDragToolbarRepositionUsesFastOriginMoveAndDoesNotInvalidateToolbarSession() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let selection = CGRect(
            x: max(120, (screen.frame.width - 320) / 2),
            y: max(220, (screen.frame.height - 200) / 2),
            width: 320,
            height: 200
        )
        let overlay = CaptureAllInOneAnnotationOverlay(screen: screen)
        defer { overlay.close() }

        overlay.show(
            sourceImage: try makeImage(width: 640, height: 400),
            selectionRect: selection
        )
        let session = try XCTUnwrap(overlay.session)

        var sessionChanges = 0
        let cancellable = session.objectWillChange.sink { _ in
            sessionChanges += 1
        }
        defer { cancellable.cancel() }

        // Small horizontal drag that keeps toolbar size, edge, and anchor unchanged.
        let moved = selection.offsetBy(dx: 12, dy: 0)
        overlay.update(
            sourceImage: try makeImage(width: 640, height: 400),
            selectionRect: moved,
            isLiveDrag: true
        )

        XCTAssertEqual(
            sessionChanges,
            0,
            "High-frequency canvas geometry updates must not publish on AllInOneAnnotationSession"
        )
        XCTAssertEqual(overlay.liveToolbarFastOriginMoveCountForTesting, 1)
        XCTAssertEqual(overlay.fullToolbarLayoutPassCountForTesting, 0)
    }

    // MARK: - P1-2: On-demand highlighter OCR with version guard and cancellation

    func testHighlighterOCRIsOnDemandVersionGuardedAndCancellable() async throws {
        let imageA = try makeImage(width: 200, height: 120)
        let imageB = try makeImage(width: 240, height: 140)
        let regionA = [CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.1)]
        let regionB = [CGRect(x: 0.5, y: 0.5, width: 0.4, height: 0.1)]

        let callCount = Mutex(0)
        let firstCallContinuation = Mutex<CheckedContinuation<[CGRect], Error>?>(nil)

        let session = AllInOneAnnotationSession(
            sourceImage: imageA,
            displayScale: 1.0,
            recognizeTextRegions: { image in
                let call = callCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if call == 1 {
                    // Suspend first OCR (for imageA) so we can verify stale result rejection.
                    return try await withCheckedThrowingContinuation { cont in
                        firstCallContinuation.withLock { $0 = cont }
                    }
                }
                return image === imageB ? regionB : regionA
            }
        )
        defer { session.invalidate() }

        // Opening session and picking non-highlighter tools must not run OCR.
        XCTAssertEqual(callCount.withLock { $0 }, 0)
        session.switchTool(.rectangle)
        session.switchTool(.arrow)
        XCTAssertEqual(callCount.withLock { $0 }, 0)

        // Switching to highlighter triggers OCR #1 for imageA.
        session.switchTool(.highlighter)
        for _ in 0..<20 where firstCallContinuation.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        // Replacing source image clears regions, increments version, and triggers OCR #2 for imageB.
        session.replaceSourceImage(imageB, displayScale: 1.0)
        XCTAssertTrue(session.textRegions.isEmpty)

        // Wait for OCR #2 (imageB) to complete.
        for _ in 0..<30 where session.textRegions != regionB {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.textRegions, regionB)
        XCTAssertEqual(callCount.withLock { $0 }, 2)

        // Now resolve stale OCR #1 (imageA) late -> must NOT overwrite regionB.
        firstCallContinuation.withLock { cont in
            cont?.resume(returning: regionA)
            cont = nil
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(session.textRegions, regionB, "Stale OCR coordinates must never overwrite newer image regions")

        // Switching away and back to highlighter on the same image reuses cached regions without re-running OCR.
        session.switchTool(.rectangle)
        session.switchTool(.highlighter)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(callCount.withLock { $0 }, 2)
        XCTAssertEqual(session.textRegions, regionB)
    }

    func testHighlighterOCRStartsImmediatelyWhenInitialToolIsHighlighterAndStopsOnInvalidate() async throws {
        let image = try makeImage(width: 200, height: 120)
        let region = [CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.1)]
        let continuation = Mutex<CheckedContinuation<[CGRect], Error>?>(nil)
        let callCount = Mutex(0)

        let session = AllInOneAnnotationSession(
            sourceImage: image,
            displayScale: 1.0,
            initialTool: .highlighter,
            recognizeTextRegions: { _ in
                callCount.withLock { $0 += 1 }
                return try await withCheckedThrowingContinuation { cont in
                    continuation.withLock { $0 = cont }
                }
            }
        )

        for _ in 0..<20 where continuation.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        session.invalidate()
        continuation.withLock { cont in
            cont?.resume(returning: region)
            cont = nil
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(session.textRegions.isEmpty, "Invalidated session must ignore late OCR completions")
    }

    // MARK: - SPEC-7: Same-image rapid OCR restart A/B must not clear each other's task handle

    func testHighlighterOCRSameImageRapidToggleDoesNotClearReplacementTaskHandle() async throws {
        let image = try makeImage(width: 200, height: 120)
        let regionA = [CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1)]
        let regionB = [CGRect(x: 0.6, y: 0.6, width: 0.2, height: 0.1)]

        let continuations = Mutex<[CheckedContinuation<[CGRect], Error>]>([])
        let session = AllInOneAnnotationSession(
            sourceImage: image,
            displayScale: 1.0,
            recognizeTextRegions: { _ in
                try await withCheckedThrowingContinuation { cont in
                    continuations.withLock { $0.append(cont) }
                }
            }
        )
        defer { session.invalidate() }

        // Start OCR task A on image.
        session.switchTool(.highlighter)
        for _ in 0..<20 where continuations.withLock({ $0.count < 1 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.hasActiveOCRTaskForTesting)

        // Rapidly switch away (cancels A) and back to highlighter on the SAME image (starts B).
        session.switchTool(.rectangle)
        session.switchTool(.highlighter)
        for _ in 0..<20 where continuations.withLock({ $0.count < 2 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.hasActiveOCRTaskForTesting)

        // Task A finishes late with an error (CancellationError) -> must NOT clear task B's handle.
        let contA = continuations.withLock { $0[0] }
        contA.resume(throwing: CancellationError())
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(session.hasActiveOCRTaskForTesting, "Cancelled task A must not clear task B's ocrTask handle")
        XCTAssertTrue(session.textRegions.isEmpty)

        // Switching to another tool and back starts a third task C; late success of B must not clear C or overwrite.
        session.switchTool(.arrow)
        session.switchTool(.highlighter)
        for _ in 0..<20 where continuations.withLock({ $0.count < 3 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.hasActiveOCRTaskForTesting)

        let contB = continuations.withLock { $0[1] }
        contB.resume(returning: regionA)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(session.hasActiveOCRTaskForTesting, "Stale task B success must not clear task C's ocrTask handle")
        XCTAssertTrue(session.textRegions.isEmpty)

        // Completing active task C populates regions and clears ocrTask.
        let contC = continuations.withLock { $0[2] }
        contC.resume(returning: regionB)
        for _ in 0..<30 where session.textRegions != regionB {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.textRegions, regionB)
        XCTAssertFalse(session.hasActiveOCRTaskForTesting)
    }

    // MARK: - SPEC-9: All-in-One tool switch/deactivate refreshes canvas when clearing selection

    func testSwitchToolAndDeactivateToolRefreshCanvasWhenClearingSelection() throws {
        let image = try makeImage(width: 400, height: 300)
        let session = AllInOneAnnotationSession(sourceImage: image, displayScale: 1.0)
        defer { session.invalidate() }

        let rectObj = RectangleObject(rect: CGRect(x: 40, y: 40, width: 100, height: 60))
        session.document.addObject(rectObj)
        session.document.selectObject(id: rectObj.id)
        XCTAssertEqual(session.document.selectedObjectID, rectObj.id)

        let triggerBeforeSwitch = session.refreshTrigger
        session.switchTool(.arrow)
        XCTAssertNil(session.document.selectedObjectID)
        XCTAssertEqual(
            session.refreshTrigger,
            triggerBeforeSwitch + 1,
            "Clearing a live selection on switchTool must invalidate the canvas to erase handles"
        )

        // Switching tools when nothing is selected should not trigger a redundant refresh.
        let triggerNoSelection = session.refreshTrigger
        session.switchTool(.ellipse)
        XCTAssertEqual(session.refreshTrigger, triggerNoSelection)

        // Re-select and deactivate tool -> must clear selection and bump refreshTrigger.
        session.document.selectObject(id: rectObj.id)
        let triggerBeforeDeactivate = session.refreshTrigger
        session.deactivateTool()
        XCTAssertNil(session.document.selectedObjectID)
        XCTAssertEqual(
            session.refreshTrigger,
            triggerBeforeDeactivate + 1,
            "Clearing a live selection on deactivateTool must invalidate the canvas to erase handles"
        )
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
