import Foundation
import os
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

    @Test("VideoCodec hardware capability cache queries once on success and caches explicit unsupported")
    func hardwareCapabilityCacheMemoizesSuccessfulSnapshot() {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cache = VideoCodec.HardwareCapabilityCache {
            calls.withLock { $0 += 1 }
            return .init(h264: true, hevc: false)
        }

        #expect(cache.isSupported(.h264) == true)
        #expect(cache.isSupported(.hevc) == false)
        #expect(cache.isSupported(.hevc) == false)
        #expect(cache.isSupported(.h264) == true)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("VideoCodec hardware capability cache does not permanently cache enumeration failures")
    func hardwareCapabilityCacheRetriesAfterEnumerationFailure() {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cache = VideoCodec.HardwareCapabilityCache {
            let attempt = calls.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                return nil // Simulate transient VTCopyVideoEncoderList failure
            }
            return .init(h264: true, hevc: true)
        }

        // Transient failure returns conservative fallback without poisoning cache.
        #expect(cache.isSupported(.hevc) == false)
        #expect(calls.withLock { $0 } == 1)

        // Next call retries enumeration and caches the real result.
        #expect(cache.isSupported(.hevc) == true)
        #expect(cache.isSupported(.h264) == true)
        #expect(calls.withLock { $0 } == 2)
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
