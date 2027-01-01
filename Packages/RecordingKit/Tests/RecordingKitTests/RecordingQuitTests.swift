import CoreServices
import Foundation
import Testing
@testable import RecordingKit

@MainActor
@Suite("Recording quit")
struct RecordingQuitTests {
    @Test func onlyKnownSystemReasonsSkipConfirmation() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEQuitApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        #expect(!RecordingQuit.isSystemQuit(nil))
        #expect(!RecordingQuit.isSystemQuit(event))
        for code in [kAEShutDown, kAERestart, kAEReallyLogOut, kAEQuitAll, kAEOpenApplication] {
            event.setParam(NSAppleEventDescriptor(enumCode: OSType(code)), forKeyword: AEKeyword(kAEQuitReason))
            #expect(RecordingQuit.isSystemQuit(event) == (code != kAEQuitAll && code != kAEOpenApplication))
        }
    }

    @Test func timeoutAndLateCompletionReplyOnlyOnce() async throws {
        let quit = RecordingQuit()
        var calls = 0
        var answers: [Bool] = []
        var blocked: CheckedContinuation<Bool, Never>?
        quit.wait(limit: .milliseconds(30), save: {
            calls += 1
            return await withCheckedContinuation { blocked = $0 }
        }, reply: { answers.append($0) })
        quit.wait(limit: .milliseconds(1), save: { calls += 1; return false }, reply: { answers.append($0) })
        let end = ContinuousClock.now + .seconds(2)
        while quit.waiting && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(answers == [true])
        #expect(calls == 1)
        blocked?.resume(returning: false)
        await Task.yield()
        #expect(answers == [true])
    }

    @Test func failedSaveVetoesQuit() async throws {
        let quit = RecordingQuit()
        var answers: [Bool] = []
        quit.wait(limit: .seconds(1), save: { false }, reply: { answers.append($0) })
        let end = ContinuousClock.now + .seconds(2)
        while quit.waiting && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(answers == [false])
    }
}

extension RecordingQuitTests {
    @Test(arguments: [RecordingState.paused, .recording])
    func cancellationRollsBackOnlyAnAutomaticPause(_ initial: RecordingState) {
        for cancelRecording in [true, false] {
            var events = [String]()
            let result = RecordingQuit.decide(state: initial, stopping: false, system: false,
                pause: { events.append("pause") }, askRecording: {
                    events.append("recording")
                    return cancelRecording ? .cancel : .save
                }, askEditors: { events.append("editors"); return false }, resume: { events.append("resume") })
            #expect(result == .stay)
            var expected = cancelRecording ? ["recording"] : ["recording", "editors"]
            if initial == .recording { expected = ["pause"] + expected + ["resume"] }
            #expect(events == expected)
        }
    }

    @Test func interruptedDuringThePromptSavesWithoutQuittingOrResuming() {
        let result = RecordingQuit.decide(state: .recording, stopping: false, system: false,
            pause: {}, askRecording: { .interrupted },
            askEditors: { Issue.record("Should no longer quit"); return true },
            resume: { Issue.record("Interrupted stream cannot resume") })
        #expect(result == .stopAndStay)
    }

    @Test func onlyUnanimousConsentAllowsFinalization() {
        var events = [String]()
        let result = RecordingQuit.decide(state: .recording, stopping: false, system: false,
            pause: { events.append("pause") }, askRecording: { events.append("recording"); return .save },
            askEditors: { events.append("editors"); return true }, resume: { events.append("resume") })
        #expect(result == .quit)
        #expect(events == ["pause", "recording", "editors"])
    }

    @Test(arguments: [true, false])
    func systemQuitAndOngoingStopKeepTheEditorVeto(system: Bool) {
        for allow in [true, false] {
            let result = RecordingQuit.decide(state: .recording, stopping: !system, system: system,
                pause: { Issue.record("Unexpected pause") }, askRecording: { Issue.record("Unexpected prompt"); return .save },
                askEditors: { allow }, resume: { Issue.record("Unexpected resume") })
            #expect(result == (allow ? .quit : .stay))
        }
    }
}
