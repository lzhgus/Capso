// Packages/CameraKit/Tests/CameraKitTests/CameraManagerTests.swift
import AVFoundation
import Testing
@testable import CameraKit

@Suite("CameraManager")
struct CameraManagerTests {
    @Test("CameraClipShape has expected cases")
    func shapes() {
        let shapes: [CameraClipShape] = [.circle, .roundedRect]
        #expect(shapes.count == 2)
    }

    @Test("CameraPosition has expected cases")
    func positions() {
        let positions: [CameraPosition] = [.bottomLeft, .bottomRight, .topLeft, .topRight]
        #expect(positions.count == 4)
    }

    @Test("720p is preferred, falling back to what the camera supports")
    func preset() {
        #expect(CameraManager.preferredPreset { _ in true } == .hd1280x720)
        #expect(CameraManager.preferredPreset { $0 != .hd1280x720 } == .high)
        #expect(CameraManager.preferredPreset { _ in false } == .medium)
    }
}
