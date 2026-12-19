// Packages/EditorKit/Tests/EditorKitTests/ScenePresetTests.swift

import CoreGraphics
import Foundation
import Testing
@testable import EditorKit

@Suite("ScenePreset")
struct ScenePresetTests {

    @Test("Five curated built-in presets exist with unique IDs and distinct names")
    func builtInPresetsCatalog() {
        let presets = ScenePreset.builtInPresets
        #expect(presets.count == 5)
        #expect(Set(presets.map(\.id)).count == 5)
        let allBuiltIn = presets.allSatisfy(\.isBuiltIn)
        #expect(allBuiltIn)
        #expect(presets.map(\.name) == [
            "Clean Card",
            "Studio Dark",
            "Liquid Glass",
            "Vertical Social",
            "Browser Showcase",
        ])
        #expect(ScenePreset.liquidGlass.backgroundStyle.colorType == .liquidGlass)
        #expect(ScenePreset.verticalSocial.aspectRatio == .ratio9x16)
        #expect(ScenePreset.browserShowcase.deviceFrame.kind == .minimalBrowser)
    }

    @Test("ScenePreset round-trips cleanly through JSON Codable")
    func codableRoundTrip() throws {
        let custom = ScenePreset(
            id: "custom.launch-demo",
            name: "Launch Demo",
            subtitle: "Custom user preset for product launch",
            backgroundStyle: BackgroundStyle(
                enabled: true,
                colorType: .gradient,
                solidColor: .dusk,
                gradientFrom: .dusk,
                gradientTo: .clay,
                gradientAngle: 120,
                padding: 44,
                cornerRadius: 24,
                shadowEnabled: true,
                shadowRadius: 18,
                shadowOpacity: 0.45
            ),
            deviceFrame: DeviceFrameStyle(
                kind: .macOSWindow,
                appearance: .dark,
                title: "Capso",
                urlText: ""
            ),
            aspectRatio: .custom(width: 4, height: 5),
            isBuiltIn: false
        )

        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(ScenePreset.self, from: data)
        #expect(decoded == custom)

        // Built-in presets also round-trip losslessly.
        for preset in ScenePreset.builtInPresets {
            let encoded = try JSONEncoder().encode(preset)
            let roundTripped = try JSONDecoder().decode(ScenePreset.self, from: encoded)
            #expect(roundTripped == preset)
        }
    }

    @Test("Custom preset batch encode/decode helpers skip malformed blobs")
    func customPresetDataHelpers() {
        let presetA = ScenePreset(
            id: "custom-a",
            name: "Preset A",
            backgroundStyle: BackgroundStyle(enabled: true, colorType: .solid, solidColor: .sage),
            deviceFrame: .bezelLight,
            aspectRatio: .ratio1x1
        )
        let presetB = ScenePreset(
            id: "custom-b",
            name: "Preset B",
            backgroundStyle: BackgroundStyle(enabled: true, colorType: .liquidGlass),
            deviceFrame: .browserBarDark,
            aspectRatio: .ratio4x3
        )

        var encoded = ScenePreset.encodeCustomPresets([presetA, presetB])
        #expect(encoded.count == 2)

        encoded.append(Data("not-json".utf8))
        let decoded = ScenePreset.decodeCustomPresets(encoded)
        #expect(decoded == [presetA, presetB])
    }

    @Test("Applying a scene preset updates RecordingProject background, deviceFrame, and aspectRatio")
    func applyToProject() {
        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/demo.mov"),
            videoDuration: 10,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080)
        )

        #expect(!ScenePreset.browserShowcase.matches(project))
        ScenePreset.browserShowcase.apply(to: &project)
        #expect(ScenePreset.browserShowcase.matches(project))
        #expect(project.deviceFrame.kind == .minimalBrowser)
        #expect(project.aspectRatio == .ratio16x9)
        #expect(project.backgroundStyle == ScenePreset.browserShowcase.backgroundStyle)
    }
}
