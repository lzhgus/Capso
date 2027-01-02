import AppKit
import CoreMedia
import EditorKit
@testable import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class RecordingQuitAlertTests: XCTestCase {
    private func makeOwner(history: Bool = true, paused: Bool = false) throws -> RecordingCoordinator {
        let suite = UUID().uuidString
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        settings.historyEnabled = history
        settings.setExportLocation(URL(fileURLWithPath: "/tmp/Recordings 100%"))
        let owner = RecordingCoordinator(settings: settings)
        owner.recorder.state = .recording
        if paused { owner.recorder.pause() }
        return owner
    }

    /// Drive just the host's modal loop. No global keyboard or mouse events.
    private func confirm(_ owner: RecordingCoordinator, system: Bool = false,
                         editors: [RecordingEditorWindow] = [], action: @escaping @MainActor (NSAlert) -> Void) -> Bool {
        var shown = false
        let timer = Timer(fire: Date(timeIntervalSinceNow: 0.1), interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let alert = owner.quitAlert, NSApp.modalWindow === alert.window else {
                    XCTFail("Expected the quit alert to own the modal session")
                    NSApp.abortModal()
                    return
                }
                shown = true
                XCTAssertEqual(owner.recorder.state, .paused)
                XCTAssertTrue(alert.window.isVisible)
                XCTAssertEqual(alert.buttons.count, 2)
                XCTAssertEqual(alert.messageText, String(localized: "Stop recording and quit Capso?"))
                XCTAssertEqual(alert.buttons[0].title, String(localized: "Stop and Save"))
                XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
                action(alert)
            }
        }
        let timeout = Timer(fire: Date(timeIntervalSinceNow: 3), interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated {
                XCTFail("Quit confirmation did not finish")
                NSApp.abortModal()
            }
        }
        for timer in [timer, timeout] { RunLoop.main.add(timer, forMode: .modalPanel) }
        defer { timer.invalidate(); timeout.invalidate() }
        let allowed = AppDelegate.confirmTermination(recording: owner, system: system, windows: editors)
        XCTAssertEqual(shown, !system)
        XCTAssertNil(owner.quitAlert)
        return allowed
    }

    func testEscapeResumesOnlyAfterAlertDisappears() throws {
        let owner = try makeOwner()
        var transitions: [Bool] = []
        var alertTime = CMTime.invalid
        owner.recorder.onPauseChanged = { paused, _ in
            transitions.append(paused)
            if !paused { XCTAssertNil(NSApp.modalWindow) }
        }
        let allowed = confirm(owner) { alert in
            XCTAssertEqual(alert.informativeText, String(localized: "The recording is paused. It will be saved to History."))
            XCTAssertEqual(alert.buttons[1].title, String(localized: "Continue Recording"))
            alertTime = CMClockGetTime(CMClockGetHostTimeClock())
            XCTAssertNil(owner.recorder.pauseTimeline.adjustedTime(for: alertTime))
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                        windowNumber: alert.window.windowNumber, context: nil,
                                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                        isARepeat: false, keyCode: 53)!
            XCTAssertTrue(alert.window.performKeyEquivalent(with: event))
        }
        XCTAssertFalse(allowed)
        XCTAssertEqual(transitions, [true, false])
        // ScreenCaptureKit can deliver a frame from the modal interval after resume.
        XCTAssertNil(owner.recorder.pauseTimeline.adjustedTime(for: alertTime))
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        XCTAssertNotNil(owner.recorder.pauseTimeline.adjustedTime(for: now))
        XCTAssertEqual(owner.recorder.state, .recording)
        owner.recorder.pause()
    }

    func testKeepPausedAndShowOnlyTheExportFolderName() throws {
        let owner = try makeOwner(history: false, paused: true)
        owner.recorder.onPauseChanged = { _, _ in XCTFail("Already paused") }
        let allowed = confirm(owner) { alert in
            let folder = "Recordings 100%"
            XCTAssertEqual(alert.informativeText, String(localized: "The recording is paused. It will be saved to “\(folder)” the next time you open Capso."))
            XCTAssertEqual(alert.buttons[1].title, String(localized: "Keep Paused"))
            alert.buttons[1].performClick(nil)
        }
        XCTAssertFalse(allowed)
        XCTAssertEqual(owner.recorder.state, .paused)
    }

    func testRepeatedQuitCannotOpenAnotherAlertOrResumeBeforeSaving() throws {
        let owner = try makeOwner()
        let allowed = confirm(owner) { alert in
            XCTAssertFalse(owner.confirmQuitIfNeeded(system: false))
            owner.startRecordingFlow()
            owner.startFullScreenRecordingFlow()
            XCTAssertTrue(owner.quitAlert === alert)
            XCTAssertEqual(owner.recorder.state, .paused)
            alert.buttons[0].performClick(nil)
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(owner.recorder.state, .paused)
    }

    func testSystemQuitTakesOverOpenPromptWithoutWaitingForClick() throws {
        for paused in [false, true] {
            let owner = try makeOwner(paused: paused)
            let allowed = confirm(owner) { _ in
                XCTAssertFalse(owner.confirmQuitIfNeeded(system: true))
            }
            XCTAssertTrue(allowed)
            XCTAssertTrue(owner.systemQuitRequested)
            XCTAssertEqual(owner.recorder.state, .paused)
        }
    }

    func testRepeatedConfirmationWaitsForPresentationAndReusesExcludedWindow() async throws {
        let owner = try makeOwner()
        let screen = try XCTUnwrap(NSScreen.main)
        let number = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        var config = RecordingConfig(captureRect: screen.frame, displayID: number.uint32Value)
        owner.prepareQuitAlert(for: &config)
        owner.recorder.recordingConfig = config
        let excluded = try XCTUnwrap(config.hiddenWindowID)
        var changes: [Bool] = []
        owner.recorder.onPauseChanged = { paused, _ in changes.append(paused) }
        for _ in 0..<2 {
            XCTAssertFalse(confirm(owner) { alert in
                XCTAssertEqual(alert.window.windowNumber, Int(excluded))
                XCTAssertEqual(alert.buttons[1].title, String(localized: "Continue Recording"))
                alert.buttons[1].performClick(nil)
            })
            XCTAssertTrue(owner.recorder.resumePending)
            XCTAssertEqual(owner.recorder.state, .paused)
            XCTAssertEqual(changes, [true])
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while owner.recorder.resumePending && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(owner.recorder.state, .recording)
        owner.recorder.pause()
    }

    func testConcurrentStopJoinsQuitWithoutStartingAnotherStop() throws {
        let owner = try makeOwner()
        let allowed = confirm(owner) { _ in
            owner.stopRecording()
            owner.stopRecording()
            XCTAssertFalse(owner.stoppingRecording)
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(owner.recorder.state, .paused)
    }

    func testContinueButtonRestoresAnActiveRecording() throws {
        let owner = try makeOwner()
        XCTAssertFalse(confirm(owner) { $0.buttons[1].performClick(nil) })
        XCTAssertEqual(owner.recorder.state, .recording)
        owner.recorder.pause()
    }

    func testStopWhilePausingDoesNotWaitForAButton() throws {
        let owner = try makeOwner()
        owner.recorder.onPauseChanged = { [weak owner] paused, _ in
            if paused { owner?.stopRecording() }
        }
        XCTAssertTrue(owner.confirmQuitIfNeeded(system: false))
        XCTAssertNil(owner.quitAlert)
        XCTAssertEqual(owner.recorder.state, .paused)
    }

    func testSystemQuitAndAlreadyStoppingSkipConfirmation() throws {
        let owner = try makeOwner()
        XCTAssertTrue(confirm(owner, system: true) { _ in XCTFail() })
        XCTAssertEqual(owner.recorder.state, .recording)
        owner.recorder.state = .stopping
        XCTAssertTrue(owner.confirmQuitIfNeeded(system: false))
        XCTAssertNil(owner.quitAlert)
    }

    private func analyzingEditor() -> RecordingEditorWindow {
        let project = RecordingProject(sourceVideoURL: URL(fileURLWithPath: "/fixture.mov"),
                                       videoDuration: 10, videoSize: .zero, recordingAreaSize: .zero)
        let editor = EditorCoordinator(project: project, outputFormat: .mp4)
        let window = RecordingEditorWindow(coordinator: editor)
        editor.blurFollow.request = UUID()
        editor.blurFollow.progress = 0.5
        return window
    }

    func testEditorVetoRestoresRecordingAndPreservesBothAnalyses() throws {
        for paused in [false, true] {
            let owner = try makeOwner(paused: paused)
            let first = analyzingEditor(), last = analyzingEditor()
            defer {
                for window in [first, last] { window.coordinator.blurFollow.reset(); window.close() }
            }
            first.coordinator.requestExport(.save) { _ in XCTFail("Started an export behind the prompt") }
            var order = [String]()
            first.confirmUnfinishedFollow = {
                XCTAssertEqual(owner.recorder.state, .paused)
                XCTAssertFalse(owner.stoppingRecording)
                order.append("first")
                return true
            }
            last.confirmUnfinishedFollow = {
                XCTAssertNotNil(first.coordinator.blurFollow.progress)
                order.append("last")
                return false
            }
            let allowed = confirm(owner, editors: [first, last]) { alert in
                order.append("recording")
                alert.buttons[0].performClick(nil)
            }
            XCTAssertFalse(allowed)
            XCTAssertEqual(order, ["recording", "first", "last"])
            XCTAssertEqual(owner.recorder.state, paused ? .paused : .recording)
            XCTAssertFalse(owner.quitting)
            XCTAssertEqual(first.coordinator.blurFollow.exportPrompt?.destination, .save)
            XCTAssertEqual(first.coordinator.blurFollow.progress, 0.5)
            XCTAssertEqual(last.coordinator.blurFollow.progress, 0.5)
            owner.recorder.pause()
        }
    }

    func testRecordingVetoSkipsEditorsAndConsentClosesAnalysis() throws {
        let owner = try makeOwner()
        let window = analyzingEditor()
        defer { window.coordinator.blurFollow.reset(); window.close() }
        var calls = 0
        window.confirmUnfinishedFollow = { calls += 1; return true }
        XCTAssertFalse(confirm(owner, editors: [window]) { $0.buttons[1].performClick(nil) })
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(confirm(owner, editors: [window]) { $0.buttons[0].performClick(nil) })
        XCTAssertEqual(calls, 1)
        XCTAssertNil(window.coordinator.blurFollow.progress)
        XCTAssertEqual(owner.recorder.state, .paused)
    }

    func testSystemQuitAsksOnlyTheEditors() throws {
        let owner = try makeOwner()
        let window = analyzingEditor()
        defer { window.coordinator.blurFollow.reset(); window.close() }
        for allow in [false, true] {
            window.confirmUnfinishedFollow = { allow }
            XCTAssertEqual(confirm(owner, system: true, editors: [window]) { _ in XCTFail() }, allow)
            XCTAssertEqual(owner.recorder.state, .recording)
            XCTAssertEqual(window.coordinator.blurFollow.progress == nil, allow)
        }
    }

    func testPassiveStopDismissesQuitWithoutEditorConsentOrResume() throws {
        for lowSpace in [true, false] {
            let owner = try makeOwner()
            let window = analyzingEditor()
            defer { window.coordinator.blurFollow.reset(); window.close() }
            window.confirmUnfinishedFollow = { XCTFail("Unexpected editor prompt"); return true }
            let allowed = confirm(owner, editors: [window]) { _ in
                if lowSpace { owner.recorder.onDiskSpaceLow?() }
                else { owner.recorder.onStreamInterrupted?(RecordingError.notRecording) }
                // The synthetic session has no writer. Simulate an already-ended capture.
                owner.recorder.state = .idle
            }
            XCTAssertFalse(allowed)
            XCTAssertFalse(owner.quitting)
            XCTAssertNotNil(window.coordinator.blurFollow.progress)
        }
    }
}
