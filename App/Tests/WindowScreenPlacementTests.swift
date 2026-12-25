import AppKit
import XCTest
@testable import Capso

/// Only a second display can show the difference; with one display these pass trivially.
@MainActor
final class WindowScreenPlacementTests: XCTestCase {
    func testWindowsOpenOnTheScreenTheyAreAnchoredTo() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        for screen in NSScreen.screens {
            let windows = [
                OCROverlayWindow(image: image, regions: [], anchorScreen: screen),
                QuickAccessPreviewWindow(image: image, anchorScreen: screen),
            ]
            for window in windows {
                XCTAssertTrue(
                    screen.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)),
                    "\(type(of: window)) \(window.frame) is not on \(screen.frame)"
                )
            }
        }
    }

    func testTranslateTextOpensOnTheScreenWithThePointer() throws {
        let pointer = NSEvent.mouseLocation
        let screen = try XCTUnwrap(NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) })
        let window = TypedTranslationInputWindow(onSubmit: { _ in }, onCancel: {}, onClose: {})
        XCTAssertTrue(screen.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)))
    }
}
