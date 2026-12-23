import AppKit
import HistoryKit
import ImageIO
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
        }

        XCTAssertEqual(chooseCount, 0)
        XCTAssertFalse(didComplete)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil), [])

        let work = try XCTUnwrap(scheduled)
        work()

        XCTAssertEqual(chooseCount, 1)
        XCTAssertTrue(didComplete)
        let url = try XCTUnwrap(saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(try Data(contentsOf: url).isEmpty)
    }

    func testScreenshotSaveKeepsEachAvailableDefaultFormat() throws {
        for format in ScreenshotOutputFormat.allCases where format.isAvailable {
            try assertScreenshotSave(defaultFormat: format, expected: format)
        }
    }

    func testScreenshotSaveSwitchesFromPNGToJPEG() throws {
        try assertScreenshotSave(selected: .jpeg, filename: "Shot.jpg", expected: .jpeg)
    }

    func testScreenshotSaveSwitchesFromPNGToHEIC() throws {
        try XCTSkipUnless(ScreenshotOutputFormat.heic.isAvailable)
        try assertScreenshotSave(selected: .heic, filename: "Shot.heic", expected: .heic)
        try assertScreenshotSave(filename: "Shot.heic", expected: .heic)
    }

    func testScreenshotSaveUsesReturnedExtensionOverSelectedType() throws {
        try assertScreenshotSave(filename: "Shot.jpg", expected: .jpeg)
        try assertScreenshotSave(filename: "Shot.jpeg", expected: .jpeg)
        try assertScreenshotSave(selected: .jpeg, filename: "Shot.png", expected: .png)
    }

    func testScreenshotSaveFallsBackToSelectedType() throws {
        try assertScreenshotSave(selected: .jpeg, filename: "Shot.unknown", expected: .jpeg)
        try assertScreenshotSave(selected: .jpeg, filename: "Shot", expected: .jpeg)
    }

    private func assertScreenshotSave(
        defaultFormat: ScreenshotOutputFormat = .png,
        selected: ScreenshotOutputFormat? = nil,
        filename: String? = nil,
        expected: ScreenshotOutputFormat
    ) throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var saved: URL?
        let presentation = SavePanelPresentation(
            schedule: { $0() },
            chooseURL: { panel in
                XCTAssertTrue(panel.showsContentTypes)
                XCTAssertEqual(panel.currentContentType, defaultFormat.fileFormat.contentType)
                XCTAssertEqual(panel.allowedContentTypes, ScreenshotOutputFormat.allCases
                    .filter(\.isAvailable).map(\.fileFormat.contentType))
                if let selected, panel.allowedContentTypes.contains(selected.fileFormat.contentType) {
                    panel.currentContentType = selected.fileFormat.contentType
                }
                return directory.appendingPathComponent(filename ?? panel.nameFieldStringValue)
            }
        )

        ScreenshotSavePanel.save(
            try makeImage(width: 64, height: 64),
            output: ScreenshotOutputOptions(format: defaultFormat, quality: 0.85),
            date: Date(),
            sourceAppName: nil,
            sourceWindowTitle: nil,
            template: "Shot",
            presentation: presentation
        ) { saved = $0 }

        let url = try XCTUnwrap(saved)
        XCTAssertEqual(url.lastPathComponent, filename ?? "Shot.\(FileNaming.fileExtension(for: defaultFormat.fileFormat))")
        let data = try Data(contentsOf: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, expected.fileFormat.contentType.identifier)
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

    func testHistorySaveToFileDoesNotRunThePanelInsideTheCaller() throws {
        let harness = try HistoryHarness()
        defer { harness.cleanup() }
        var chooseCount = 0
        var scheduled: (@MainActor () -> Void)?
        harness.coordinator.savePanelPresentation = SavePanelPresentation(
            schedule: { scheduled = $0 },
            chooseURL: { panel in
                chooseCount += 1
                XCTAssertTrue(panel.nameFieldStringValue.lowercased().hasSuffix(".png"))
                return nil
            }
        )

        harness.coordinator.saveToFile(harness.entry)

        XCTAssertEqual(chooseCount, 0)
        try XCTUnwrap(scheduled)()
        XCTAssertEqual(chooseCount, 1)
    }

    func testHistoryPDFExportDoesNotRunThePanelInsideTheCaller() throws {
        let harness = try HistoryHarness()
        defer { harness.cleanup() }
        var chooseCount = 0
        var scheduled: (@MainActor () -> Void)?
        harness.coordinator.savePanelPresentation = SavePanelPresentation(
            schedule: { scheduled = $0 },
            chooseURL: { panel in
                chooseCount += 1
                XCTAssertTrue(panel.nameFieldStringValue.lowercased().hasSuffix(".pdf"))
                return nil
            }
        )

        harness.coordinator.exportAsPDF([harness.entry])

        XCTAssertEqual(chooseCount, 0)
        try XCTUnwrap(scheduled)()
        XCTAssertEqual(chooseCount, 1)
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

@MainActor
private struct HistoryHarness {
    let coordinator: HistoryCoordinator
    let entry: HistoryEntry
    let root: URL
    let suiteName: String

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    init() throws {
        suiteName = "SavePanelPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-history-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try HistoryStore(directory: root.appendingPathComponent("store", isDirectory: true))
        coordinator = HistoryCoordinator(settings: AppSettings(defaults: defaults), store: store)

        let image = try SavePanelPresentationTests.makeImageForHarness(width: 5, height: 5)
        let id = UUID()
        let entryDir = store.entriesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: entryDir, withIntermediateDirectories: true)
        let data = try XCTUnwrap(ImageUtilities.pngData(from: image))
        try data.write(to: entryDir.appendingPathComponent("capture.png"))
        entry = HistoryEntry(
            id: id,
            captureMode: .area,
            imageWidth: 5,
            imageHeight: 5,
            sourceAppName: "Notes",
            thumbnailFileName: "thumbnail.jpg",
            fullImageFileName: "capture.png",
            fileSize: Int64(data.count)
        )
        try store.insert(entry)
    }
}

extension SavePanelPresentationTests {
    fileprivate static func makeImageForHarness(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
}

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
