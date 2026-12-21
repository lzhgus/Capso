import AppKit
import AVFoundation
import CoreGraphics
import Observation
@preconcurrency import ScreenCaptureKit
@preconcurrency import Speech

public enum PermissionKind: String, CaseIterable, Sendable {
    case screenRecording
    case accessibility
    case inputMonitoring
    case camera
    case microphone
    case speechRecognition

    public var settingsURL: URL {
        switch self {
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .inputMonitoring:
            // Input Monitoring pane (ListenEvent) — required for global keystroke visualizer.
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        case .camera:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .speechRecognition:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")!
        }
    }
}

@Observable
@MainActor
public final class PermissionManager {
    public private(set) var screenRecordingGranted: Bool = false
    public private(set) var cameraGranted: Bool = false
    public private(set) var microphoneGranted: Bool = false
    public private(set) var accessibilityGranted: Bool = false
    public private(set) var inputMonitoringGranted: Bool = false
    public private(set) var speechRecognitionGranted: Bool = false

    public init() {}

    public func refreshAll() async {
        await checkScreenRecordingPermission()
        checkAccessibilityPermission()
        checkInputMonitoringPermission()
        checkCameraPermission()
        checkMicrophonePermission()
        checkSpeechRecognitionPermission()
    }

    // MARK: - Screen Recording

    public func checkScreenRecordingPermission() async {
        // Query ScreenCaptureKit live (on-screen non-desktop windows only to keep XPC light)
        // so runtime System Settings toggles and macOS 15 consent expirations reflect immediately.
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            screenRecordingGranted = true
        } catch {
            screenRecordingGranted = false
        }
    }

    // MARK: - Camera

    public func checkCameraPermission() {
        cameraGranted = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    public func requestCameraPermission() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            cameraGranted = true
        case .notDetermined:
            cameraGranted = await AVCaptureDevice.requestAccess(for: .video)
        default:
            cameraGranted = false
        }
    }

    // MARK: - Microphone

    public func checkMicrophonePermission() {
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public func requestMicrophonePermission() async {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            microphoneGranted = true
        case .notDetermined:
            microphoneGranted = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            microphoneGranted = false
        }
    }

    // MARK: - Accessibility

    public func checkAccessibilityPermission() {
        accessibilityGranted = AXIsProcessTrusted()
    }

    /// Prompt the user to grant Accessibility permission.
    /// Opens System Settings if not yet trusted.
    public func requestAccessibilityPermission() {
        // AXIsProcessTrustedWithOptions with prompt option
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Input Monitoring

    public func checkInputMonitoringPermission() {
        inputMonitoringGranted = CGPreflightListenEventAccess()
    }

    /// Request Input Monitoring so global keystroke monitors can receive events.
    /// Returns whether access is currently granted after the request attempt.
    @discardableResult
    public func requestInputMonitoringPermission() -> Bool {
        if CGPreflightListenEventAccess() {
            inputMonitoringGranted = true
            return true
        }
        let granted = CGRequestListenEventAccess()
        inputMonitoringGranted = granted
        return granted
    }

    // MARK: - Speech Recognition

    public func checkSpeechRecognitionPermission() {
        speechRecognitionGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    @discardableResult
    public func requestSpeechRecognitionPermission() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            speechRecognitionGranted = true
            return true
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { newStatus in
                    continuation.resume(returning: newStatus == .authorized)
                }
            }
            speechRecognitionGranted = granted
            return granted
        default:
            speechRecognitionGranted = false
            return false
        }
    }

    // MARK: - Open System Settings

    public func openScreenRecordingSettings() {
        openSettings(for: .screenRecording)
    }

    public func openCameraSettings() {
        openSettings(for: .camera)
    }

    public func openMicrophoneSettings() {
        openSettings(for: .microphone)
    }

    public func openAccessibilitySettings() {
        openSettings(for: .accessibility)
    }

    public func openInputMonitoringSettings() {
        openSettings(for: .inputMonitoring)
    }

    public func openSpeechRecognitionSettings() {
        openSettings(for: .speechRecognition)
    }

    public func openSettings(for kind: PermissionKind) {
        NSWorkspace.shared.open(kind.settingsURL)
    }
}
