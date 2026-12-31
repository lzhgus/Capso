import AVFoundation
import EditorKit
import HistoryKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class EditorWindowLifecycleTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var owner: RecordingCoordinator!

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        owner = RecordingCoordinator(settings: AppSettings(defaults: defaults))
    }

    override func tearDown() async throws {
        for (window, _) in editors { window.close() }
        owner = nil
        UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
        try? FileManager.default.removeItem(at: root)
    }

    private var editors: [(RecordingEditorWindow, EditorCoordinator)] {
        NSApp.windows.compactMap { window in
            guard let window = window as? RecordingEditorWindow, window.isVisible,
                  let host = window.contentView?.subviews.compactMap({ $0 as? NSHostingView<RecordingEditorView> }).first,
                  let url = host.rootView.coordinator.persistenceTarget?.url,
                  url.pathComponents.contains(root.lastPathComponent) else { return nil }
            return (window, host.rootView.coordinator)
        }.sorted { $0.0.isKeyWindow && !$1.0.isKeyWindow }
    }

    private func bundle(_ name: String, video: URL? = nil) throws -> URL {
        let url = root.appendingPathComponent(name + ".capso")
        let media = video ?? root.appendingPathComponent("fixture.mov")
        if video == nil { try Data("fixture".utf8).write(to: media) }
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: media, videoDuration: 15, videoSize: size, recordingAreaSize: size,
            audioTracks: [.init(id: 0, label: "Audio")]
        )
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        defer { editor.closeEditor() }
        try editor.saveProjectBundle(to: url)
        return url
    }

    private func recording(_ name: String) throws -> HistoryRecordingSource {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("rec.mov")
        try Data("fixture".utf8).write(to: video)
        let source = history(video)
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(sourceVideoURL: video, videoDuration: 15, videoSize: size, recordingAreaSize: size)
        try CapsoProjectBundle.saveManifest(.init(outputFormat: "mp4", project: project), to: source.projectManifestURL)
        return source
    }

    private func history(_ video: URL) -> HistoryRecordingSource {
        let entry = HistoryEntry(captureMode: .recording, imageWidth: 160, imageHeight: 120,
                                 thumbnailFileName: "thumbnail.jpg", fullImageFileName: video.lastPathComponent, fileSize: 0)
        return HistoryRecordingSource(entry: entry, videoURL: video)
    }

    func testReopeningHistoryAfterAnotherEditorPreservesBothEdits() throws {
        let a = try recording("A")
        owner.openEditor(for: a)
        let (first, original) = try XCTUnwrap(editors.first)
        owner.openEditor(for: try recording("B"))
        owner.openEditor(for: a)
        let (front, reopened) = try XCTUnwrap(editors.first)

        // A stale second copy would save its own cut over the first editor's.
        original.addCut(at: 2)
        XCTAssertTrue(original.flushPendingProjectSave())
        reopened.addCut(at: 8)
        XCTAssertTrue(reopened.flushPendingProjectSave())
        let saved = try CapsoProjectBundle.loadManifest(from: a.projectManifestURL,
                                                        rebindingVideoURL: a.videoURL, cursorTelemetryURL: nil)
        XCTAssertEqual(saved.project.trimRegions.map(\.startTime), [2, 8])
        XCTAssertTrue(front === first)
        XCTAssertEqual(editors.count, 2)
    }

    func testBundleAndHistoryShareOneEditorThroughSymlinksInEitherOrder() throws {
        let a = try bundle("A")
        let alias = root.appendingPathComponent("Link.capso")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        let source = history(try CapsoProjectBundle.loadBundle(at: a).project.sourceVideoURL)
        owner.openProjectBundle(at: alias)
        let (first, _) = try XCTUnwrap(editors.first)
        owner.openEditor(for: source)
        XCTAssertTrue(editors.first?.0 === first)
        XCTAssertEqual(editors.count, 1)
        first.close()

        owner.openEditor(for: source)
        let (second, _) = try XCTUnwrap(editors.first)
        XCTAssertFalse(second === first)
        owner.openProjectBundle(at: alias)
        XCTAssertTrue(editors.first?.0 === second)
        XCTAssertEqual(editors.count, 1)
        let editor = try XCTUnwrap(editors.first?.1)
        editor.addCut(at: 5)
        XCTAssertTrue(editor.flushPendingProjectSave())
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: a).project.trimRegions.count, 1)
    }

    func testHistoryFlushCommitsOnlyTheMatchingBackgroundEditor() throws {
        let a = try bundle("A")
        let source = history(try CapsoProjectBundle.loadBundle(at: a).project.sourceVideoURL)
        owner.openProjectBundle(at: a)
        let (_, background) = try XCTUnwrap(editors.first)
        owner.openEditor(for: try recording("B"))
        let (_, foreground) = try XCTUnwrap(editors.first)
        background.beginEditTransaction()
        background.setHeadTrim(to: 2)
        foreground.beginEditTransaction()
        foreground.setHeadTrim(to: 3)

        XCTAssertTrue(owner.flushHistoryEdits(at: source.projectManifestURL))
        XCTAssertFalse(background.history.hasOpenTransaction)
        XCTAssertTrue(foreground.history.hasOpenTransaction)
        let saved = try CapsoProjectBundle.loadBundle(at: a)
        XCTAssertEqual(saved.project.trimRegions.first?.endTime, 2)
    }

    func testHistoryFlushReportsBackgroundSaveFailure() throws {
        let source = try recording("A")
        owner.openEditor(for: source)
        let (_, background) = try XCTUnwrap(editors.first)
        owner.openProjectBundle(at: try bundle("B"))
        background.addCut(at: 2)
        try FileManager.default.removeItem(at: source.projectManifestURL)
        try FileManager.default.createDirectory(at: source.projectManifestURL, withIntermediateDirectories: false)
        XCTAssertFalse(owner.flushHistoryEdits(at: source.projectManifestURL))
    }

    func testCloseButtonStopsPlaybackAndCancelsRecognition() async throws {
        let media = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 15)
        defer { try? FileManager.default.removeItem(at: media) }
        owner.openProjectBundle(at: try bundle("Playing", video: media))
        let (window, editor) = try XCTUnwrap(editors.first)
        editor.play()
        for _ in 0..<300 where editor.currentTime < 0.4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(editor.player.rate, 0)
        editor.captionLanguages = CaptionLanguages(supported: [Locale(identifier: "en_US")], preferences: ["en"])
        editor.captionGenerator = { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(10))
            return []
        }
        let generation = Task { await editor.generateCaptions() }
        defer { editor.cancelCaptionGeneration(); editor.pause() }
        for _ in 0..<100 where !editor.isGeneratingCaptions { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(editor.isGeneratingCaptions)
        try XCTUnwrap(window.standardWindowButton(.closeButton)).performClick(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(editor.isPlaying)
        XCTAssertEqual(editor.player.rate, 0)
        XCTAssertFalse(editor.isGeneratingCaptions)
        editor.cancelCaptionGeneration()
        await generation.value
    }

    func testClosingDuringInitialSeekCannotRestartPlayback() async throws {
        let media = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: media) }
        owner.openProjectBundle(at: try bundle("Starting", video: media))
        let (window, editor) = try XCTUnwrap(editors.first)
        defer { editor.pause() }
        editor.play()
        window.close()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(editor.isPlaying)
        XCTAssertEqual(editor.player.rate, 0)
    }

    private enum CloseAction: CaseIterable { case button, commandW, export }

    private final class PlaybackReferences {
        weak var main: AVPlayer?
        weak var camera: AVPlayer?
    }

    func testClosingOneOfTwoEditorsSavesAndReleasesBothPlayers() {
        // XCTest's async waiter retains autoreleased windows until the entire test finishes.
        // Drain the AppKit references before checking whether the players are still owned.
        let done = expectation(description: "all windows closed")
        var closed: [(String, PlaybackReferences)] = []
        autoreleasepool {
            Task { @MainActor in
                defer { done.fulfill() }
                do { closed = try await exerciseWindows() }
                catch { XCTFail(String(describing: error)) }
            }
            wait(for: [done], timeout: 60)
        }
        XCTAssertEqual(closed.count, 12)
        // AVFoundation may finish releasing its renderers on a later run-loop turn.
        let deadline = Date().addingTimeInterval(3)
        while closed.contains(where: { $0.1.main != nil || $0.1.camera != nil }), Date() < deadline {
            autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        for (label, refs) in closed {
            XCTAssertNil(refs.main, label)
            XCTAssertNil(refs.camera, label)
        }
    }

    private func exerciseWindows() async throws -> [(String, PlaybackReferences)] {
        var closed: [(String, PlaybackReferences)] = []
        let main = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 15)
        defer { try? FileManager.default.removeItem(at: main) }
        let camera = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: 15)
        defer { try? FileManager.default.removeItem(at: camera) }
        let size = CGSize(width: 160, height: 120)
        let url = root.appendingPathComponent("Closing.capso")
        let project = RecordingProject(sourceVideoURL: main, cameraVideoURL: camera,
                                       videoDuration: 15, videoSize: size, recordingAreaSize: size)
        try CapsoProjectBundle.saveBundle(.init(outputFormat: "mp4", project: project), to: url)
        for cut in [false, true] {
            owner.openProjectBundle(at: try bundle(cut ? "B2" : "B1", video: main))
            let (other, otherEditor) = try XCTUnwrap(editors.first)
            otherEditor.play()
            defer { otherEditor.closeEditor() }
            for action in CloseAction.allCases {
                for paused in [false, true] {
                    let label = "\(action) cut=\(cut) paused=\(paused)"
                    let refs = try await closeProject(url, action: action, cut: cut, paused: paused, label: label)
                    closed.append((label, refs))
                    XCTAssertTrue(other.isVisible, label)
                    XCTAssertGreaterThan(otherEditor.player.rate, 0, label)
                }
            }
        }
        return closed
    }

    private func closeProject(_ url: URL, action: CloseAction, cut: Bool, paused: Bool,
                              label: String) async throws -> PlaybackReferences {
        // AppKit autoreleases window references. Drain them before checking weak players.
        let (window, editor) = try autoreleasepool {
            owner.openProjectBundle(at: url)
            return try XCTUnwrap(editors.first { $0.1.projectBundleURL?.lastPathComponent == url.lastPathComponent })
        }
        let camera = try XCTUnwrap(editor.cameraPlayer)
        if cut && editor.timelineCuts.isEmpty { editor.addCut(at: 6) }
        editor.play()
        for _ in 0..<200 where editor.currentTime < 0.2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(editor.player.rate, 0, label)
        XCTAssertGreaterThan(camera.rate, 0, label)
        XCTAssertEqual(editor.player.currentItem?.asset is AVComposition,
                       camera.currentItem?.asset is AVComposition, label)
        if paused { editor.pause() }
        let refs = PlaybackReferences()
        refs.main = editor.player
        refs.camera = camera
        if case .export = action {
            let output = root.appendingPathComponent(UUID().uuidString + ".mp4")
            _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: output)
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        }
        let enabled = !editor.project.backgroundStyle.enabled
        editor.mutateProject { $0.backgroundStyle.enabled = enabled }
        try autoreleasepool {
            switch action {
            case .button:
                try XCTUnwrap(window.standardWindowButton(.closeButton)).performClick(nil)
            case .commandW:
                XCTAssertTrue(window.isKeyWindow)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: type == .keyDown ? .command : [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13)))
                }
            case .export:
                // File and clipboard exports both use this completion action.
                editor.closeEditor()
            }
        }
        if case .commandW = action {
            for _ in 0..<30 where window.isVisible { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertFalse(window.isVisible, label)
        XCTAssertEqual(editor.player.rate, 0, label)
        XCTAssertEqual(camera.rate, 0, label)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: url).project.backgroundStyle.enabled, enabled, label)
        if window.isVisible { window.close() }
        return refs
    }

    func testEffectBlocksCanBeDeletedOnMouseUpAndEmptyLanesStillAcceptDoubleClick() async throws {
        owner.openProjectBundle(at: try bundle("Effects"))
        let (window, editor) = try XCTUnwrap(editors.first)
        editor.addZoomSegment(at: 6)
        editor.addBlurEffect(at: 6)
        editor.addSpeedSegment(at: 6)
        editor.selectedEffectSegmentID = nil
        window.makeFirstResponder(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        for _ in 0..<100 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(window.isKeyWindow)

        func click(x: CGFloat, y: CGFloat, count: Int = 1) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
            }
        }

        // The default editor's effect lanes are 36 pt apart, centered at x = 340 (7.5 s).
        for (kind, y) in [(RecordingEffectKind.zoom, 122.0), (.blur, 86.0), (.speed, 50.0)] {
            let block = try XCTUnwrap(editor.project.effectSegments.first { $0.kind == kind })
            try click(x: 340, y: y)
            XCTAssertEqual(editor.selectedEffectSegmentID, block.id)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "\u{7F}",
                    charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51)))
            }
            XCTAssertFalse(editor.project.effectSegments.contains { $0.id == block.id })
            try click(x: 160, y: y)
            try click(x: 160, y: y, count: 2)
            let added = try XCTUnwrap(editor.project.effectSegments.first { $0.kind == kind && $0.id != block.id })
            XCTAssertEqual(added.startTime, 3.34, accuracy: 0.05)
        }
    }
}
