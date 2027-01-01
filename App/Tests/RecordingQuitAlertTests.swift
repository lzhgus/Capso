import AppKit
import CoreMedia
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
                         action: @escaping @MainActor (NSAlert) -> Void) -> Bool {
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
        let allowed = owner.confirmQuitIfNeeded(system: system)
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
}
