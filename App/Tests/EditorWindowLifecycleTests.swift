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

    private func bundle(_ name: String, video: URL? = nil, duration: Double = 15) throws -> URL {
        let url = root.appendingPathComponent(name + ".capso")
        let media = video ?? root.appendingPathComponent("fixture.mov")
        if video == nil { try Data("fixture".utf8).write(to: media) }
        let size = CGSize(width: 160, height: 120)
        let project = RecordingProject(
            sourceVideoURL: media, videoDuration: duration, videoSize: size, recordingAreaSize: size,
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

    func testOnlyMatchingEditorBlocksHistoryDuringAnalysis() throws {
        let a = try recording("A")
        let b = try recording("B")
        owner.openEditor(for: a)
        let editor = try XCTUnwrap(editors.first?.1)
        owner.openEditor(for: b)
        editor.blurFollow.progress = 0
        defer { editor.blurFollow.reset() }
        XCTAssertTrue(owner.isAnalyzingBlur(at: a.projectManifestURL))
        XCTAssertFalse(owner.isAnalyzingBlur(at: b.projectManifestURL))
        editor.blurFollow.reset()
        XCTAssertFalse(owner.isAnalyzingBlur(at: a.projectManifestURL))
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
        let button = try XCTUnwrap(window.standardWindowButton(.closeButton))
        editor.captionLanguages = CaptionLanguages(supported: [Locale(identifier: "en_US")], preferences: ["en"])
        try await waitUntil("audio loaded") { editor.canGenerateCaptions }
        // Keep the recognizer pending until close cancels it, regardless of runner speed.
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        editor.captionGenerator = { _, _, _, _, _ in
            for await _ in stream {}
            return []
        }
        async let generation: Void = editor.generateCaptions()
        defer {
            continuation.finish()
            editor.cancelCaptionGeneration()
            editor.pause()
        }
        try await waitUntil("caption generation") { editor.isGeneratingCaptions }
        editor.play()
        try await waitUntil("playing") { editor.currentTime >= 0.4 && editor.player.rate > 0 }
        XCTAssertTrue(editor.isGeneratingCaptions)
        button.performClick(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(editor.isPlaying)
        XCTAssertEqual(editor.player.rate, 0)
        XCTAssertFalse(editor.isGeneratingCaptions)
        continuation.finish()
        await generation
    }

    func testClosingDuringInitialSeekCannotRestartPlayback() async throws {
        let media = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: 2)
        defer { try? FileManager.default.removeItem(at: media) }
        owner.openProjectBundle(at: try bundle("Starting", video: media, duration: 2))
        let (window, editor) = try XCTUnwrap(editors.first)
        defer { editor.pause() }
        try await waitUntil("ready to seek") { editor.playerItem.status == .readyToPlay }
        let jump = expectation(forNotification: .AVPlayerItemTimeJumped, object: editor.playerItem)
        editor.play()
        window.close()
        await fulfillment(of: [jump], timeout: 30)
        // Let the seek completion's main-actor work run before checking for a restart.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(editor.isPlaying)
        XCTAssertEqual(editor.player.rate, 0)
    }

    private struct Timeout: Error {
        let waitingFor: String
    }

    private func waitUntil(_ description: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw Timeout(waitingFor: description) }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
    }

    private enum CloseAction { case button, commandW, export }

    @MainActor private final class PlaybackReferences {
        weak var main: AVPlayer?
        weak var camera: AVPlayer?
    }

    func testCloseButtonClosesPlayingUncutEditor() throws {
        try checkClose(.button, cut: false, paused: false)
    }

    func testCloseButtonClosesPausedUncutEditor() throws {
        try checkClose(.button, cut: false, paused: true)
    }

    func testCloseButtonClosesPlayingCutEditor() throws {
        try checkClose(.button, cut: true, paused: false)
    }

    func testCloseButtonClosesPausedCutEditor() throws {
        try checkClose(.button, cut: true, paused: true)
    }

    func testCommandWClosesPlayingUncutEditor() throws {
        try checkClose(.commandW, cut: false, paused: false)
    }

    func testCommandWClosesPausedUncutEditor() throws {
        try checkClose(.commandW, cut: false, paused: true)
    }

    func testCommandWClosesPlayingCutEditor() throws {
        try checkClose(.commandW, cut: true, paused: false)
    }

    func testCommandWClosesPausedCutEditor() throws {
        try checkClose(.commandW, cut: true, paused: true)
    }

    func testExportCompletionClosesPlayingUncutEditor() throws {
        try checkClose(.export, cut: false, paused: false)
    }

    func testExportCompletionClosesPausedUncutEditor() throws {
        try checkClose(.export, cut: false, paused: true)
    }

    func testExportCompletionClosesPlayingCutEditor() throws {
        try checkClose(.export, cut: true, paused: false)
    }

    func testExportCompletionClosesPausedCutEditor() throws {
        try checkClose(.export, cut: true, paused: true)
    }

    private func checkClose(_ action: CloseAction, cut: Bool, paused: Bool) throws {
        // XCTest's async waiter retains autoreleased windows until the entire test finishes.
        // Drain the AppKit references before checking whether the players are still owned.
        let refs = try autoreleasepool {
            let task = Task { @MainActor in
                try await exerciseWindows(action, cut: cut, paused: paused)
            }
            var result: Result<PlaybackReferences, Error>?
            Task { @MainActor in result = await task.result }
            let deadline = ContinuousClock.now + .seconds(120)
            while result == nil {
                if ContinuousClock.now >= deadline && !task.isCancelled {
                    task.cancel()
                }
                // Keep servicing the main actor even after cancellation. tearDown must
                // not remove the project until the export and window cleanup have ended.
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            if task.isCancelled { throw Timeout(waitingFor: "window close") }
            return try XCTUnwrap(result).get()
        }
        // AVFoundation may finish releasing its renderers on a later run-loop turn.
        let deadline = ContinuousClock.now + .seconds(30)
        while (refs.main != nil || refs.camera != nil) && ContinuousClock.now < deadline {
            autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        XCTAssertNil(refs.main)
        XCTAssertNil(refs.camera)
    }

    private func exerciseWindows(_ action: CloseAction, cut: Bool, paused: Bool) async throws -> PlaybackReferences {
        let duration = 4.0
        let main = try await DualAudioFixture.make(audioTrackCount: 1, durationSeconds: duration)
        defer { try? FileManager.default.removeItem(at: main) }
        let camera = try await DualAudioFixture.make(audioTrackCount: 0, durationSeconds: duration)
        defer { try? FileManager.default.removeItem(at: camera) }
        try Task.checkCancellation()
        let size = CGSize(width: 160, height: 120)
        let url = root.appendingPathComponent("Closing.capso")
        let project = RecordingProject(sourceVideoURL: main, cameraVideoURL: camera,
                                       videoDuration: duration, videoSize: size, recordingAreaSize: size)
        try CapsoProjectBundle.saveBundle(.init(outputFormat: "mp4", project: project), to: url)
        owner.openProjectBundle(at: try bundle("Other", video: main, duration: duration))
        let (other, otherEditor) = try XCTUnwrap(editors.first)
        defer { otherEditor.closeEditor() }

        let (window, editor) = try autoreleasepool {
            owner.openProjectBundle(at: url)
            return try XCTUnwrap(editors.first { $0.1.projectBundleURL?.lastPathComponent == url.lastPathComponent })
        }
        defer { if window.isVisible { window.close() } }
        let cameraPlayer = try XCTUnwrap(editor.cameraPlayer)
        if cut { editor.addCut(at: 1.5) }
        XCTAssertEqual(editor.timelineCuts.count, cut ? 1 : 0)
        let refs = PlaybackReferences()
        refs.main = editor.player
        refs.camera = cameraPlayer
        if case .export = action {
            let output = root.appendingPathComponent(UUID().uuidString + ".mp4")
            _ = try await editor.exportVideo(format: .mp4, quality: .maximum, destination: output)
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        }
        // Start fresh after the potentially slow export. Neither player's lifetime
        // should have to cover the export or any other test case.
        try await waitUntil("players ready") {
            editor.playerItem.status == .readyToPlay && cameraPlayer.currentItem?.status == .readyToPlay
                && otherEditor.playerItem.status == .readyToPlay
        }
        if case .commandW = action {
            try await waitUntil("key window") { window.isKeyWindow }
        }
        editor.play()
        otherEditor.play()
        try await waitUntil("both editors playing") {
            editor.currentTime >= 0.2 && editor.player.rate > 0 && cameraPlayer.rate > 0
                && otherEditor.currentTime >= 0.2 && otherEditor.player.rate > 0
        }
        XCTAssertEqual(editor.player.currentItem?.asset is AVComposition,
                       cameraPlayer.currentItem?.asset is AVComposition)
        if paused { editor.pause() }
        XCTAssertEqual(editor.player.rate > 0, !paused)
        XCTAssertEqual(cameraPlayer.rate > 0, !paused)
        XCTAssertGreaterThan(otherEditor.player.rate, 0)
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
            try await waitUntil("Command-W close") { !window.isVisible }
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(editor.player.rate, 0)
        XCTAssertEqual(cameraPlayer.rate, 0)
        XCTAssertEqual(try CapsoProjectBundle.loadBundle(at: url).project.backgroundStyle.enabled, enabled)
        XCTAssertTrue(other.isVisible)
        XCTAssertGreaterThan(otherEditor.player.rate, 0)
        return refs
    }

    func testSharedAddEffectMenuOffersBoxesAndArrows() throws {
        owner.openProjectBundle(at: try bundle("Menus"))
        let (_, editor) = try XCTUnwrap(editors.first)
        let menu = NSHostingMenu(rootView: AddEffectButtons(coordinator: editor))
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        for (title, handles) in [(String(localized: "Highlight Box"), 4), (String(localized: "Arrow"), 2)] {
            let item = try XCTUnwrap(menu.item(withTitle: title), "\(menu.items.map(\.title))")
            menu.performActionForItem(at: menu.index(of: item))
            let mark = try XCTUnwrap(editor.selectedAnnotation)
            XCTAssertEqual(mark.shape.handles.count, handles)
            editor.removeAnnotation(mark.id)
        }
    }

    func testEffectBlocksCanBeDeletedOnMouseUpAndEmptyLanesStillAcceptDoubleClick() async throws {
        owner.openProjectBundle(at: try bundle("Effects"))
        let (window, editor) = try XCTUnwrap(editors.first)
        editor.addZoomSegment(at: 6)
        editor.addBlurEffect(at: 6)
        editor.addSpeedSegment(at: 6)
        editor.addAnnotation(at: 6)
        editor.selectedAnnotationID = nil
        window.makeFirstResponder(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        try await waitUntil("key window") { window.isKeyWindow }

        func click(x: CGFloat, y: CGFloat, count: Int = 1) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
            }
        }

        func delete() throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "\u{7F}",
                    charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51)))
            }
        }

        // The default editor's effect lanes are 36 pt apart, centered at x = 340 (7.5 s).
        for (kind, y) in [(RecordingEffectKind.zoom, 158.0), (.blur, 122.0), (.speed, 86.0)] {
            let block = try XCTUnwrap(editor.project.effectSegments.first { $0.kind == kind })
            try click(x: 340, y: y)
            XCTAssertEqual(editor.selectedEffectSegmentID, block.id)
            try delete()
            XCTAssertFalse(editor.project.effectSegments.contains { $0.id == block.id })
            try click(x: 160, y: y)
            try click(x: 160, y: y, count: 2)
            let added = try XCTUnwrap(editor.project.effectSegments.first { $0.kind == kind && $0.id != block.id })
            XCTAssertEqual(added.startTime, 3.34, accuracy: 0.05)
        }
        let mark = try XCTUnwrap(editor.project.annotations.first)
        try click(x: 340, y: 50)
        XCTAssertEqual(editor.selectedAnnotationID, mark.id)
        try delete()
        XCTAssertTrue(editor.project.annotations.isEmpty)
        try click(x: 160, y: 50)
        try click(x: 160, y: 50, count: 2)
        XCTAssertEqual(try XCTUnwrap(editor.selectedAnnotation).startTime, 3.34, accuracy: 0.05)
    }
}
