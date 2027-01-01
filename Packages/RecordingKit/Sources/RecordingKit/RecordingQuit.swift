import CoreServices
import Foundation

/// One reply per quit request. A timeout releases AppKit, not the recording or its retry marker.
@MainActor
public final class RecordingQuit {
    private var request: UUID?
    public var waiting: Bool { request != nil }

    public init() {}

    public static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == kAEQuitApplication,
              let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return false }
        let code = reason.descriptorType == typeEnumerated ? reason.enumCodeValue : reason.typeCodeValue
        return code == kAEShutDown || code == kAERestart || code == kAEReallyLogOut
    }

    public func wait(limit: Duration?, save: @escaping @MainActor () async -> Bool,
                     reply: @escaping @MainActor (Bool) -> Void) {
        guard !waiting else { return }
        let id = UUID()
        request = id
        let timer = Task {
            guard let limit else { return }
            do { try await Task.sleep(for: limit) } catch { return }
            guard request == id else { return }
            request = nil
            reply(true)
        }
        Task {
            let saved = await save()
            guard request == id else { return }
            timer.cancel()
            request = nil
            reply(saved)
        }
    }
}

extension RecordingQuit {
    public enum Answer { case save, cancel, interrupted }
    public enum Decision { case quit, stay, stopAndStay }

    public static func decide(state: RecordingState, stopping: Bool, system: Bool,
                              pause: () -> Void, askRecording: () -> Answer,
                              askEditors: () -> Bool, resume: () -> Void) -> Decision {
        guard !system, state.isActive, !stopping else { return askEditors() ? .quit : .stay }
        let wasRecording = state == .recording
        if wasRecording { pause() }
        switch askRecording() {
        case .interrupted:
            return .stopAndStay
        case .save:
            if askEditors() { return .quit }
        case .cancel:
            break
        }
        if wasRecording { resume() }
        return .stay
    }
}
