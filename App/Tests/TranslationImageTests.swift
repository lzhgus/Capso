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

    func testEscapeOutsidePinAndCapture() {
        let state = TranslationImageControls()
        for pinned in [false, true] {
            state.pinned = pinned
            for capturing in [false, true] {
                XCTAssertTrue(state.shouldClose(escape: true, outside: false, capturing: capturing))
                XCTAssertFalse(state.shouldClose(escape: false, outside: false, capturing: capturing))
                XCTAssertEqual(state.shouldClose(escape: false, outside: true, capturing: capturing),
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
