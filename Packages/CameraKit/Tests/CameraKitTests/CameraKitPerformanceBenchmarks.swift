import CoreMedia
import Foundation
import Testing
@testable import CameraKit

@Suite("CameraKit Performance Benchmarks", .serialized)
struct CameraKitPerformanceBenchmarks {
    @Test("Benchmark: CameraTimestampMapper.adjustedPTS (50 pauses, 50_000 frames)")
    func benchCameraTimestampMapper() {
        var mapper = CameraTimestampMapper()
        mapper.setOrigin(hostTime: 100.0)
        for p in 0..<50 {
            let start = 105.0 + Double(p) * 10.0
            mapper.pause(at: start)
            mapper.resume(at: start + 2.0)
        }

        let iterations = 50_000
        let baseHost = 610.0
        let clock = ContinuousClock()
        var checksum: Int64 = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let t = baseHost + Double(i) * (1.0 / 60.0)
                if let pts = mapper.adjustedPTS(for: t) {
                    checksum &+= pts.value
                }
            }
        }
        #expect(checksum > 0)
        let totalNs = Double(elapsed.components.seconds) * 1e9
            + Double(elapsed.components.attoseconds) / 1e9
        print(String(format: "[BENCH][CameraKit] CameraTimestampMapper.adjustedPTS (50 pauses): %.1f ns/call (total %.2f ms for %d iters, sum=%lld)",
                     totalNs / Double(iterations), totalNs / 1e6, iterations, checksum))
    }

    @Test("Benchmark: CameraTimestampMapper.isPaused (50 pauses, 100_000 queries)")
    func benchCameraTimestampMapperIsPaused() {
        var mapper = CameraTimestampMapper()
        mapper.setOrigin(hostTime: 100.0)
        for p in 0..<50 {
            let start = 105.0 + Double(p) * 10.0
            mapper.pause(at: start)
            mapper.resume(at: start + 2.0)
        }

        let iterations = 100_000
        let clock = ContinuousClock()
        var pausedCount = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let t = 610.0 + Double(i) * 0.001
                if mapper.isPaused(at: t) {
                    pausedCount += 1
                }
            }
        }
        #expect(pausedCount == 0)
        let totalNs = Double(elapsed.components.seconds) * 1e9
            + Double(elapsed.components.attoseconds) / 1e9
        print(String(format: "[BENCH][CameraKit] CameraTimestampMapper.isPaused (50 pauses): %.1f ns/call (total %.2f ms for %d iters)",
                     totalNs / Double(iterations), totalNs / 1e6, iterations))
    }
}
