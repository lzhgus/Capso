import Foundation
import Testing
@testable import ShareKit

@Suite("ShareKit Performance Benchmarks", .serialized)
struct ShareKitBenchmarkTests {
    @inline(never)
    private static func blackBox<T>(_ value: T) {
        withExtendedLifetime(value) {}
    }

    private static func measureMedianMicroseconds(
        warmup: Int = 2,
        iterations: Int,
        _ body: () throws -> Void
    ) rethrows -> Double {
        for _ in 0..<warmup { try body() }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let elapsed = try clock.measure { try body() }
            let us = Double(elapsed.components.seconds) * 1_000_000.0
                + Double(elapsed.components.attoseconds) / 1e12
            samples.append(us)
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    @Test("Run ShareKit microbenchmarks")
    func runBenchmarks() throws {
        // 1. sha256File on a 32 MB file
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-32mb-\(UUID().uuidString).bin")
        let chunk = Data(repeating: 0x5A, count: 1024 * 1024)
        FileManager.default.createFile(atPath: tmpFile.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmpFile)
        for _ in 0..<32 { try fh.write(contentsOf: chunk) }
        try fh.close()
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let sha256File32MBUS = try Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            let res = try S3CompatibleHTTP.sha256File(tmpFile)
            Self.blackBox(res)
        }

        // 2. SigV4 signedPutRequest x 5,000
        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso-media",
            objectKey: "screenshots/2026/capture_demo.png",
            region: "us-west-2",
            endpoint: nil
        )
        let fixedDate = Date(timeIntervalSince1970: 1_785_412_800)
        let payloadHash = S3CompatibleHTTP.emptyPayloadHash
        let sigV4Sign5kUS = try Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var lastLen = 0
            for i in 0..<5_000 {
                let req = try S3CompatibleHTTP.signedPutRequest(
                    target: target,
                    region: "us-west-2",
                    accessKeyId: "AKIAIOSFODNN7EXAMPLE",
                    secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                    payloadHash: payloadHash,
                    contentLength: 1024 + i,
                    contentType: "image/png",
                    now: fixedDate
                )
                lastLen &+= req.value(forHTTPHeaderField: "Authorization")?.count ?? 0
            }
            Self.blackBox(lastLen)
        }

        // 3. ShareSigning.rfc1123Date x 10,000
        let rfc1123Date10kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var acc = 0
            for i in 0..<10_000 {
                let s = ShareSigning.rfc1123Date(fixedDate.addingTimeInterval(Double(i)))
                acc &+= s.utf8.count
            }
            Self.blackBox(acc)
        }

        // 4. ShareConfig.encodeObjectKey x 20,000 (clean key + key with spaces)
        let encodeKeyClean20kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var acc = 0
            for _ in 0..<20_000 {
                acc &+= ShareConfig.encodeObjectKey("screenshots/2026/ab3x9k2.png").utf8.count
            }
            Self.blackBox(acc)
        }
        let encodeKeySpaces20kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var acc = 0
            for _ in 0..<20_000 {
                acc &+= ShareConfig.encodeObjectKey("screenshots/my screen capture (2026).png").utf8.count
            }
            Self.blackBox(acc)
        }

        // 5. IDGenerator.shortID() x 50,000
        let shortID50kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var acc = 0
            for _ in 0..<50_000 {
                acc &+= IDGenerator.shortID().utf8.count
            }
            Self.blackBox(acc)
        }

        // 6. ShareSigning.hex + hmacSHA1 x 10,000
        let hmacHex10kUS = Self.measureMedianMicroseconds(warmup: 2, iterations: 9) {
            var acc = 0
            for _ in 0..<10_000 {
                let sig = ShareSigning.hex(ShareSigning.hmacSHA1(key: "secret-key-example", message: "PUT\n\nimage/png\nThu, 30 Jul 2026 12:00:00 GMT\n/bucket/a.png"))
                acc &+= sig.utf8.count
            }
            Self.blackBox(acc)
        }

        print("""
        === SHAREKIT BENCHMARKS (median µs) ===
        sha256File_32MB_us: \(String(format: "%.1f", sha256File32MBUS))
        sigV4_signedPut_5k_us: \(String(format: "%.1f", sigV4Sign5kUS))
        rfc1123Date_10k_us: \(String(format: "%.1f", rfc1123Date10kUS))
        encodeObjectKey_clean_20k_us: \(String(format: "%.1f", encodeKeyClean20kUS))
        encodeObjectKey_spaces_20k_us: \(String(format: "%.1f", encodeKeySpaces20kUS))
        shortID_50k_us: \(String(format: "%.1f", shortID50kUS))
        hmacSHA1_hex_10k_us: \(String(format: "%.1f", hmacHex10kUS))
        =======================================
        """)
    }
}
