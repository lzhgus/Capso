import Foundation
import Testing
@testable import EditorKit

struct PauseDetectorTests {
    private func tone(_ frames: Int, _ amplitude: Double = 6000) -> [Float] {
        var samples = (0..<(480 * frames)).map { i in
            Float((sin(Double(i) * 440 * 2 * .pi / 48000) * amplitude).rounded()) / 32768
        }
        // End at rest so the first quiet frame contains no transition transient.
        samples[samples.count - 2] = 0
        samples[samples.count - 1] = 0
        return samples
    }

    private func detect(_ samples: [Float], chunk: Int = 2033) throws -> [TrimRegion.TimeRange] {
        var detector = PauseDetector()
        samples.withUnsafeBufferPointer { buffer in
            for i in stride(from: 0, to: buffer.count, by: chunk) {
                detector.append(UnsafeBufferPointer(rebasing: buffer[i..<min(i + chunk, buffer.count)]))
            }
        }
        return try detector.pauses()
    }

    @Test func referenceSignalAndArbitraryChunks() throws {
        var samples = tone(100)
        for length in [12, 15, 40, 250] {
            samples += tone(length, 5)
            samples += tone(100)
        }
        let expected: [TrimRegion.TimeRange] = [.init(start: 2.12, end: 2.27), .init(start: 3.27, end: 3.67),
                                                .init(start: 4.67, end: 7.17)]
        #expect(try detect(samples) == expected)
        #expect(try detect(samples, chunk: 480) == expected)
        #expect(try detect(samples, chunk: samples.count) == expected)
    }

    @Test func quietFricativeIsNotAPause() throws {
        var seed: UInt64 = 71
        let noise: [Float] = (0..<(480 * 35)).map { _ in
            seed = seed &* 6364136223846793005 &+ 1
            return Float(Int(seed >> 56) - 128) / 32768
        }
        let input = tone(100) + tone(50, 5) + tone(100) + noise + tone(100)
        #expect(try detect(input) == [.init(start: 1, end: 1.5)])
    }

    @Test func flatMusicWithDigitalSilence() throws {
        let music = tone(140) + tone(80, 1900) + tone(140)
        #expect(try detect(music).isEmpty)
        let muted = Array(repeating: Float.zero, count: 40 * 480)
        #expect(try detect(music + muted) == [.init(start: 3.6, end: 4)])
        #expect(try detect(muted) == [.init(start: 0, end: 0.4)])
        let varied = tone(100) + tone(50, 5) + tone(100)
        #expect(try detect(varied + muted) == [.init(start: 1, end: 1.5), .init(start: 2.5, end: 2.9)])
    }

    @Test func longMuteAndPartialFrame() throws {
        let mute = Array(repeating: Float.zero, count: 910 * 480 + 479)
        let varied = tone(100) + tone(50, 5) + tone(100)
        #expect(try detect(varied + mute) == [.init(start: 1, end: 1.5), .init(start: 2.5, end: 11.6)])
        #expect(try detect(Array(mute.prefix(15 * 480 - 1))).isEmpty)
    }
}
