// Packages/RecordingKit/Tests/RecordingKitTests/CameraOnlyRecorderTests.swift

import CoreGraphics
import Foundation
import Testing
import enum SharedKit.RecordingResolution
import enum SharedKit.VideoCodec
@testable import RecordingKit

@Suite("CameraOnlyRecorder config and state")
@MainActor
struct CameraOnlyRecorderTests {
    private struct CameraError: Error {}

    @Test("RecordingConfig camera convenience initializer sets camera-only defaults")
    func cameraConvenienceConfig() {
        let videoConfig = RecordingConfig(
            cameraDeviceID: "camera-unique-1",
            resolution: .hd1080,
            fps: 60,
            captureMicrophone: true,
            microphoneDeviceID: "mic-1",
            codec: .hevc
        )
        #expect(videoConfig.target == .cameraOnly(deviceID: "camera-unique-1"))
        #expect(videoConfig.format == .video)
        #expect(videoConfig.resolution == .hd1080)
        #expect(videoConfig.fps == 60)
        #expect(videoConfig.codec == .hevc)
        #expect(videoConfig.captureSystemAudio == false)
        #expect(videoConfig.captureMicrophone == true)
        #expect(videoConfig.microphoneDeviceID == "mic-1")
        #expect(videoConfig.showCursor == false)

        let gifConfig = RecordingConfig(
            cameraDeviceID: "camera-unique-1",
            format: .gif,
            resolution: .gif720,
            fps: 15,
            captureMicrophone: true
        )
        #expect(gifConfig.captureMicrophone == false)
        #expect(gifConfig.captureSystemAudio == false)
    }

    @Test("normalizedConfig enforces camera-only invariants and rejects non-camera targets")
    func configNormalization() throws {
        let raw = RecordingConfig(
            target: .cameraOnly(deviceID: "cam-abc"),
            profile: .init(format: .mp4, resolution: .hd720, fps: 30),
            captureSystemAudio: true,
            captureMicrophone: true,
            showCursor: true,
            codec: .hevc
        )
        let (deviceID, normalized) = try CameraOnlyRecorder.normalizedConfig(from: raw)
        #expect(deviceID == "cam-abc")
        #expect(normalized.captureSystemAudio == false)
        #expect(normalized.showCursor == false)
        #expect(normalized.captureMicrophone == true)
        #expect(normalized.codec == .hevc)

        let windowConfig = RecordingConfig(windowID: 99)
        do {
            _ = try CameraOnlyRecorder.normalizedConfig(from: windowConfig)
            Issue.record("Expected normalizedConfig to reject non-camera targets")
        } catch RecordingError.writerSetupFailed {
            // Expected
        }
    }

