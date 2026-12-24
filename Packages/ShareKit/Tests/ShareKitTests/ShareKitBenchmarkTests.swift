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

    @Test("Benchmark BEFORE vs AFTER: S3 32 MiB multipart parallel upload & zero pre-hash UNSIGNED-PAYLOAD")
    func benchmarkMultipartAndUnsignedPayload() async throws {
        // Create a 32 MiB recording fixture.
        let fileSize = 32 * 1024 * 1024
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-bench-mp-32mb-\(UUID().uuidString).bin")
        let chunk = Data(repeating: 0x3C, count: 1024 * 1024)
        FileManager.default.createFile(atPath: tmpFile.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmpFile)
        for _ in 0..<32 { try fh.write(contentsOf: chunk) }
        try fh.close()
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        // 1. Live 8 MiB part range read + SHA-256 (actual live multipart upload path)
        let (partFD, _) = try S3CompatibleHTTP.openRegularFile(tmpFile)
        defer { Darwin.close(partFD) }
        let readAndHash8MiBUS = try Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            let part = try S3CompatibleHTTP.readFileRange(fd: partFD, offset: 0, length: 8 * 1024 * 1024)
            let hash = S3CompatibleHTTP.sha256Hex(part)
            Self.blackBox(hash)
        }
        print(String(format: "[BENCH][ShareKit] live 8 MiB readFileRange + sha256Hex: %.1f µs", readAndHash8MiBUS))

        // 2. Pre-upload signing preparation on 32 MiB HTTPS file:
        //    BEFORE: full-file sha256File + signedPutRequest
        //    AFTER:  regularFileSize + UNSIGNED-PAYLOAD signedPutRequest (HTTPS)
        let httpsTarget = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso-media",
            objectKey: "recordings/demo-32mb.mp4",
            region: "us-west-2",
            endpoint: nil
        )
        let fixedDate = Date(timeIntervalSince1970: 1_785_412_800)

        let beforePreHashUS = try Self.measureMedianMicroseconds(warmup: 1, iterations: 7) {
            let (hash, size) = try S3CompatibleHTTP.sha256File(tmpFile)
            let req = try S3CompatibleHTTP.signedPutRequest(
                target: httpsTarget,
                region: "us-west-2",
                accessKeyId: "AKIAIOSFODNN7EXAMPLE",
                secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                payloadHash: hash,
                contentLength: size,
                contentType: "video/mp4",
                now: fixedDate
            )
            Self.blackBox(req)
        }

        let afterUnsignedUS = try Self.measureMedianMicroseconds(warmup: 2, iterations: 15) {
            let size = try S3CompatibleHTTP.regularFileSize(of: tmpFile)
            let req = try S3CompatibleHTTP.signedPutRequest(
                target: httpsTarget,
                region: "us-west-2",
                accessKeyId: "AKIAIOSFODNN7EXAMPLE",
                secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                payloadHash: S3CompatibleHTTP.unsignedPayloadHash,
                contentLength: size,
                contentType: "video/mp4",
                now: fixedDate
            )
            Self.blackBox(req)
        }
        let preHashSpeedup = beforePreHashUS / max(afterUnsignedUS, 0.001)
        print(String(format: "[BENCH][ShareKit] 32 MiB HTTPS pre-upload prep BEFORE (sha256File): %.1f µs | AFTER (UNSIGNED-PAYLOAD): %.1f µs | speedup: %.1fx", beforePreHashUS, afterUnsignedUS, preHashSpeedup))

        // 2. End-to-end 32 MiB loopback upload: Single PUT vs 4-stream Multipart (8 MiB parts)
        let server = try await MockS3LoopbackServer()
        defer { server.stop() }
        let session = ShareHTTP.makeSession()
        defer { session.invalidateAndCancel() }
        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: "capso",
            objectKey: "recordings/demo-32mb.mp4",
            region: "us-east-1",
            endpoint: "http://127.0.0.1:\(server.port)"
        )

        let singlePutOptions = S3UploadOptions(
            multipartThresholdBytes: 64 * 1024 * 1024,
            multipartPartSizeBytes: 8 * 1024 * 1024,
            maxConcurrentPartUploads: 1,
            unsignedPayloadOverHTTPS: false
        )
        let multipartOptions = S3UploadOptions(
            multipartThresholdBytes: 16 * 1024 * 1024,
            multipartPartSizeBytes: 8 * 1024 * 1024,
            maxConcurrentPartUploads: 4,
            unsignedPayloadOverHTTPS: false
        )

        // Warmup
        try await S3CompatibleHTTP.putObject(
            file: tmpFile,
            target: target,
            region: "us-east-1",
            accessKeyId: "AKID",
            secretAccessKey: "SECRET",
            contentType: "video/mp4",
            session: session,
            options: singlePutOptions
        )

        let clock = ContinuousClock()
        let runs = 3
        var singleSamplesMs: [Double] = []
        var multipartSamplesMs: [Double] = []

        for _ in 0..<runs {
            let t0 = clock.now
            try await S3CompatibleHTTP.putObject(
                file: tmpFile,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                session: session,
                options: singlePutOptions
            )
            let d0 = clock.now - t0
            singleSamplesMs.append(Double(d0.components.seconds) * 1000.0 + Double(d0.components.attoseconds) / 1e15)

            let t1 = clock.now
            try await S3CompatibleHTTP.putObject(
                file: tmpFile,
                target: target,
                region: "us-east-1",
                accessKeyId: "AKID",
                secretAccessKey: "SECRET",
                contentType: "video/mp4",
                session: session,
                options: multipartOptions
            )
            let d1 = clock.now - t1
            multipartSamplesMs.append(Double(d1.components.seconds) * 1000.0 + Double(d1.components.attoseconds) / 1e15)
        }

        singleSamplesMs.sort()
        multipartSamplesMs.sort()
        let singleMedMs = singleSamplesMs[runs / 2]
        let mpMedMs = multipartSamplesMs[runs / 2]
        let singleMiBs = 32.0 / (singleMedMs / 1000.0)
        let mpMiBs = 32.0 / (mpMedMs / 1000.0)
        print(String(format: "[BENCH][ShareKit] 32 MiB loopback upload BEFORE (single PUT): %.2f ms (%.1f MiB/s) | AFTER (4-part parallel multipart): %.2f ms (%.1f MiB/s) | speedup: %.2fx", singleMedMs, singleMiBs, mpMedMs, mpMiBs, singleMedMs / max(mpMedMs, 1e-6)))
        #expect(server.snapshot.completedObject?.count == fileSize)
        #expect(server.snapshot.sha256Mismatches == 0)
    }
}
