// Packages/RecordingKit/Sources/RecordingKit/RecordingState.swift
import Foundation
import CoreGraphics

public enum RecordingState: String, Sendable {
    case idle
    case preparing
    case recording
    case paused
    case stopping

    public var isActive: Bool {
        self == .recording || self == .paused
    }
}

public enum RecordingFormat: String, Sendable, Codable {
    case video
    case gif
}

public enum RecordingTarget: Sendable, Equatable {
    case displayArea(displayID: CGDirectDisplayID, rect: CGRect)
    case window(windowID: CGWindowID)
}

/// Attribution captured at start, also kept with the crash recovery marker.
public struct AgentRecordingSource: Codable, Equatable, Sendable {
    public let agentName: String
    public let appName: String
    public let bundleID: String?
    public let windowTitle: String

    public init(agentName: String, appName: String, bundleID: String?, windowTitle: String) {
        self.agentName = agentName
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
    }
}

public struct RecordingConfig: Sendable {
    public var agentSource: AgentRecordingSource?
    /// A window to exclude even before it is first shown (the quit confirmation).
    public var hiddenWindowID: CGWindowID?
    public let target: RecordingTarget
    public var format: RecordingFormat
    public var fps: Int
    public var captureSystemAudio: Bool
    public var captureMicrophone: Bool
    /// `AVCaptureDevice.uniqueID` to record from; `nil` uses the system default input.
    public var microphoneDeviceID: String?
    public var showCursor: Bool
    /// Where the recording will be exported, so free space there is watched too.
    public var exportDirectoryURL: URL?
    /// Where cursor data is saved while recording, kept for recovery after a crash.
    public var cursorTelemetryURL: URL?
    /// Where the camera is being recorded separately, kept for recovery after a crash.
    public var cameraVideoURL: URL?
    /// Whether the editor should draw a cursor from telemetry instead of the stream.
    public var showsCursorInEditor: Bool?

    var drawsCursorOverlay: Bool { !showCursor && showsCursorInEditor == true }

    public mutating func configureCursor(visible: Bool, openEditorAfterRecording: Bool) {
        showCursor = visible && !openEditorAfterRecording
        showsCursorInEditor = visible && openEditorAfterRecording
    }

    public init(
        captureRect: CGRect,
        displayID: CGDirectDisplayID,
        format: RecordingFormat = .video,
        fps: Int = 30,
        captureSystemAudio: Bool = true,
        captureMicrophone: Bool = false,
        showCursor: Bool = true
    ) {
        self.target = .displayArea(displayID: displayID, rect: captureRect)
        self.format = format
        self.fps = fps
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.showCursor = showCursor
    }

    public init(
        windowID: CGWindowID,
        format: RecordingFormat = .video,
        fps: Int = 30,
        captureSystemAudio: Bool = true,
        captureMicrophone: Bool = false,
        showCursor: Bool = true
    ) {
        self.target = .window(windowID: windowID)
        self.format = format
        self.fps = fps
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.showCursor = showCursor
    }
}

public struct RecordingResult: Sendable {
    public internal(set) var stopInterrupted = false
    public let fileURL: URL
    public let duration: TimeInterval
    public let format: RecordingFormat
    public let size: CGSize
    public let showsCursorInEditor: Bool

    init(fileURL: URL, duration: TimeInterval, config: RecordingConfig, size: CGSize) {
        self.init(fileURL: fileURL, duration: duration, format: config.format, size: size,
                  showsCursorInEditor: config.drawsCursorOverlay)
    }

    public init(fileURL: URL, duration: TimeInterval, format: RecordingFormat, size: CGSize,
                showsCursorInEditor: Bool = false) {
        self.showsCursorInEditor = showsCursorInEditor
        self.fileURL = fileURL
        self.duration = duration
        self.format = format
        self.size = size
    }
}
