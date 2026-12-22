// Packages/RecordingKit/Sources/RecordingKit/RecordingState.swift
import Foundation
import CoreGraphics
import enum SharedKit.RecordingResolution
import struct SharedKit.RecordingProfile
import enum SharedKit.VideoCodec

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

public enum RecordingFormat: String, Sendable {
    case video
    case gif
}

public enum RecordingTarget: Sendable, Equatable {
    case displayArea(displayID: CGDirectDisplayID, rect: CGRect)
    case window(windowID: CGWindowID)
    case cameraOnly(deviceID: String)
}

public struct RecordingConfig: Sendable {
    public let target: RecordingTarget
    public var format: RecordingFormat
    public var resolution: RecordingResolution = .original
    public var fps: Int
    public var codec: VideoCodec = .h264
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
    /// Whether the editor should draw a cursor; `nil` means the same as `showCursor`.
    public var showsCursorInEditor: Bool?

    public init(
        target: RecordingTarget,
        profile: RecordingProfile,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        showCursor: Bool,
        codec: VideoCodec = .h264
    ) {
        self.target = target
        self.format = profile.format == .gif ? .gif : .video
        self.resolution = profile.resolution
        self.fps = profile.fps
        self.codec = codec
        self.captureSystemAudio = profile.format == .mp4 && captureSystemAudio
        self.captureMicrophone = profile.format == .mp4 && captureMicrophone
        self.showCursor = showCursor
    }
}

public struct RecordingResult: Sendable {
    public let fileURL: URL
    public let duration: TimeInterval
    public let format: RecordingFormat
    public let size: CGSize

    public init(fileURL: URL, duration: TimeInterval, format: RecordingFormat, size: CGSize) {
        self.fileURL = fileURL
        self.duration = duration
        self.format = format
        self.size = size
    }
}
