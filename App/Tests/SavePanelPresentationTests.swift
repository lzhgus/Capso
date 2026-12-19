import AppKit
import SharedKit
import UniformTypeIdentifiers
import XCTest
@testable import Capso

@MainActor
final class SavePanelPresentationTests: XCTestCase {
    override func tearDown() {
        // A request left pending would make every later present() a no-op.
        XCTAssertFalse(SavePanelPresentation.isPresenting)
        super.tearDown()
    }

    func testSecondRequestWhileOneIsPendingIsDropped() throws {
        var chooseCount = 0
        var scheduled: [@MainActor () -> Void] = []
        let presentation = SavePanelPresentation(
            schedule: { scheduled.append($0) },
            chooseURL: { _ in chooseCount += 1; return nil }
        )
        var completions = 0

        presentation.present(NSSavePanel()) { _ in completions += 1 }
        presentation.present(NSSavePanel()) { _ in completions += 1 }

        XCTAssertEqual(scheduled.count, 1)
        try XCTUnwrap(scheduled.first)()
        XCTAssertEqual(chooseCount, 1)
        XCTAssertEqual(completions, 1)

        presentation.present(NSSavePanel()) { _ in completions += 1 }
        XCTAssertEqual(scheduled.count, 2)
        scheduled[1]()
        XCTAssertEqual(completions, 2)
    }

    func testScheduleAfterCurrentEventDoesNotRunInsideTheCaller() {
        var ran = false
        SavePanelPresentation.scheduleAfterCurrentEvent { ran = true }

        XCTAssertFalse(ran)

        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(ran)
    }

    func testPrepareForModalSessionResignsNonactivatingKeyPanel() throws {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 200, y: 200, width: 120, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }
        panel.level = .floating
        panel.makeKeyAndOrderFront(nil)
        try XCTSkipUnless(panel.isKeyWindow, "Test host can't make a key window here")

        SavePanelPresentation.prepareForModalSession()

        XCTAssertFalse(panel.isKeyWindow)
    }

    func testPrepareForModalSessionLeavesOrdinaryKeyWindowKey() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 220, y: 220, width: 160, height: 90),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        try XCTSkipUnless(window.isKeyWindow, "Test host isn't active, so no window can become key")

        SavePanelPresentation.prepareForModalSession()

        XCTAssertTrue(window.isKeyWindow)
    }

    func testScreenshotSaveDoesNotPresentOrWriteUntilAfterTheCallingTurn() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try makeImage(width: 6, height: 4)
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        var chooseCount = 0
        var scheduled: (@MainActor () -> Void)?
        let done = expectation(description: "Write succeeded")
        var saved: URL?
        var didComplete = false
        let presentation = SavePanelPresentation(
            schedule: { scheduled = $0 },
            chooseURL: { panel in
                chooseCount += 1
                XCTAssertTrue(panel.nameFieldStringValue.lowercased().hasSuffix(".png"))
                XCTAssertTrue(panel.allowedContentTypes.contains(.png))
                return directory.appendingPathComponent(panel.nameFieldStringValue)
            }
        )

        ScreenshotSavePanel.save(
            image,
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: date,
            sourceAppName: "Notes",
            sourceWindowTitle: "Untitled",
            template: FileNaming.defaultScreenshotTemplate,
            presentation: presentation
        ) { url in
            didComplete = true
            saved = url
            done.fulfill()
        }

        XCTAssertEqual(chooseCount, 0)
        XCTAssertFalse(didComplete)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil), [])

        let work = try XCTUnwrap(scheduled)
        work()
        XCTAssertFalse(didComplete)
        wait(for: [done], timeout: 2)

        XCTAssertEqual(chooseCount, 1)
        XCTAssertTrue(didComplete)
        let url = try XCTUnwrap(saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(try Data(contentsOf: url).isEmpty)
    }

    func testScreenshotSaveCancelWritesNothing() throws {
        var didComplete = false
        var saved: URL?
        var scheduled: (@MainActor () -> Void)?
        let presentation = SavePanelPresentation(
            schedule: { scheduled = $0 },
            chooseURL: { _ in nil }
        )

        ScreenshotSavePanel.save(
            try makeImage(width: 3, height: 3),
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: Date(timeIntervalSince1970: 1_700_000_000),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: "Shot",
            presentation: presentation
        ) { url in
            didComplete = true
            saved = url
        }

        XCTAssertFalse(didComplete)
        try XCTUnwrap(scheduled)()
        XCTAssertTrue(didComplete)
        XCTAssertNil(saved)
    }

    func testScreenshotSaveFailureDoesNotAlsoSignalCancellation() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("missing/shot.png")
        let done = expectation(description: "Write failed")
        ScreenshotSavePanel.save(
            try makeImage(width: 3, height: 3),
            output: ScreenshotOutputOptions(format: .png, quality: 0.85),
            date: Date(), sourceAppName: nil, sourceWindowTitle: nil, template: "Shot",
            presentation: .init(schedule: { $0() }, chooseURL: { _ in target }),
            onFailure: { _, url in
                XCTAssertEqual(url, target)
                done.fulfill()
            }
        ) { _ in XCTFail("A failed write must not complete twice") }
        wait(for: [done], timeout: 2)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-save-panel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
