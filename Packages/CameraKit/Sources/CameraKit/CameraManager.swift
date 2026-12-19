// Packages/CameraKit/Sources/CameraKit/CameraManager.swift
import Foundation
import AVFoundation
import CoreImage
import AppKit
import Observation
import os

public enum CameraClipShape: String, CaseIterable, Sendable {
    case circle
    case roundedRect
}

public enum CameraPosition: String, CaseIterable, Sendable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight
}

public enum CameraError: Error, LocalizedError {
    case permissionDenied

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Camera access is required. Grant permission in System Settings → Privacy & Security → Camera."
        }
    }
}

public struct CameraDevice: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let isBuiltIn: Bool

    public init(from device: AVCaptureDevice) {
        self.id = device.uniqueID
        self.name = device.localizedName
        self.isBuiltIn = device.deviceType == .builtInWideAngleCamera
    }
}

@MainActor
@Observable
public final class CameraManager {
    public private(set) var isRunning = false
    public private(set) var availableDevices: [CameraDevice] = []
    public private(set) var currentFrame: CGImage?

    public var selectedDeviceID: String?
    public var shape: CameraClipShape = .circle
    public var position: CameraPosition = .bottomRight

    private var captureSession: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var frameDelegate: CameraFrameDelegate?
    /// Shared with the capture queue. Holds a recorder while the camera is being recorded.
    @ObservationIgnored
    private nonisolated let trackRecorder = OSAllocatedUnfairLock<CameraTrackRecorder?>(initialState: nil)

    public init() {}

    public func refreshDevices() {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        availableDevices = discoverySession.devices.map { CameraDevice(from: $0) }
        if selectedDeviceID == nil {
            selectedDeviceID = availableDevices.first?.id
        }
    }

    /// Request camera permission (if not yet determined) and start the
    /// capture session. Shows the system prompt on first use. Throws
    /// ``CameraError/permissionDenied`` if the user declines or has
    /// previously denied access.
    public func requestAccessAndStart() async throws {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else { throw CameraError.permissionDenied }
        default:
            throw CameraError.permissionDenied
        }
        try start()
    }

    public func start() throws {
        guard !isRunning else { return }
        guard let deviceID = selectedDeviceID,
              let device = AVCaptureDevice(uniqueID: deviceID) else { return }

        let session = AVCaptureSession()

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { return }
        session.addInput(input)
        // Checked after adding the input, since support depends on the camera.
        session.sessionPreset = Self.preferredPreset(isSupported: session.canSetSessionPreset)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let delegate = CameraFrameDelegate(session: session, trackRecorder: trackRecorder) { [weak self] image in
            Task { @MainActor in
                self?.currentFrame = image
            }
        }
        output.setSampleBufferDelegate(delegate, queue: DispatchQueue(label: "com.capso.camera"))
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)

        captureSession = session
        videoOutput = output
        frameDelegate = delegate
        session.startRunning()
        isRunning = true
    }

    nonisolated static func preferredPreset(
        isSupported: (AVCaptureSession.Preset) -> Bool
    ) -> AVCaptureSession.Preset {
        [.hd1280x720, .high].first(where: isSupported) ?? .medium
    }

    public func stop() {
        captureSession?.stopRunning()
        captureSession = nil
        videoOutput = nil
        frameDelegate = nil
        currentFrame = nil
        isRunning = false
    }

    // MARK: - Recording

    /// Records the camera to its own movie. Frames are kept from `setRecordingOrigin(hostTime:)` on.
    public func startRecording(to url: URL) {
        discardRecording()
        trackRecorder.withLock { $0 = CameraTrackRecorder(url: url) }
    }

    /// Lines the camera movie up with the screen recording's first frame. Host time is in seconds.
    public nonisolated func setRecordingOrigin(hostTime: TimeInterval) {
        trackRecorder.withLock { $0 }?.setOrigin(hostTime: hostTime)
    }

    public nonisolated func pauseRecording(at hostTime: TimeInterval) {
        trackRecorder.withLock { $0 }?.pause(at: hostTime)
    }

    public nonisolated func resumeRecording(at hostTime: TimeInterval) {
        trackRecorder.withLock { $0 }?.resume(at: hostTime)
    }

    /// Returns the finished movie, or `nil` if the camera wasn't recorded or delivered no frames.
    public func stopRecording() async -> URL? {
        await takeTrackRecorder()?.finish()
    }

    /// Stops recording the camera and deletes its movie.
    public func discardRecording() {
        takeTrackRecorder()?.discard()
    }

    private func takeTrackRecorder() -> CameraTrackRecorder? {
        trackRecorder.withLock { current in
            defer { current = nil }
            return current
        }
    }
}

private final class CameraFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let onFrame: (CGImage) -> Void
    private let context = CIContext()
    private weak var session: AVCaptureSession?
    private let trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?>

    init(
        session: AVCaptureSession,
        trackRecorder: OSAllocatedUnfairLock<CameraTrackRecorder?>,
        onFrame: @escaping (CGImage) -> Void
    ) {
        self.session = session
        self.trackRecorder = trackRecorder
        self.onFrame = onFrame
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        trackRecorder.withLock { $0 }?.append(sampleBuffer, clock: session?.synchronizationClock)

        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvImageBuffer: imageBuffer)
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        onFrame(cgImage)
    }
}
