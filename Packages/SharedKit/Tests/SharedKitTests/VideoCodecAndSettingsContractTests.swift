import Foundation
import Testing
@testable import SharedKit

@Suite("VideoCodec & W0 AppSettings Contracts")
struct VideoCodecAndSettingsContractTests {
    @Test("VideoCodec codable round-trip and cases")
    func videoCodecCodable() throws {
        #expect(VideoCodec.allCases == [.h264, .hevc])
        let encoded = try JSONEncoder().encode(VideoCodec.hevc)
        let decoded = try JSONDecoder().decode(VideoCodec.self, from: encoded)
        #expect(decoded == .hevc)
        _ = VideoCodec.h264.isHardwareSupported
        _ = VideoCodec.isHardwareHEVCSupported
    }

    @Test("AppSettings persists codec, teleprompter, and custom scene presets")
    func newSettingsRoundTrip() {
        let suiteName = "com.capso.tests.w0.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.recordingVideoCodec == .h264)
        #expect(settings.teleprompterText.isEmpty)
        #expect(settings.teleprompterFontSize == 24.0)
        #expect(settings.teleprompterSpeed == 40.0)
        #expect(settings.customScenePresets.isEmpty)

        settings.recordingVideoCodec = .hevc
        settings.teleprompterText = "Hello world"
        settings.teleprompterFontSize = 32.0
        settings.teleprompterSpeed = 55.0
        settings.customScenePresets = [Data("preset-1".utf8)]

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.recordingVideoCodec == .hevc)
        #expect(reloaded.teleprompterText == "Hello world")
        #expect(reloaded.teleprompterFontSize == 32.0)
        #expect(reloaded.teleprompterSpeed == 55.0)
        #expect(reloaded.customScenePresets == [Data("preset-1".utf8)])
    }
}
