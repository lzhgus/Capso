import AppKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class TranslationImageTests: XCTestCase {
    private let bar = CGSize(width: 370, height: 40)
    private let left = CGRect(x: -1600, y: -320, width: 1600, height: 960)

    func testSelectionUsesCapturedScreenScaleAndGlobalOrigin() {
        for (screen, scale) in [(left, CGFloat(2)), (CGRect(x: 0, y: 0, width: 1080, height: 720), 1)] {
            let anchor = CGRect(x: screen.minX + 110, y: screen.minY + 140, width: 580, height: 210)
            let pixels = CGSize(width: anchor.width * scale, height: anchor.height * scale)
            let frames = TranslationImageGeometry(anchor: anchor, pixels: pixels, scale: scale,
                                                  screen: screen, visible: screen, bar: bar)
            XCTAssertEqual(frames.image, anchor)
            XCTAssertEqual(frames.toolbar.midX, anchor.midX)
            XCTAssertLessThan(frames.toolbar.maxY, anchor.minY)
            let bounds = CGRect(origin: .zero, size: pixels)
            XCTAssertEqual(TranslationImageGeometry.project(bounds, from: pixels, to: frames.image.size).size,
                           anchor.size)
        }
    }

    func testToolbarAtBothEdgesTinySelectionAndWholeScreen() {
        let visible = left.insetBy(dx: 0, dy: 30)
        for x in [left.minX, left.maxX - 8] {
            let tiny = CGRect(x: x, y: left.minY + 32, width: 8, height: 9)
            let frames = TranslationImageGeometry(anchor: tiny, pixels: CGSize(width: 17, height: 19), scale: 2,
                                                  screen: left, visible: visible, bar: bar)
            XCTAssertTrue(left.contains(frames.image))
            XCTAssertLessThanOrEqual(abs(tiny.minX - frames.image.minX), 1)
            XCTAssertEqual(frames.image.maxY, tiny.maxY)
            XCTAssertTrue(visible.contains(frames.toolbar))
            XCTAssertGreaterThan(frames.toolbar.minY, tiny.maxY)
            XCTAssertEqual(frames.toolbar.width, bar.width)
        }
        let full = TranslationImageGeometry(anchor: left, pixels: left.size, scale: 1,
                                            screen: left, visible: visible, bar: bar)
        XCTAssertEqual(full.image, left)
        XCTAssertTrue(visible.contains(full.toolbar))
        XCTAssertEqual(full.toolbar.minY, visible.minY)
    }

    func testCaptureDismissesBothSurfacesSynchronously() {
        for toast in [true, false] {
            for toolbar in [true, false] {
                var visible = toolbar
                let hide: (() -> Bool)? = toolbar ? {
                    defer { visible = false }
                    return visible
                } : nil
                XCTAssertEqual(OCRCoordinator.dismissedCaptureUI(toastVisible: toast, hideToolbar: hide),
                               toast || toolbar)
                XCTAssertFalse(visible)
            }
        }
    }

    func testDismissCaptureToastCallsInstalledToolbarHookAndRestoresFastPath() {
        let coordinator = OCRCoordinator(settings: AppSettings(), ocrPrewarmer: .shared)
        XCTAssertFalse(coordinator.dismissCaptureToast())
        var visible = true
        coordinator.hideTranslationToolbar = {
            defer { visible = false }
            return visible
        }
        XCTAssertTrue(coordinator.dismissCaptureToast())
        XCTAssertFalse(visible)
        XCTAssertFalse(coordinator.dismissCaptureToast())
        coordinator.hideTranslationToolbar = nil
        XCTAssertFalse(coordinator.dismissCaptureToast())
    }

    func testEscapeRequiresImageToolbarOrDetailFocus() {
        let image = NSPanel(), bar = NSPanel(), detail = NSPanel(), unrelated = NSPanel()
        for key in [image, bar, detail, unrelated, nil] {
            let handles = TranslationImageWindow.handlesEscape(
                keyCode: 53, keyWindow: key, panel: image, toolbar: bar, detail: detail
            )
            XCTAssertEqual(handles, key === image || key === bar || key === detail)
        }
        XCTAssertFalse(TranslationImageWindow.handlesEscape(
            keyCode: 36, keyWindow: image, panel: image, toolbar: bar, detail: nil
        ))
        XCTAssertFalse(TranslationImageWindow.handlesEscape(
            keyCode: 53, keyWindow: nil, panel: image, toolbar: bar, detail: nil
        ))
    }

    func testToolbarWaitsForAFullIdleSecondAfterCapture() {
        let start = ContinuousClock.now
        var recovery = TranslationImageWindow.ToolbarRecovery()
        func check(_ ms: Int, capturing: Bool = false, recording: Bool = false) -> Bool {
            let idle = TranslationImageControls.mayShowToolbar(recording: recording, capturing: capturing)
            return recovery.shouldRestore(at: start.advanced(by: .milliseconds(ms)), idle: idle)
        }
        XCTAssertFalse(check(0))
        XCTAssertFalse(check(750))
        XCTAssertFalse(check(1000, capturing: true))
        XCTAssertFalse(check(1250))
        XCTAssertFalse(check(2000, recording: true))
        XCTAssertFalse(check(5000, recording: true))
        XCTAssertFalse(check(5250))
        XCTAssertFalse(check(6249))
        XCTAssertTrue(check(6250))
    }

    func testHoverRequiresThreeHundredMillisecondsOfUninterruptedIdleTime() {
        let start = ContinuousClock.now
        var recovery = TranslationImageWindow.ToolbarRecovery()
        func hover(_ ms: Int, idle: Bool = true) -> Bool {
            recovery.shouldRestore(at: start.advanced(by: .milliseconds(ms)), idle: idle, hovering: true)
        }
        recovery.hide(at: start, idle: true)
        XCTAssertFalse(hover(0))
        XCTAssertFalse(hover(299))
        XCTAssertFalse(recovery.shouldRestore(at: start.advanced(by: .milliseconds(300)), idle: true))
        XCTAssertTrue(hover(300))

        recovery.hide(at: start.advanced(by: .milliseconds(500)), idle: true)
        XCTAssertFalse(hover(799))
        XCTAssertFalse(hover(800, idle: false))
        XCTAssertFalse(hover(1000))
        XCTAssertFalse(hover(1299))
        XCTAssertTrue(hover(1300))
    }

    func testHidingToolbarAgainRestartsIdleInterval() {
        let start = ContinuousClock.now
        var recovery = TranslationImageWindow.ToolbarRecovery()
        recovery.hide(at: start, idle: true)
        recovery.hide(at: start.advanced(by: .milliseconds(750)), idle: true)
        XCTAssertFalse(recovery.shouldRestore(at: start.advanced(by: .seconds(1)), idle: true))
        XCTAssertTrue(recovery.shouldRestore(at: start.advanced(by: .milliseconds(1750)), idle: true))
    }

    func testEscapeDismissesOnlyDetailBeforeClosingImage() {
        let controls = TranslationImageControls()
        controls.showDetail(id: 7, truncated: true)
        var closes = 0
        TranslationImageWindow.dismissForEscape(controls: controls) { closes += 1 }
        XCTAssertNil(controls.detailID)
        XCTAssertEqual(closes, 0)
        TranslationImageWindow.dismissForEscape(controls: controls) { closes += 1 }
        XCTAssertEqual(closes, 1)
    }

    func testPinIsSharedAcrossBothPresentations() {
        let window = TranslationResultWindow(settings: AppSettings(), anchor: nil, anchorScreen: nil)
        defer { window.close() }
        window.setPinned(true)
        let controls = window.controls
        XCTAssertTrue(controls.pinned)
        XCTAssertFalse(controls.shouldDismissOnOutsideClick(capturing: false))
        controls.pinned.toggle()
        XCTAssertFalse(window.isPinned)
        XCTAssertEqual(window.level, .floating)
        controls.pinned.toggle()
        XCTAssertTrue(window.isPinned)
        XCTAssertEqual(window.level, .screenSaver)
        window.setPinned(false)
        XCTAssertFalse(controls.pinned)
    }

    func testOutsidePinAndCapture() {
        let state = TranslationImageControls()
        for pinned in [false, true] {
            state.pinned = pinned
            for capturing in [false, true] {
                XCTAssertEqual(state.shouldDismissOnOutsideClick(capturing: capturing),
                               !pinned && !capturing)
                XCTAssertFalse(TranslationImageControls.mayShowToolbar(recording: true, capturing: capturing))
                XCTAssertEqual(TranslationImageControls.mayShowToolbar(recording: false, capturing: capturing),
                               !capturing)
            }
        }
    }

    func testOnlyTruncatedTranslationsOpenDetail() {
        let state = TranslationImageControls()
        state.showDetail(id: 5, truncated: false)
        XCTAssertNil(state.detailID)
        state.showDetail(id: 7, truncated: true)
        XCTAssertEqual(state.detailID, 7)
        state.showsOriginal = true
        XCTAssertNil(state.detailID)
        state.showDetail(id: 7, truncated: true)
        XCTAssertNil(state.detailID)
    }

    func testImageControlsLocalizedInAllLanguages() throws {
        let keys = ["Card", "Copy Text", "Image Original", "Image Translation", "Show on Image",
                    "Pin Image", "Unpin Image", "No text could be placed on this image."]
        for language in InterfaceLanguage.options {
            let url = try XCTUnwrap(Bundle.main.resourceURL)
                .appendingPathComponent("\(language.code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in keys {
                XCTAssertFalse(try XCTUnwrap(strings[key], "\(language.code) \(key)").isEmpty)
            }
            if language.code == "zh-Hans" {
                XCTAssertEqual(strings["Show on Image"], "贴回原图")
                XCTAssertEqual(strings["Image Translation"], "译文")
                XCTAssertEqual(strings["Image Original"], "原文")
            }
        }
    }
}
