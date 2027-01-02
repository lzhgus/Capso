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

extension RecordingQuit {
    private final class SystemQuitHandler {
        let action: @MainActor () -> Void
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    }

    /// AppKit can suppress a second terminate() inside its own modal quit loop.
    /// Observe just the Quit event for the lifetime of the recording prompt.
    /// The outer termination request remains responsible for the single reply.
    public static func withSystemQuitHandler<T>(_ onSystemQuit: @escaping @MainActor () -> Void,
                                                during body: () throws -> T) rethrows -> T {
        var previous: AEEventHandlerUPP?
        var previousContext: UnsafeMutableRawPointer?
        let status = AEGetEventHandler(kCoreEventClass, kAEQuitApplication, &previous, &previousContext, false)
        guard status == noErr || status == errAEHandlerNotFound else { return try body() }

        let handler: AEEventHandlerUPP = { event, _, context in
            guard let event, let context, Thread.isMainThread else { return OSErr(errAEEventNotHandled) }
            var copy = AEDesc()
            guard AEDuplicateDesc(event, &copy) == noErr else { return OSErr(errAEEventNotHandled) }
            let descriptor = NSAppleEventDescriptor(aeDescNoCopy: &copy)
            return MainActor.assumeIsolated {
                guard RecordingQuit.isSystemQuit(descriptor) else { return OSErr(userCanceledErr) }
                Unmanaged<SystemQuitHandler>.fromOpaque(context).takeUnretainedValue().action()
                return OSErr(noErr)
            }
        }
        let observer = SystemQuitHandler(onSystemQuit)
        let context = Unmanaged.passUnretained(observer).toOpaque()
        guard AEInstallEventHandler(kCoreEventClass, kAEQuitApplication, handler, context, false) == noErr
        else { return try body() }
        defer {
            AERemoveEventHandler(kCoreEventClass, kAEQuitApplication, handler, false)
            if let previous {
                AEInstallEventHandler(kCoreEventClass, kAEQuitApplication, previous, previousContext, false)
            }
        }
        return try withExtendedLifetime(observer, body)
    }
}
