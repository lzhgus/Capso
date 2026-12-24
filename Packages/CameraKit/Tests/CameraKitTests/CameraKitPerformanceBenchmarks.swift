import CapsoTestSupport
import CoreMedia
import Foundation
import Testing
@testable import CameraKit

@Suite("CameraKit Performance Benchmarks", .serialized)
struct CameraKitPerformanceBenchmarks {
    private func makeMapperWith50Pauses() -> CameraTimestampMapper {
        var mapper = CameraTimestampMapper()
        mapper.setOrigin(hostTime: 100.0)
        for p in 0..<50 {
            let start = 105.0 + Double(p) * 10.0
            mapper.pause(at: start)
            mapper.resume(at: start + 2.0)
        }
        return mapper
    }

    @Test("Benchmark: CameraTimestampMapper.adjustedPTS (50 pauses, 50_000 frames)")
    func benchCameraTimestampMapper() {
        var mapper = makeMapperWith50Pauses()
        let iterations = 50_000
        let baseHost = 610.0
        var checksum: Int64 = 0
        let elapsedUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for i in 0..<iterations {
                let t = baseHost + Double(i) * (1.0 / 60.0)
                if let pts = mapper.adjustedPTS(for: t) {
                    checksum &+= pts.value
                }
            }
        }
        blackBox(checksum)
        #expect(checksum > 0)
        print(String(format: "[BENCH][CameraKit] CameraTimestampMapper.adjustedPTS (50 pauses): %.1f ns/call (total %.2f ms for %d iters, sum=%lld)",
                     (elapsedUs * 1_000.0) / Double(iterations), elapsedUs / 1_000.0, iterations, checksum))
    }

    @Test("Benchmark: CameraTimestampMapper.isPaused (50 pauses, 100_000 queries)")
    func benchCameraTimestampMapperIsPaused() {
        let mapper = makeMapperWith50Pauses()
        let iterations = 100_000
        var pausedCount = 0
        let elapsedUs = measureMedianMicroseconds(warmup: 0, iterations: 1) {
            for i in 0..<iterations {
                let t = 610.0 + Double(i) * 0.001
                if mapper.isPaused(at: t) {
                    pausedCount += 1
                }
            }
        }
        blackBox(pausedCount)
        #expect(pausedCount == 0)
        print(String(format: "[BENCH][CameraKit] CameraTimestampMapper.isPaused (50 pauses): %.1f ns/call (total %.2f ms for %d iters)",
                     (elapsedUs * 1_000.0) / Double(iterations), elapsedUs / 1_000.0, iterations))
    }
}
