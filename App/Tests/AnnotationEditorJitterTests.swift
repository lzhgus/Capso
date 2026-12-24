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

        XCTAssertEqual(AnnotationStyleDefaults.loadTool(defaults: defaults), .text)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults, fallbacks: .standard), 72)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .pixelate, defaults: defaults, fallbacks: .standard), 28)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .counter, defaults: defaults, fallbacks: .standard), 34)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .highlighter, defaults: defaults, fallbacks: .standard), 50)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .arrow, defaults: defaults, fallbacks: .standard), 9)
        XCTAssertEqual(AnnotationStyleDefaults.loadStrokePattern(defaults: defaults), .dashed)
    }

    // MARK: - Phase 3: AnnotationToolSession Lifecycle, Sync & Text-Edit Isolation

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        return condition()
    }

    private func waitForDefaultsDidChange(
        on defaults: UserDefaults,
        trigger: () -> Void
    ) {
        let didNotify = expectation(
            forNotification: UserDefaults.didChangeNotification,
            object: defaults
        )
        trigger()
        wait(for: [didNotify], timeout: 2.0)
        // Drain main queue so observers queued on `.main` finish running synchronously.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2.0)
    }

    func testAnnotationToolSessionDeallocatesCleanlyAfterEditorViewTeardown() throws {
        let image = try Self.makeSolidCGImage(width: 320, height: 240)
        weak var weakSession: AnnotationToolSession?

        autoreleasepool {
            let document = AnnotationDocument(imageSize: CGSize(width: 320, height: 240))
            let view = AnnotationEditorView(
                sourceImage: image,
                document: document,
                autoRedactor: AutoRedactor(screen: { nil }),
                sourceAppName: nil,
                sourceWindowTitle: nil,
                captureDate: Date(),
                screenshotOutput: ScreenshotOutputOptions(format: .png, quality: 0.9),
                screenshotFilenameTemplate: "Screenshot",
                initialZoomScale: 1.0,
                onSave: { _ in },
                onSaveAs: { _ in },
                onCopy: { _ in },
                onPin: { _ in },
                onUpload: { _ in false },
                onUploadFinished: {},
                onDragStarted: {},
                onDragEnded: {},
                onCancel: {},
                onSessionCreated: { weakSession = $0 }
            )

            let hostingView = NSHostingView(rootView: view)
            hostingView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = hostingView
            window.orderBack(nil)
            hostingView.layoutSubtreeIfNeeded()
            XCTAssertTrue(waitUntil { weakSession != nil })

            window.orderOut(nil)
            window.close()
            window.contentView = nil
        }

        XCTAssertTrue(
            waitUntil { autoreleasepool { weakSession == nil } },
            "AnnotationToolSession must not leak via view-capturing closures after teardown"
        )
    }

    func testSimultaneousToolSessionsSyncStyleChangesWithoutOverwritingNewerDefaultsOnTeardown() throws {
        let suite = "AnnotationToolSessionSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let image = try Self.makeSolidCGImage(width: 200, height: 150)
        let sessionA = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        let sessionB = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        defer {
            sessionA.handleDisappear()
            sessionB.handleDisappear()
        }

        // Mutate all style properties on sessionB -> sessionA must converge cleanly.
        waitForDefaultsDidChange(on: defaults) {
            sessionB.style.color = .blue
            sessionB.style.filled = true
            sessionB.style.strokePattern = .dashed
            sessionB.style.arrowHead = .tapered
            sessionB.style.redactionMode = .blur
            sessionB.style.textFillEnabled = true
            sessionB.style.textOutlineEnabled = true
            sessionB.style.textStrokeEnabled = false
            sessionB.setLoupeMagnification(3.0)
            sessionB.style.lineWidth = 11
            sessionB.saveCurrentStyleAsPreset()
            sessionB.currentTool = .rectangle
        }

        XCTAssertTrue(waitUntil { sessionA.currentTool == .rectangle && sessionA.presets.count == 1 })
        XCTAssertEqual(sessionA.currentTool, .rectangle)
        XCTAssertEqual(sessionA.style.color, .blue)
        XCTAssertTrue(sessionA.style.filled)
        XCTAssertEqual(sessionA.style.strokePattern, .dashed)
        XCTAssertEqual(sessionA.style.arrowHead, .tapered)
        XCTAssertEqual(sessionA.style.redactionMode, .blur)
        XCTAssertTrue(sessionA.style.textFillEnabled)
        XCTAssertTrue(sessionA.style.textOutlineEnabled)
        XCTAssertFalse(sessionA.style.textStrokeEnabled)
        XCTAssertEqual(sessionA.style.loupeMagnification, 3.0)
        XCTAssertEqual(sessionA.style.lineWidth, 11)
        XCTAssertEqual(sessionA.presets.count, 1)

        // Active slider scrub on sessionA is protected from external width clobber.
        sessionA.handleSizeSliderEditingChanged(true)
        sessionA.sliderValue = 19
        waitForDefaultsDidChange(on: defaults) {
            sessionB.style.lineWidth = 6
        }
        XCTAssertEqual(sessionA.style.lineWidth, 19)
        sessionA.handleSizeSliderEditingChanged(false)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .rectangle, defaults: defaults), 19)

        // Closing sessionA after sessionB updates width to 14 must NOT overwrite 14 with a stale value.
        sessionA.stopObservingDefaults()
        sessionB.style.lineWidth = 14
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .rectangle, defaults: defaults), 14)
        sessionA.handleDisappear()
        XCTAssertEqual(
            AnnotationStyleDefaults.loadWidth(for: .rectangle, defaults: defaults),
            14,
            "Teardown of an inactive session must never overwrite newer UserDefaults widths"
        )
    }

    func testExternalToolSwitchDuringActiveSliderDragDefersUntilDragEndsWithoutClobberingWidths() throws {
        let suite = "AnnotationToolSessionSliderToolSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        AnnotationStyleDefaults.saveTool(.rectangle, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(4, for: .rectangle, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(12, for: .pixelate, defaults: defaults)

        let image = try Self.makeSolidCGImage(width: 200, height: 150)
        let sessionA = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        let sessionB = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        defer {
            sessionA.handleDisappear()
            sessionB.handleDisappear()
        }

        // Session A begins scrubbing rectangle stroke width.
        sessionA.handleSizeSliderEditingChanged(true)
        sessionA.sliderValue = 18

        // Session B switches tool to pixelate and updates block size to 28 while A is still dragging.
        waitForDefaultsDidChange(on: defaults) {
            sessionB.currentTool = .pixelate
            sessionB.style.lineWidth = 28
        }

        // Session A must stay on rectangle at width 18 throughout the drag.
        XCTAssertEqual(sessionA.currentTool, .rectangle)
        XCTAssertEqual(sessionA.style.lineWidth, 18)

        // Releasing the slider persists 18 under rectangle, preserves pixelate blockSize 28,
        // and reconciles deferred external defaults onto session A.
        sessionA.handleSizeSliderEditingChanged(false)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .rectangle, defaults: defaults), 18)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .pixelate, defaults: defaults), 28)
        XCTAssertEqual(sessionA.currentTool, .pixelate)
        XCTAssertEqual(sessionA.style.lineWidth, 28)
    }

    func testEndingTextEditAfterPersistedFontChangeDoesNotOverwriteNewerExternalFontSize() throws {
        let suite = "AnnotationToolSessionTextEditExternalFont.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        AnnotationStyleDefaults.saveTool(.text, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(48, for: .text, defaults: defaults)

        let image = try Self.makeSolidCGImage(width: 200, height: 150)
        let sessionA = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        let sessionB = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        defer {
            sessionA.handleDisappear()
            sessionB.handleDisappear()
        }

        // Session A starts editing text and persists 60pt immediately (non-drag adjustment).
        sessionA.handleTextEditingStarted(fontSize: 48, hasFill: false, hasOutline: false, hasStroke: true)
        sessionA.sliderValue = 60
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults), 60)

        // Session B later saves 72pt while Session A is still editing.
        waitForDefaultsDidChange(on: defaults) {
            sessionB.style.lineWidth = 72
        }
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults), 72)
        XCTAssertEqual(sessionA.effectiveTextFontSize, 60, "Active text edit on A stays at 60pt until finished")

        // Ending Session A's edit must NOT overwrite 72pt back to 60pt, and reconciles A to 72pt.
        sessionA.handleTextEditingEnded()
        XCTAssertEqual(
            AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults),
            72,
            "Ending text edit after an already-persisted font change must not clobber newer external defaults"
        )
        XCTAssertEqual(sessionA.effectiveTextFontSize, 72)
    }

    func testToolSwitchDuringInlineTextEditingPreservesLiveAndPersistedFontSize() throws {
        let suite = "AnnotationToolSessionTextEditSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        AnnotationStyleDefaults.saveTool(.text, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(48, for: .text, defaults: defaults)
        AnnotationStyleDefaults.saveWidth(3, for: .arrow, defaults: defaults)

        let image = try Self.makeSolidCGImage(width: 200, height: 150)
        let session = AnnotationToolSession(
            document: AnnotationDocument(imageSize: CGSize(width: 200, height: 150)),
            sourceImage: image,
            defaults: defaults
        )
        defer { session.handleDisappear() }

        // 1. Toolbar-driven tool change (.text -> .arrow) during active 48pt text edit.
        session.handleTextEditingStarted(fontSize: 48, hasFill: false, hasOutline: false, hasStroke: true)
        XCTAssertEqual(session.effectiveTextFontSize, 48)
        XCTAssertEqual(session.sliderValue, 48)

        session.currentTool = .arrow
        XCTAssertEqual(session.effectiveTextFontSize, 48, "Switching to arrow mid-edit must not shrink live text fontSize to 3")
        XCTAssertEqual(session.sliderValue, 48)
        XCTAssertEqual(session.style.lineWidth, 3)

        session.handleTextEditingEnded()
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults), 48)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .arrow, defaults: defaults), 3)
        XCTAssertEqual(session.sliderValue, 3)

        // 2. Externally synchronized tool change (.text -> .arrow via UserDefaults) during active 56pt text edit.
        session.currentTool = .text
        session.handleTextEditingStarted(fontSize: 56, hasFill: true, hasOutline: false, hasStroke: true)
        session.sliderValue = 60
        XCTAssertEqual(session.effectiveTextFontSize, 60)

        waitForDefaultsDidChange(on: defaults) {
            AnnotationStyleDefaults.saveTool(.arrow, defaults: defaults)
            AnnotationStyleDefaults.saveTextFillEnabled(false, defaults: defaults)
        }

        XCTAssertTrue(waitUntil { session.currentTool == .arrow })
        XCTAssertEqual(session.currentTool, .arrow)
        XCTAssertEqual(session.effectiveTextFontSize, 60, "External tool sync mid-edit must preserve live font size")
        XCTAssertTrue(session.style.textFillEnabled, "External sync mid-edit must preserve active text effects")
        XCTAssertEqual(session.style.lineWidth, 3)

        session.handleTextEditingEnded()
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .text, defaults: defaults), 60)
        XCTAssertEqual(AnnotationStyleDefaults.loadWidth(for: .arrow, defaults: defaults), 3)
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

    func testFullAnnotationToolbarFittingWidthIsStableAcrossTools() throws {
        let dummyImage = NSImage(size: NSSize(width: 16, height: 16))
        var widths: [AnnotationTool: CGFloat] = [:]

        for tool in AnnotationTool.allCases {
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
                loupeMagnification: .constant(LoupeObject.defaultMagnification),
                showsLoupeMagnification: tool == .loupe,
                isAutoRedacting: false,
                onAutoRedact: {},
                showBeautifyPanel: .constant(false),
                canUndo: false,
                canRedo: false,
                onUndo: {},
                onRedo: {},
                onSave: {},
                onCopy: {},
                onPin: {},
                onOCR: {},
                isUploading: false,
                onUpload: {},
                dragThumbnail: dummyImage,
                onDragStarted: { _ in },
                onDragEnded: { _, _ in },
                isDragDisabled: false,
                onCancel: {},
                onCrop: {}
            )
            let hosting = NSHostingView(rootView: view)
            hosting.layoutSubtreeIfNeeded()
            widths[tool] = hosting.fittingSize.width
        }

        let reference = try XCTUnwrap(widths[.arrow])
        XCTAssertLessThanOrEqual(reference, 1440, "The editor must fit both OCR and Upload on a 1440 pt display")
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

    // MARK: - P0-7: Async Drag Preparation & File Lifecycle

    func testAnnotationDragControllerPreparesOffMainThreadReleasesFullImageAndPreservesDroppedFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoDragControllerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = QuickAccessDragFileStore(directory: tempDir)
        let controller = AnnotationDragController(dragFileStore: store)
        let largeImage = try Self.makeSolidCGImage(width: 1200, height: 800)

        let offMainFlag = LockedFlag()
        let readyExpectation = expectation(description: "drag prepared")
        controller.onPreparedReady = { _ in
            readyExpectation.fulfill()
        }

        controller.prepareIfNeeded(
            makeSnapshot: { largeImage },
            render: { img in
                offMainFlag.set(!Thread.isMainThread)
                return img
            },
            output: ScreenshotOutputOptions(format: .png, quality: 0.9),
            date: Date(),
            sourceAppName: "CapsoTest",
            sourceWindowTitle: nil,
            template: nil
        )

        await fulfillment(of: [readyExpectation], timeout: 3.0)
        XCTAssertTrue(offMainFlag.value, "Drag rendering must run off the main thread")

        let prepared = try XCTUnwrap(controller.readyDragForCurrentRevision())
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.fileURL.path))
        // Cached thumbnail must be downsampled (<= maxThumbnailPixelDimension), not full 1200px.
        XCTAssertLessThanOrEqual(
            max(prepared.thumbnail.size.width, prepared.thumbnail.size.height),
            AnnotationDragController.maxThumbnailPixelDimension
        )

        // Successful drop keeps the file on disk even after controller.close()!
        controller.handleDragStarted(fileID: prepared.fileID)
        controller.handleDragEnded(didDrop: true, fileID: prepared.fileID)
        controller.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: prepared.fileURL.path),
            "Dropped file must survive editor close so the receiving app can read it"
        )
    }

    func testAnnotationDragControllerRemovesTempFileOnCancelAndDiscardsStaleRevision() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoDragCancelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = QuickAccessDragFileStore(directory: tempDir)
        let controller = AnnotationDragController(dragFileStore: store)
        let image = try Self.makeSolidCGImage(width: 300, height: 200)

        let readyExpectation = expectation(description: "drag prepared")
        controller.onPreparedReady = { _ in readyExpectation.fulfill() }
        controller.prepareIfNeeded(
            makeSnapshot: { image },
            render: { $0 },
            output: ScreenshotOutputOptions(format: .png, quality: 0.9),
            date: Date(),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: nil
        )
        await fulfillment(of: [readyExpectation], timeout: 3.0)
        let prepared = try XCTUnwrap(controller.readyDragForCurrentRevision())
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.fileURL.path))

        // Cancelling the drag must delete the temporary file.
        controller.handleDragStarted(fileID: prepared.fileID)
        controller.handleDragEnded(didDrop: false, fileID: prepared.fileID)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: prepared.fileURL.path),
            "Cancelled drag must clean up its temporary file"
        )

        // Invalidating revision while a slow render is in flight must discard stale result.
        controller.onPreparedReady = nil
        let gate = DispatchSemaphore(value: 0)
        controller.prepareIfNeeded(
            makeSnapshot: { image },
            render: { img in
                gate.wait()
                return img
            },
            output: ScreenshotOutputOptions(format: .png, quality: 0.9),
            date: Date(),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: nil
        )
        let revBefore = controller.revision
        controller.invalidate()
        XCTAssertEqual(controller.revision, revBefore + 1)
        gate.signal()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(controller.readyDragForCurrentRevision())
    }

    func testAnnotationDragSourceDefersColdDragWithoutBlockingAndStartsWhenReady() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoDragSourceDeferred-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = QuickAccessDragFileStore(directory: tempDir)
        let controller = AnnotationDragController(dragFileStore: store)
        let image = try Self.makeSolidCGImage(width: 240, height: 180)
        let fallback = Self.makeDragThumbnail(from: image)

        let gate = DispatchSemaphore(value: 0)
        var startedPayload: AnnotationDragController.PreparedDrag?
        let dragStartedExp = expectation(description: "deferred drag started")

        let dragView = AnnotationDragSourceNSView(
            thumbnail: fallback,
            dragImageSize: CGSize(width: 240, height: 160),
            isDragDisabled: false,
            dragController: controller,
            onPrepareDrag: {
                controller.prepareIfNeeded(
                    makeSnapshot: { image },
                    render: { img in
                        gate.wait()
                        return img
                    },
                    output: ScreenshotOutputOptions(format: .png, quality: 0.9),
                    date: Date(),
                    sourceAppName: nil,
                    sourceWindowTitle: nil,
                    template: nil
                )
            },
            onDragStarted: { _ in },
            onDragEnded: { _, _ in }
        )
        dragView.isPrimaryMouseButtonPressed = { true }
        dragView.beginDragSessionHandler = { payload, _, _ in
            startedPayload = payload
            dragStartedExp.fulfill()
            return true
        }
        controller.onPreparedReady = { [weak dragView] payload in
            dragView?.tryCompletePendingDrag(with: payload)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = dragView
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 10, y: 10),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let dragged = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 24, y: 10),
            modifierFlags: [],
            timestamp: 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))

        // Cold drag must return immediately without blocking on `gate`.
        dragView.mouseDown(with: down)
        dragView.mouseDragged(with: dragged)
        XCTAssertNil(startedPayload)

        // Unblock background preparation; held press with matching revision starts drag automatically.
        gate.signal()
        await fulfillment(of: [dragStartedExp], timeout: 3.0)
        XCTAssertNotNil(startedPayload)
        controller.close()
    }

    func testAnnotationDragControllerCleansUpInFlightStoreFileWhenCancelledDuringEncode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoDragCancelInFlightEncode-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let encodeStartedExp = expectation(description: "store encoder started")
        let encodeFinishedExp = expectation(description: "store encoder finished")
        let releaseEncode = DispatchSemaphore(value: 0)

        let store = QuickAccessDragFileStore(
            directory: tempDir,
            encoder: { _ in
                encodeStartedExp.fulfill()
                releaseEncode.wait()
                defer { encodeFinishedExp.fulfill() }
                return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            }
        )
        let controller = AnnotationDragController(dragFileStore: store)
        let image = try Self.makeSolidCGImage(width: 120, height: 80)

        controller.prepareIfNeeded(
            makeSnapshot: { image },
            render: { $0 },
            output: ScreenshotOutputOptions(format: .png, quality: 0.9),
            date: Date(),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: nil
        )

        // Wait until `store.prepareFileURL` is actively inside its detached encoder.
        await fulfillment(of: [encodeStartedExp], timeout: 3.0)

        // Invalidate while encoding is in flight; waiter throws CancellationError -> `result == nil`.
        controller.invalidate()
        // Allow the cancellation cleanup task to mark the in-flight producer removed.
        try await Task.sleep(for: .milliseconds(50))

        // Now let the detached producer finish encoding.
        releaseEncode.signal()
        await fulfillment(of: [encodeFinishedExp], timeout: 3.0)

        // Give the store's fileIOQueue time to settle any deferred cleanup/write check.
        try await Task.sleep(for: .milliseconds(100))

        let remainingFiles = (try? FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil
        )) ?? []
        XCTAssertTrue(
            remainingFiles.isEmpty,
            "Cancelled in-flight drag preparation must not leave temporary files behind: \(remainingFiles)"
        )
        XCTAssertNil(controller.readyDragForCurrentRevision())
        controller.close()
    }

    func testAnnotationDragSourceClearsStalePressStateOnReleaseHiddenDetachAndRevisionMismatch() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoDragSourceStalePress-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dummyURL = tempDir.appendingPathComponent("drag.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dummyURL)

        let store = QuickAccessDragFileStore(directory: tempDir)
        let controller = AnnotationDragController(dragFileStore: store)
        let image = try Self.makeSolidCGImage(width: 120, height: 80)
        let fallback = Self.makeDragThumbnail(from: image)

        var buttonPressed = true
        var startCount = 0
        let dragView = AnnotationDragSourceNSView(
            thumbnail: fallback,
            dragImageSize: CGSize(width: 240, height: 160),
            isDragDisabled: false,
            dragController: controller,
            onPrepareDrag: {},
            onDragStarted: { _ in },
            onDragEnded: { _, _ in }
        )
        dragView.isPrimaryMouseButtonPressed = { buttonPressed }
        dragView.beginDragSessionHandler = { _, _, _ in
            startCount += 1
            return true
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = dragView
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func armPendingDrag() throws {
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 10),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            let dragged = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: 24, y: 10),
                modifierFlags: [],
                timestamp: 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            ))
            dragView.mouseDown(with: down)
            dragView.mouseDragged(with: dragged)
            XCTAssertTrue(dragView.hasPendingPressState)
        }

        let payload0 = AnnotationDragController.PreparedDrag(
            revision: controller.revision,
            fileID: UUID(),
            fileURL: dummyURL,
            thumbnail: fallback
        )

        // 1. User releases mouse without mouseUp reaching dragView -> tryCompletePendingDrag must clear press state
        // so later clicking another control (buttonPressed == true again) never launches a phantom drag.
        try armPendingDrag()
        buttonPressed = false
        dragView.tryCompletePendingDrag(with: payload0)
        XCTAssertEqual(startCount, 0)
        XCTAssertFalse(dragView.hasPendingPressState)

        buttonPressed = true
        dragView.tryCompletePendingDrag(with: payload0)
        XCTAssertEqual(startCount, 0, "Cleared stale press state must not start a drag on a later click")

        // 2. Hidden window (!window.isVisible) clears press state immediately.
        try armPendingDrag()
        window.orderOut(nil)
        dragView.tryCompletePendingDrag(with: payload0)
        XCTAssertEqual(startCount, 0)
        XCTAssertFalse(dragView.hasPendingPressState)

        // 3. Revision mismatch clears press state immediately.
        window.orderBack(nil)
        try armPendingDrag()
        let mismatchedPayload = AnnotationDragController.PreparedDrag(
            revision: controller.revision + 99,
            fileID: UUID(),
            fileURL: dummyURL,
            thumbnail: fallback
        )
        dragView.tryCompletePendingDrag(with: mismatchedPayload)
        XCTAssertEqual(startCount, 0)
        XCTAssertFalse(dragView.hasPendingPressState)

        // 4. Detaching from window clears press state via viewWillMove(toWindow: nil).
        try armPendingDrag()
        dragView.removeFromSuperview()
        XCTAssertFalse(dragView.hasPendingPressState)
        controller.close()
    }

    func testAnnotationDragSourcePreRegistersStateGuardsMouseDraggedAndRollsBackFailedStart() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapsoDragSourceLifecycle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dummyURL = tempDir.appendingPathComponent("drag.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dummyURL)

        let store = QuickAccessDragFileStore(directory: tempDir)
        let controller = AnnotationDragController(dragFileStore: store)
        let image = try Self.makeSolidCGImage(width: 120, height: 80)
        let fallback = Self.makeDragThumbnail(from: image)

        var events: [String] = []
        let dragView = AnnotationDragSourceNSView(
            thumbnail: fallback,
            dragImageSize: CGSize(width: 240, height: 160),
            isDragDisabled: false,
            dragController: controller,
            onPrepareDrag: {},
            onDragStarted: { id in events.append("started:\(id.uuidString)") },
            onDragEnded: { didDrop, id in events.append("ended:\(didDrop):\(id.uuidString)") }
        )
        dragView.isPrimaryMouseButtonPressed = { true }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = dragView
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func triggerPendingDrag(payload: AnnotationDragController.PreparedDrag) throws {
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 10),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            let dragged = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: 24, y: 10),
                modifierFlags: [],
                timestamp: 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            ))
            dragView.mouseDown(with: down)
            dragView.mouseDragged(with: dragged)
            dragView.tryCompletePendingDrag(with: payload)
        }

        // 1. Failed drag session start pre-registers then cleanly rolls back.
        let failID = UUID()
        let failPayload = AnnotationDragController.PreparedDrag(
            revision: controller.revision,
            fileID: failID,
            fileURL: dummyURL,
            thumbnail: fallback
        )
        dragView.beginDragSessionHandler = { payload, _, _ in
            XCTAssertTrue(dragView.isDraggingActive)
            XCTAssertEqual(dragView.currentActiveDragFileID, payload.fileID)
            events.append("session-failed")
            return false
        }
        try triggerPendingDrag(payload: failPayload)
        XCTAssertFalse(dragView.isDraggingActive)
        XCTAssertNil(dragView.currentActiveDragFileID)
        XCTAssertEqual(events, ["started:\(failID.uuidString)", "session-failed", "ended:false:\(failID.uuidString)"])

        // 2. Synchronous reentrant end inside beginDragSessionHandler is NOT clobbered back to isDragging = true.
        events.removeAll()
        let reentrantID = UUID()
        let reentrantPayload = AnnotationDragController.PreparedDrag(
            revision: controller.revision,
            fileID: reentrantID,
            fileURL: dummyURL,
            thumbnail: fallback
        )
        dragView.beginDragSessionHandler = { [weak dragView] payload, _, _ in
            events.append("session-reentrant-end")
            dragView?.completeDragSession(didDrop: true)
            return true
        }
        try triggerPendingDrag(payload: reentrantPayload)
        XCTAssertFalse(dragView.isDraggingActive)
        XCTAssertNil(dragView.currentActiveDragFileID)
        XCTAssertEqual(events, ["started:\(reentrantID.uuidString)", "session-reentrant-end", "ended:true:\(reentrantID.uuidString)"])

        // 3. While active drag is in progress, mouseDragged is ignored (does not re-arm pending press or re-start).
        events.removeAll()
        let activeID = UUID()
        let activePayload = AnnotationDragController.PreparedDrag(
            revision: controller.revision,
            fileID: activeID,
            fileURL: dummyURL,
            thumbnail: fallback
        )
        dragView.beginDragSessionHandler = { _, _, _ in
            events.append("session-active")
            return true
        }
        try triggerPendingDrag(payload: activePayload)
        XCTAssertTrue(dragView.isDraggingActive)

        let extraDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 40, y: 10),
            modifierFlags: [],
            timestamp: 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ))
        dragView.mouseDragged(with: extraDrag)
        XCTAssertFalse(dragView.hasPendingPressState)
        XCTAssertEqual(events, ["started:\(activeID.uuidString)", "session-active"])

        dragView.completeDragSession(didDrop: false)
        XCTAssertFalse(dragView.isDraggingActive)
        controller.close()
    }

    // MARK: - P2-Ann-1: On-Demand Highlighter OCR Loader

    func testHighlighterTextRegionLoaderIsOnDemandCachesEmptyAndDiscardsStaleImageResults() async throws {
        let imageA = try Self.makeSolidCGImage(width: 200, height: 120)
        let imageB = try Self.makeSolidCGImage(width: 120, height: 200)
        let imageARegions = [CGRect(x: 10, y: 20, width: 80, height: 16)]
        let imageBRegions = [CGRect(x: 5, y: 40, width: 60, height: 18)]

        let callCounter = LockedCounter()
        let gateA = AsyncGate()
        let startedA = expectation(description: "OCR A started")

        let loader = HighlighterTextRegionLoader { image in
            let count = callCounter.increment()
            if image === imageA {
                if count == 1 {
                    startedA.fulfill()
                    await gateA.wait()
                }
                return imageARegions
            }
            return imageBRegions
        }

        // 1. Opening with a non-highlighter tool triggers ZERO OCR calls.
        loader.loadIfNeeded(for: imageA, tool: .arrow)
        XCTAssertEqual(callCounter.value, 0)
        XCTAssertEqual(loader.state, .idle)

        // 2. Switching to `.highlighter` triggers OCR for imageA; swapping to imageB mid-flight
        // cancels & bumps sourceVersion so stale imageA coordinates are never written to imageB!
        loader.loadIfNeeded(for: imageA, tool: .highlighter)
        await fulfillment(of: [startedA], timeout: 2.0)

        loader.bindSourceImage(imageB)
        XCTAssertTrue(loader.textRegions.isEmpty)
        await gateA.open()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(loader.textRegions.isEmpty, "Stale OCR result from imageA must be discarded after swap to imageB")

        // 3. Requesting `.highlighter` on imageB loads once, and switching tools or re-binding
        // the same image (non-destructive crop) reuses cached regions with 0 extra OCR calls.
        loader.loadIfNeeded(for: imageB, tool: .highlighter)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(loader.textRegions, imageBRegions)
        XCTAssertEqual(loader.state, .loaded)
        let countAfterB = callCounter.value

        loader.loadIfNeeded(for: imageB, tool: .arrow)
        loader.loadIfNeeded(for: imageB, tool: .highlighter)
        loader.bindSourceImage(imageB)
        loader.loadIfNeeded(for: imageB, tool: .highlighter)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(callCounter.value, countAfterB, "Re-entering highlighter or non-destructive crop must reuse cached OCR")

        // 4. Empty OCR results are also cached so switching back to highlighter does not re-run.
        let emptyCounter = LockedCounter()
        let emptyLoader = HighlighterTextRegionLoader { _ in
            _ = emptyCounter.increment()
            return []
        }
        emptyLoader.loadIfNeeded(for: imageA, tool: .highlighter)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(emptyLoader.state, .loaded)
        XCTAssertEqual(emptyCounter.value, 1)
        emptyLoader.loadIfNeeded(for: imageA, tool: .select)
        emptyLoader.loadIfNeeded(for: imageA, tool: .highlighter)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(emptyCounter.value, 1)

        // 5. Closing/cancelling suppresses late completion writeback.
        let closeGate = AsyncGate()
        let closeLoader = HighlighterTextRegionLoader { _ in
            await closeGate.wait()
            return imageARegions
        }
        closeLoader.loadIfNeeded(for: imageA, tool: .highlighter)
        try await Task.sleep(nanoseconds: 50_000_000)
        closeLoader.cancel()
        XCTAssertFalse(closeLoader.retainsSourceImage, "cancel() must release strong CGImage reference")
        await closeGate.open()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(closeLoader.textRegions.isEmpty)
    }

    func testHighlighterTextRegionLoaderSameImageRapidRestartDoesNotLetOldRequestClearNewTask() async throws {
        let image = try Self.makeSolidCGImage(width: 200, height: 120)
        let regionsB = [CGRect(x: 12, y: 24, width: 90, height: 18)]

        let callCounter = LockedCounter()
        let gateA = AsyncGate()
        let gateB = AsyncGate()
        let startedA = expectation(description: "OCR request A started")
        let startedB = expectation(description: "OCR request B started")

        let loader = HighlighterTextRegionLoader { _ in
            let invocation = callCounter.increment()
            if invocation == 1 {
                startedA.fulfill()
                await gateA.wait()
                // Simulate request A throwing CancellationError AFTER request B has started on the same sourceVersion.
                throw CancellationError()
            } else {
                startedB.fulfill()
                await gateB.wait()
                return regionsB
            }
        }

        // Start request A on `image`.
        loader.loadIfNeeded(for: image, tool: .highlighter)
        await fulfillment(of: [startedA], timeout: 2.0)
        let versionA = loader.sourceVersion
        let requestIDA = try XCTUnwrap(loader.currentRequestID)

        // Rapidly switch highlighter -> arrow -> highlighter on the SAME source image while A is still unwinding.
        loader.loadIfNeeded(for: image, tool: .arrow)
        XCTAssertEqual(loader.sourceVersion, versionA)
        XCTAssertEqual(loader.state, .idle)

        loader.loadIfNeeded(for: image, tool: .highlighter)
        await fulfillment(of: [startedB], timeout: 2.0)
        let requestIDB = try XCTUnwrap(loader.currentRequestID)
        XCTAssertEqual(loader.sourceVersion, versionA, "Same source image keeps sourceVersion")
        XCTAssertNotEqual(requestIDA, requestIDB, "Restarting must allocate a fresh requestID")
        XCTAssertEqual(loader.state, .loading)
        XCTAssertTrue(loader.hasActiveTask)

        // Let old request A's CancellationError unwind now — it MUST NOT clear B's task handle or loading state!
        await gateA.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(loader.state, .loading, "Stale request A must not reset request B's loading state")
        XCTAssertTrue(loader.hasActiveTask, "Stale request A must not clear request B's activeTask handle")
        XCTAssertEqual(loader.currentRequestID, requestIDB)

        // Now let request B finish and verify its regions land cleanly.
        await gateB.open()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(loader.state, .loaded)
        XCTAssertEqual(loader.textRegions, regionsB)
        XCTAssertFalse(loader.hasActiveTask)
    }

    // MARK: - SPEC-11: CropEditorView Freeze During Background Transform & Edit Revision Guard

    func testCropEditorFreezesCropAreaAndGuardsStaleTransformCompletionByEditRevision() async throws {
        let image = try Self.makeSolidCGImage(width: 400, height: 300)
        let rotatedImage = try Self.makeSolidCGImage(width: 300, height: 400)
        let initialCrop = CGRect(x: 40, y: 30, width: 200, height: 150)

        let gate = AsyncGate()
        let transformStarted = expectation(description: "background transform started")
        let coordinator = CropTransformCoordinator { _, _ in
            transformStarted.fulfill()
            await gate.wait()
            return rotatedImage
        }

        var didCancel = false
        var didCommit = false
        let view = CropEditorView(
            sourceImage: image,
            initialCropRect: initialCrop,
            initialOutputSize: nil,
            initialZoomScale: 1.0,
            canTransformImage: true,
            transformCoordinator: coordinator,
            onCancel: { didCancel = true },
            onCommit: { _, _, _ in didCommit = true }
        )

        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        hostingView.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)

        let cropNSView = try XCTUnwrap(hostingView.firstSubview(of: CropAreaNSView.self))
        XCTAssertFalse(cropNSView.isInteractionDisabled)

        // Start a delayed background rotation via the shared coordinator.
        var appliedResult: (CGImage, CGRect)?
        coordinator.startTransform(
            .rotate90CCW,
            canTransformImage: true,
            inputImage: image,
            inputSize: CGSize(width: 400, height: 300),
            inputCropRect: initialCrop
        ) { newImage, newRect in
            appliedResult = (newImage, newRect)
        }
        await fulfillment(of: [transformStarted], timeout: 2.0)

        // SwiftUI propagates `isTransformingImage == true` into CropAreaNSView.
        let deadline = Date(timeIntervalSinceNow: 1.0)
        while Date() < deadline && !cropNSView.isInteractionDisabled {
            hostingView.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(coordinator.isTransformingImage)
        XCTAssertTrue(cropNSView.isInteractionDisabled)

        // Dragging crop handles while transforming must be ignored.
        let rectBeforeDrag = cropNSView.cropRect
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 240, y: 120),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 280, y: 90),
            modifierFlags: [],
            timestamp: 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        cropNSView.mouseDown(with: down)
        cropNSView.mouseDragged(with: drag)
        XCTAssertFalse(cropNSView.isDragging)
        XCTAssertEqual(cropNSView.cropRect, rectBeforeDrag)

        // Return (commit) is ignored while transforming, whereas Escape (cancel) remains active.
        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        cropNSView.keyDown(with: returnKey)
        XCTAssertFalse(didCommit)

        // Simulate an intervening edit landing while transform is in flight: cropEditRevision bumps
        // so the late completion MUST be discarded instead of overwriting the user's crop.
        coordinator.recordUserCropEdit()
        await gate.open()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(coordinator.isTransformingImage)
        XCTAssertNil(appliedResult, "Stale transform result must be discarded when cropEditRevision changed")

        // Verify Escape cancellation works even while a transform is running.
        let cancelGate = AsyncGate()
        let cancelStarted = expectation(description: "second transform started")
        let cancelCoordinator = CropTransformCoordinator { _, _ in
            cancelStarted.fulfill()
            await cancelGate.wait()
            return rotatedImage
        }
        var secondApplied = false
        cancelCoordinator.startTransform(
            .flipHorizontal,
            canTransformImage: true,
            inputImage: image,
            inputSize: CGSize(width: 400, height: 300),
            inputCropRect: initialCrop
        ) { _, _ in
            secondApplied = true
        }
        await fulfillment(of: [cancelStarted], timeout: 2.0)

        let escKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0.03,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        cropNSView.keyDown(with: escKey)
        XCTAssertTrue(didCancel)

        cancelCoordinator.cancelPendingTransform()
        await cancelGate.open()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(secondApplied)
    }

    // MARK: - P2-Ann-2: CropAreaNSView Redundant Invalidation & Sub-pixel Guard

    func testCropAreaNSViewSkipsIdenticalAssignmentsAndSubpixelDragNoOps() throws {
        let view = CropAreaNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.imageSize = CGSize(width: 400, height: 300)
        view.zoomScale = 1.0
        view.cropRect = CGRect(x: 50, y: 50, width: 200, height: 150)
        view.needsDisplay = false

        // Assigning identical cropRect / zoomScale must not re-dirty the view.
        view.cropRect = CGRect(x: 50, y: 50, width: 200, height: 150)
        view.zoomScale = 1.0
        XCTAssertFalse(view.needsDisplay)

        var emittedRects: [CGRect] = []
        view.onCropRectChanged = { emittedRects.append($0) }
        view.snapEnabled = false

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view

        // Dragging bottom-right corner by 0.2pt (rounds to identical integer pixel rect) must not notify.
        let down = try XCTUnwrap(NSEvent.mouseEvent(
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
        let subpixelDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 250.2, y: 100.1),
            modifierFlags: [],
            timestamp: 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        view.mouseDown(with: down)
        view.mouseDragged(with: subpixelDrag)
        XCTAssertTrue(emittedRects.isEmpty)
    }

    func testImageTransformsRespectParentBackedCroppingSubImages() throws {
        // Build a 10x10 parent image with a distinct green block at top-left (0..<5, 0..<5)
        // and a distinct red block at bottom-right (5..<10, 5..<10) in top-left image coords.
        let parentW = 10
        let parentH = 10
        var raw = [UInt8](repeating: 0, count: parentW * parentH * 4)
        for y in 0..<parentH {
            for x in 0..<parentW {
                let idx = (y * parentW + x) * 4
                // BGRA8 premultipliedFirst + byteOrder32Little
                if x < 5 && y < 5 {
                    raw[idx + 0] = 0; raw[idx + 1] = 255; raw[idx + 2] = 0; raw[idx + 3] = 255 // green
                } else if x >= 5 && y >= 5 {
                    raw[idx + 0] = 0; raw[idx + 1] = 0; raw[idx + 2] = 255; raw[idx + 3] = 255 // red
                } else {
                    raw[idx + 0] = 255; raw[idx + 1] = 0; raw[idx + 2] = 0; raw[idx + 3] = 255 // blue
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(raw) as CFData))
        let parent = try XCTUnwrap(CGImage(
            width: parentW,
            height: parentH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: parentW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        // Crop out the bottom-right 5x5 red quadrant only (parent-backed sub-image, non-zero origin).
        let cropped = try XCTUnwrap(parent.cropping(to: CGRect(x: 5, y: 5, width: 5, height: 5)))
        let rotated = try XCTUnwrap(ImageTransforms.rotate90CCW(cropped))
        let flipped = try XCTUnwrap(ImageTransforms.flipHorizontal(cropped))

        for (label, result) in [("rotate90CCW", rotated), ("flipHorizontal", flipped)] {
            XCTAssertEqual(result.width, 5)
            XCTAssertEqual(result.height, 5)
            var outBytes = [UInt8](repeating: 0, count: 5 * 5 * 4)
            let outCtx = try XCTUnwrap(CGContext(
                data: &outBytes,
                width: 5,
                height: 5,
                bitsPerComponent: 8,
                bytesPerRow: 5 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ))
            outCtx.draw(result, in: CGRect(x: 0, y: 0, width: 5, height: 5))
            // Every pixel of the transformed red crop must remain pure red (B=0, G=0, R=255, A=255),
            // never reading the parent's top-left green origin.
            for p in 0..<25 {
                let idx = p * 4
                XCTAssertEqual(outBytes[idx + 0], 0, "\(label) pixel \(p) B mismatch")
                XCTAssertEqual(outBytes[idx + 1], 0, "\(label) pixel \(p) G mismatch")
                XCTAssertEqual(outBytes[idx + 2], 255, "\(label) pixel \(p) R mismatch")
                XCTAssertEqual(outBytes[idx + 3], 255, "\(label) pixel \(p) A mismatch")
            }
        }
    }

    private static func makeSolidCGImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private static func makeDragThumbnail(from image: CGImage) -> NSImage {
        let cg = AnnotationDragController.makeThumbnailCGImage(from: image) ?? image
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int {
        lock.withLock { _value }
    }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            _value += 1
            return _value
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        lock.withLock { _value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { _value = newValue }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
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
