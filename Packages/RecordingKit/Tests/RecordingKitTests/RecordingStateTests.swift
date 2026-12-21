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
}