    @Test("resolvedDimensions fits resolution bounds and rounds to even encoder dimensions")
    func dimensionResolution() {
        #expect(
            CameraOnlyRecorder.resolvedDimensions(
                naturalSize: CGSize(width: 1920, height: 1080),
                resolution: .original
            ) == RecordingVideoDimensions(w: 1920, h: 1080)
        )
        #expect(
            CameraOnlyRecorder.resolvedDimensions(
                naturalSize: CGSize(width: 1920, height: 1080),
                resolution: .hd720
            ) == RecordingVideoDimensions(w: 1280, h: 720)
        )
        #expect(
            CameraOnlyRecorder.resolvedDimensions(
                naturalSize: CGSize(width: 1280, height: 720),
                resolution: .uhd4K
            ) == RecordingVideoDimensions(w: 1280, h: 720)
        )
        #expect(
            CameraOnlyRecorder.resolvedDimensions(
                naturalSize: CGSize(width: 1279, height: 719),
                resolution: .original
            ) == RecordingVideoDimensions(w: 1280, h: 720)
        )
    }

    @Test("selectBestFormatIndex chooses optimal camera format for resolution and FPS")
    func formatSelection() {
        let candidates = [
            CameraFormatCandidate(index: 0, width: 640, height: 480, minFPS: 15, maxFPS: 30, isNV12: true),
            CameraFormatCandidate(index: 1, width: 1280, height: 720, minFPS: 15, maxFPS: 30, isNV12: true),
            CameraFormatCandidate(index: 2, width: 1280, height: 720, minFPS: 15, maxFPS: 60, isNV12: true),
            CameraFormatCandidate(index: 3, width: 1920, height: 1080, minFPS: 15, maxFPS: 30, isNV12: false),
            CameraFormatCandidate(index: 4, width: 1920, height: 1080, minFPS: 15, maxFPS: 30, isNV12: true),
            CameraFormatCandidate(index: 5, width: 3840, height: 2160, minFPS: 15, maxFPS: 30, isNV12: true),
        ]

        // 1080p @ 30fps prefers 1920x1080 NV12 over non-NV12 and 4K
        #expect(CameraOnlyRecorder.selectBestFormatIndex(from: candidates, resolution: .hd1080, targetFPS: 30) == 4)
        // 720p @ 60fps picks the 60fps format
        #expect(CameraOnlyRecorder.selectBestFormatIndex(from: candidates, resolution: .hd720, targetFPS: 60) == 2)
        // Original @ 30fps picks highest resolution supporting 30fps
        #expect(CameraOnlyRecorder.selectBestFormatIndex(from: candidates, resolution: .original, targetFPS: 30) == 5)
        // Empty returns nil
        #expect(CameraOnlyRecorder.selectBestFormatIndex(from: [], resolution: .hd1080, targetFPS: 30) == nil)
    }

    @Test("Idle state guards pause, resume, stopRecording, and alreadyRecording")
    func stateGuards() async {
        let recorder = CameraOnlyRecorder()
        #expect(recorder.state == .idle)
        #expect(recorder.elapsedTime == 0)
        #expect(recorder.error == nil)

        recorder.pause()
        #expect(recorder.state == .idle)
        recorder.resume()
        #expect(recorder.state == .idle)

        do {
            _ = try await recorder.stopRecording()
            Issue.record("Expected stopRecording while idle to throw notRecording")
        } catch RecordingError.notRecording {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        recorder.state = .recording
        do {
            try await recorder.startRecording(config: RecordingConfig(cameraDeviceID: "any"))
            Issue.record("Expected startRecording while recording to throw alreadyRecording")
        } catch RecordingError.alreadyRecording {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Starting with a nonexistent camera throws cameraNotFound and returns cleanly to idle")
    func missingCameraThrowsAndCleansUp() async {
        let recorder = CameraOnlyRecorder()
        let fakeID = "capso-nonexistent-camera-\(UUID().uuidString)"
        let config = RecordingConfig(cameraDeviceID: fakeID, captureMicrophone: false)

        do {
            try await recorder.startRecording(config: config)
            Issue.record("Expected cameraNotFound error")
        } catch RecordingError.cameraNotFound(let reportedID) {
            #expect(reportedID == fakeID)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(recorder.state == .idle)
        #expect(recorder.outputFileURL == nil)
        #expect(recorder.error != nil)
    }

    @Test("Camera interruption and disk space callbacks follow recording state lifecycle")
    func interruptionAndDiskSpaceLifecycle() async throws {
        let recorder = CameraOnlyRecorder()
        var interruptions = 0
        recorder.onStreamInterrupted = { _ in interruptions += 1 }

        // Ignored while idle
        recorder.handleCaptureInterrupted(error: CameraError())
        #expect(interruptions == 0)

        // Fires once while recording
        recorder.state = .recording
        recorder.handleCaptureInterrupted(error: CameraError())
        recorder.handleCaptureInterrupted(error: CameraError())
        #expect(interruptions == 1)

        // Stopping with no frames deletes temp file and resets to idle
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso_cam_empty_\(UUID().uuidString).mov")
        try Data([0x01]).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }
        recorder.outputFileURL = tempFile

        do {
            _ = try await recorder.stopRecording()
            Issue.record("Expected noFramesCaptured")
        } catch RecordingError.noFramesCaptured {
            // Expected
        }
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        #expect(recorder.state == .idle)

        // Disk space check fires once while recording, never while paused
        var lowSpaceCount = 0
        recorder.availableDiskBytes = { _ in DiskSpace.minimumToKeepRecording - 1 }
        recorder.onDiskSpaceLow = { lowSpaceCount += 1 }
        recorder.state = .paused
        recorder.checkDiskSpaceIfDue(elapsed: 60)
        #expect(lowSpaceCount == 0)

        recorder.state = .recording
        recorder.checkDiskSpaceIfDue(elapsed: CameraOnlyRecorder.diskSpaceCheckInterval)
        recorder.checkDiskSpaceIfDue(elapsed: CameraOnlyRecorder.diskSpaceCheckInterval * 3)
        #expect(lowSpaceCount == 1)
    }

    @Test("ScreenRecorder routes .cameraOnly targets through CameraCapturePipeline")
    func screenRecorderCameraOnlyIntegration() async {
        let recorder = ScreenRecorder()
        let fakeID = "capso-screen-missing-cam-\(UUID().uuidString)"
        let config = RecordingConfig(cameraDeviceID: fakeID, captureMicrophone: false, codec: .hevc)

        do {
            try await recorder.startRecording(config: config)
            Issue.record("Expected cameraNotFound from ScreenRecorder cameraOnly path")
        } catch RecordingError.cameraNotFound(let reportedID) {
            #expect(reportedID == fakeID)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(recorder.state == .idle)
        #expect(recorder.outputFileURL == nil)
    }
}
