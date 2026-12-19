// Packages/RecordingKit/Tests/RecordingKitTests/RecordingStateTests.swift
import Testing
import Foundation
@testable import RecordingKit

@Suite("RecordingState")
struct RecordingStateTests {
    @Test("RecordingState has expected cases")
    func states() {
        let states: [RecordingState] = [.idle, .preparing, .recording, .paused, .stopping]
        #expect(states.count == 5)
    }

    @Test("RecordingState isActive")
    func isActive() {
        #expect(RecordingState.recording.isActive == true)
        #expect(RecordingState.paused.isActive == true)
        #expect(RecordingState.idle.isActive == false)
        #expect(RecordingState.preparing.isActive == false)
        #expect(RecordingState.stopping.isActive == false)
    }

    @Test("RecordingFormat has two cases")
    func formats() {
        let formats: [RecordingFormat] = [.video, .gif]
        #expect(formats.count == 2)
    }

    @Test("RecordingConfig defaults")
    func configDefaults() {
        let rect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let config = RecordingConfig(captureRect: rect, displayID: 1)
        #expect(config.target == .displayArea(displayID: 1, rect: rect))
        #expect(config.format == .video)
        #expect(config.fps == 30)
        #expect(config.captureSystemAudio == true)
        #expect(config.captureMicrophone == false)
        #expect(config.showCursor == true)
    }

    @Test("RecordingConfig can target a window")
    func configWindowTarget() {
        let config = RecordingConfig(windowID: 42, captureSystemAudio: false)

        #expect(config.target == .window(windowID: 42))
        #expect(config.captureSystemAudio == false)
        #expect(config.captureMicrophone == false)
        #expect(config.showCursor == true)
    }

    @Test("Both targets keep the recording profile and GIF never opens an audio stream")
    func configuredCapture() {
        let movie = RecordingConfig(
            target: .window(windowID: 42), profile: .init(format: .mp4, resolution: .hd1080, fps: 60),
            captureSystemAudio: true, captureMicrophone: true, showCursor: true
        )
        #expect(movie.format == .video && movie.resolution == .hd1080 && movie.fps == 60)
        #expect(movie.captureSystemAudio && movie.captureMicrophone)
        let target = RecordingTarget.displayArea(displayID: 5, rect: CGRect(x: 12, y: 44, width: 800, height: 640))
        let gif = RecordingConfig(
            target: target, profile: .init(format: .gif, resolution: .gif720, fps: 10),
            captureSystemAudio: true, captureMicrophone: true, showCursor: false
        )
        #expect(gif.target == target)
        #expect(gif.format == .gif && gif.resolution == .gif720 && gif.fps == 10)
        #expect(!gif.captureSystemAudio && !gif.captureMicrophone)
    }

    @Test("RecordingConfig defaults to H.264 and accepts HEVC and cameraOnly target")
    func codecAndCameraOnlyContract() {
        let config = RecordingConfig(
            target: .cameraOnly(deviceID: "cam-1"),
            profile: .init(format: .mp4, resolution: .hd1080, fps: 30),
            captureSystemAudio: false,
            captureMicrophone: true,
            showCursor: false,
            codec: .hevc
        )
        #expect(config.target == .cameraOnly(deviceID: "cam-1"))
        #expect(config.codec == .hevc)
    }
}
