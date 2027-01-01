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
