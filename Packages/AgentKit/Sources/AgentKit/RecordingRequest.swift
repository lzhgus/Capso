import Foundation

public enum RecordingMark: String, Sendable {
    case click, rightClick = "right_click", type
}

enum RecordingRequest: Sendable {
    case start(WindowRequest, Int, String?)
    case mark(Double, Double, RecordingMark)
    case finish(UUID?, discard: Bool)

    var finishes: Bool {
        if case .finish = self { return true }
        return false
    }

    var starts: Bool {
        if case .start = self { return true }
        return false
    }

    init?(_ name: String, _ args: [String: JSON]) throws {
        guard let (_, _, fields) = ToolCatalog.recordingDefinitions.first(where: { $0.0 == name }) else { return nil }
        guard args.keys.allSatisfy({ fields[$0] != nil }) else {
            throw ArgumentError("Unexpected argument. Allowed fields: \(fields.keys.sorted().joined(separator: ", ")).")
        }
        switch name {
        case "start_recording":
            guard case .integer(let limit) = args["max_seconds"] ?? 120, (1...300).contains(limit) else {
                throw ArgumentError("Use an integer from 1 to 300 for max_seconds.")
            }
            var purpose: String?
            if let input = args["purpose"] {
                guard let text = input.string.map(ApprovalCenter.cleanLabel), !text.isEmpty else {
                    throw ArgumentError("Use a nonempty string for purpose or omit it.")
                }
                purpose = text
            }
            self = .start(try WindowRequest(name, args), limit, purpose)
        case "mark_click":
            guard let x = args["x"]?.double, let y = args["y"]?.double,
                  (0...1).contains(x), (0...1).contains(y) else {
                throw ArgumentError("Provide x and y as numbers from 0 to 1 relative to the top left.")
            }
            guard let kind = (args["kind"] ?? "click").string.flatMap(RecordingMark.init) else {
                throw ArgumentError("Set kind to click, right_click or type.")
            }
            self = .mark(x, y, kind)
        default:
            guard case .bool(let discard) = args["discard"] ?? false else {
                throw ArgumentError("Set discard to true or false.")
            }
            let id = args["recording_id"]?.string.flatMap(UUID.init(uuidString:))
            guard args["recording_id"] == nil || id != nil else {
                throw ArgumentError("Use the recording_id returned by start_recording or omit it.")
            }
            self = .finish(id, discard: discard)
        }
    }
}

public struct RecordingConsent: Sendable {
    public let agent: String
    public let window: AgentWindow
    public let seconds: Int
    public let purpose: String?
}

public enum RecordingFailure: String, Error, Sendable {
    case busy = "Another recording request is in progress. Wait for it to finish before trying again."
    case declined = "The user declined recording. Wait at least 60 seconds and ask the user before retrying."
    case denied = "The user declined twice. Reconnect only if the user wants to try again."
    case cooldown = "Recording approval is cooling down. Retry 60 seconds after the last denial or timeout."
    case disk = "Not enough disk space to record. Free up space and try again."
    case start = "Recording could not start. Check the window and permissions, then try again."
    case inactive = "No active recording. Call start_recording first."
    case stopped = "Recording has stopped. Call finish_recording to check the reason and result."
    case userStopped = "The user stopped recording. Call finish_recording for the result."
    case expired = "Recording no longer available. Ask the user to share it from History."
    case historyOff = "Recording stopped because History was turned off. Ask the user to check the export folder."
    case saved = "Only an active recording can be discarded. Ask the user to delete saved recordings from History."
    case discard = "Could not remove all recording files. Ask the user to check local storage."
    case saving = "Still processing. Retry finish_recording with the same recording_id."
    case noFrames = "No video frames were recorded. Choose a visible window and try again."
    case save = "Could not save the recording to History. Ask the user to check storage and reopen Capso for recovery."
    case rate = "At most 10 marks per second. Wait a second before calling mark_click again."
    case marks = "Reached 2000 marks. Call finish_recording."
    case policy = "Privacy settings changed. Retry finish_recording to apply the current settings."
}
