import Foundation

/// Keep integer request identifiers exact across the JSON-RPC round trip.
enum JSON: Sendable, Equatable, Codable, ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral,
           ExpressibleByArrayLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral {
    case object([String: JSON]), array([JSON]), string(String), integer(Int), number(Double), bool(Bool), null

    init(stringLiteral value: String) { self = .string(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .integer(value) }
    init(dictionaryLiteral elements: (String, JSON)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }
    init(arrayLiteral elements: JSON...) { self = .array(elements) }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let b = try? value.decode(Bool.self) { self = .bool(b) }
        else if let i = try? value.decode(Int.self) { self = .integer(i) }
        else if let d = try? value.decode(Double.self) { self = .number(d) }
        else if let s = try? value.decode(String.self) { self = .string(s) }
        else if let a = try? value.decode([JSON].self) { self = .array(a) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let b): try value.encode(b)
        case .integer(let i): try value.encode(i)
        case .number(let d): try value.encode(d)
        case .string(let s): try value.encode(s)
        case .array(let a): try value.encode(a)
        case .object(let o): try value.encode(o)
        }
    }

    subscript(_ key: String) -> JSON? {
        if case let .object(o) = self { return o[key] }
        return nil
    }

    var string: String? {
        if case let .string(s) = self { return s }
        return nil
    }

    var double: Double? {
        switch self {
        case .number(let n): n
        case .integer(let i): Double(i)
        default: nil
        }
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try encoder.encode(self)
    }

    static func text(_ value: String) -> JSON { ["type": "text", "text": .string(value)] }
    static func error(_ id: JSON, _ code: Int, _ message: String) -> JSON {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .integer(code), "message": .string(message)]]
    }
}

public enum AgentFailure: Error, Equatable, Sendable {
    case disabled, historyDisabled, unavailable, editing, old, unsupported, notFound, changed
    case screenPermission, captureBusy, windowUnavailable, windowChanged, captureFailed, saveFailed
    case captureLimit(retryAfter: Int)
    case recognition, invalidArguments, parentExited, denied, userDenied, timeout, storage, disconnected

    var message: String {
        switch self {
        case .disabled: "AI Agents is turned off in Capso settings. Enable it and reconnect."
        case .historyDisabled: "History is off. Enable history in Capso and try again."
        case .unavailable: "Capture unavailable or incomplete. Take a new screenshot."
        case .editing: "Capture has an unfinished edit. Export from the editor if it is still open, or take a new screenshot."
        case .old: "This capture predates activation. Take a new screenshot."
        case .unsupported: "Only area, fullscreen and window screenshots are available. Take a new screenshot."
        case .notFound: "Capture not found. Use list_captures to choose a capture."
        case .changed: "The capture changed. Read it again."
        case .screenPermission: "Enable Screen Recording for Capso in System Settings > Privacy & Security, then retry."
        case .captureBusy: "Capso is busy with a selection or recording. Wait until it finishes and retry."
        case .windowChanged: "The window changed. Use list_windows to select a visible window again."
        case .windowUnavailable: "No matching eligible window, or its owner changed. Use list_windows and choose a visible window."
        case .captureLimit(let seconds):
            "This connection is limited to 20 capture_window calls per minute. Retry in \(seconds) \(seconds == 1 ? "second" : "seconds")."
        case .captureFailed: "Could not capture the window. Check that it is visible and try list_windows again."
        case .saveFailed: "The window capture could not be saved. Check history and available storage, then retry."
        case .recognition: "Text recognition failed. Retry or take a new screenshot."
        case .invalidArguments: "Invalid tool arguments. Check the input schema in tools/list."
        case .parentExited: "The client process exited. Reconnect from the client."
        case .denied: "Access denied. Request approval in Capso again."
        case .userDenied: "The user denied access for this connection. Reconnect to request approval again."
        case .timeout: "Approval timed out. Wait at least 60 seconds after the timeout before trying again."
        case .storage: "Access could not be verified. Check Capso and retry."
        case .disconnected: "Capso disconnected. AI Agents may be turned off in Capso settings. Check the switch before retrying."
        }
    }
}
