import CoreGraphics
import Foundation
import Testing
@testable import OCRKit

@Suite("OCRKit Performance Benchmarks", .serialized)
struct OCRKitPerformanceBenchmarkTests {
    private static func makeMixedOCRLines(count: Int) -> [TextRegion] {
        let templates = [
            "File  Edit  View  Navigate  Refactor  Run  Tools  Window  Help",
            "Welcome to Capso — local screenshot & screen recording studio",
            "这是一段普通的中文界面文本，用于测试屏幕截图的敏感信息检测性能。",
            "func processFrame(_ buffer: CVPixelBuffer, at timestamp: CMTime) async throws",
            "Build succeeded in 2.41s — 0 warnings, 0 errors (arm64-apple-macosx)",
            "System Settings > Privacy & Security > Screen & System Audio Recording",
            "https://github.com/example/capso/pull/1428/files#diff-91a3f2",
            "Exporting 4K 60fps HEVC video with hardware acceleration enabled",
            "Contact jane.doe+work@mail.example.co.uk or call +1 (415) 555-0132",
            "Host 192.168.1.10:8080 SSN 123-45-6789 password: superSecretValue99",
        ]
        var regions: [TextRegion] = []
        regions.reserveCapacity(count)
        for i in 0..<count {
            let row = i / 2
            let col = i % 2
            let text = templates[i % templates.count]
            regions.append(
                TextRegion(
                    text: text,
                    boundingBox: CGRect(
                        x: CGFloat(20 + col * 520),
                        y: CGFloat(10 + row * 26 + (col == 1 ? 3 : 0)),
                        width: 480,
                        height: 20
                    ),
                    confidence: 0.98
                )
            )
        }
        return regions
    }

    @Test("Benchmark SensitiveDataDetector.detectMatches on mixed OCR text")
    func benchmarkDetectMatchesMixed() {
        let lines = Self.makeMixedOCRLines(count: 500).map(\.text)
        let iterations = 10
        let clock = ContinuousClock()

        // Warmup
        var warmupCount = 0
        for line in lines.prefix(50) {
            warmupCount += SensitiveDataDetector.detectMatches(in: line).count
        }
        #expect(warmupCount > 0)

        let start = clock.now
        var totalMatches = 0
        for _ in 0..<iterations {
            for line in lines {
                totalMatches += SensitiveDataDetector.detectMatches(in: line).count
            }
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        let totalLines = lines.count * iterations
        let linesPerSec = Double(totalLines) / (ms / 1000.0)
        print(String(format: "[BENCH][OCRKit] detectMatches(mixed %d lines): %.3f ms (%.0f lines/s, matches=%d)", totalLines, ms, linesPerSec, totalMatches))
        #expect(totalMatches == 250 * iterations)
    }

    @Test("Benchmark SensitiveDataDetector.detectMatches on clean UI/CJK text")
    func benchmarkDetectMatchesClean() {
        let cleanTemplates = [
            "File  Edit  View  Navigate  Refactor  Run  Tools  Window  Help",
            "这是一段普通的中文界面文本，用于测试屏幕截图的敏感信息检测性能。",
            "Welcome to Capso — local screenshot & screen recording studio",
            "Exporting 4K 60fps HEVC video with hardware acceleration enabled",
            "System Settings > Privacy & Security > Screen & System Audio Recording",
        ]
        let lines = (0..<500).map { cleanTemplates[$0 % cleanTemplates.count] }
        let iterations = 20
        let clock = ContinuousClock()

        for line in lines.prefix(20) {
            _ = SensitiveDataDetector.detectMatches(in: line)
        }

        let start = clock.now
        var totalMatches = 0
        for _ in 0..<iterations {
            for line in lines {
                totalMatches += SensitiveDataDetector.detectMatches(in: line).count
            }
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        let totalLines = lines.count * iterations
        let linesPerSec = Double(totalLines) / (ms / 1000.0)
        print(String(format: "[BENCH][OCRKit] detectMatches(clean %d lines): %.3f ms (%.0f lines/s, matches=%d)", totalLines, ms, linesPerSec, totalMatches))
        #expect(totalMatches == 0)
    }

    @Test("Benchmark SensitiveDataDetector.detectRegions(from:imageSize:) on 500 OCR lines")
    func benchmarkDetectRegionsFromText() {
        let regions = Self.makeMixedOCRLines(count: 500)
        let imageSize = CGSize(width: 2560, height: 14400)
        let iterations = 5
        let clock = ContinuousClock()

        _ = SensitiveDataDetector.detectRegions(from: Array(regions.prefix(50)), imageSize: imageSize)

        let start = clock.now
        var totalRegions = 0
        for _ in 0..<iterations {
            totalRegions += SensitiveDataDetector.detectRegions(from: regions, imageSize: imageSize).count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][OCRKit] detectRegions(from: 500 lines x%d): %.3f ms (%.3f ms/pass, regions=%d)", iterations, ms, ms / Double(iterations), totalRegions))
        #expect(totalRegions == 250 * iterations)
    }

    @Test("Benchmark SensitiveDataDetector.mergeDuplicates on 2,000 regions")
    func benchmarkMergeDuplicates() {
        var regions: [SensitiveRegion] = []
        regions.reserveCapacity(2000)
        for i in 0..<1800 {
            let x = CGFloat((i % 30) * 120)
            let y = CGFloat((i / 30) * 28)
            regions.append(
                SensitiveRegion(
                    kind: .email,
                    matchedText: "user\(i)@example.com",
                    boundingBox: CGRect(x: x, y: y, width: 100, height: 20)
                )
            )
        }
        // Add 200 near-duplicate overlapping boxes
        for i in 0..<200 {
            let src = regions[i * 9]
            regions.append(
                SensitiveRegion(
                    kind: .email,
                    matchedText: src.matchedText,
                    boundingBox: src.boundingBox.offsetBy(dx: 2, dy: 1)
                )
            )
        }

        let iterations = 5
        let clock = ContinuousClock()
        _ = SensitiveDataDetector.mergeDuplicates(Array(regions.prefix(100)))

        let start = clock.now
        var totalCount = 0
        for _ in 0..<iterations {
            totalCount += SensitiveDataDetector.mergeDuplicates(regions).count
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][OCRKit] mergeDuplicates(2000 boxes x%d): %.3f ms (%.3f ms/pass, merged=%d)", iterations, ms, ms / Double(iterations), totalCount / iterations))
        #expect(totalCount == 1800 * iterations)
    }

    @Test("Benchmark TextRecognizer.sortTopToBottomLeftToRight on 2,000 regions")
    func benchmarkSortRegions() {
        var regions: [TextRegion] = []
        regions.reserveCapacity(2000)
        for i in 0..<2000 {
            let shuffled = (i * 7919) % 2000
            let row = shuffled / 20
            let col = shuffled % 20
            regions.append(
                TextRegion(
                    text: "cell-\(row)-\(col)",
                    boundingBox: CGRect(
                        x: CGFloat(col * 80),
                        y: CGFloat(row * 30 + (col % 5)),
                        width: 70,
                        height: 18
                    ),
                    confidence: 0.99
                )
            )
        }

        let iterations = 20
        let clock = ContinuousClock()
        _ = TextRecognizer.sortTopToBottomLeftToRight(regions, rowTolerance: 10)

        let start = clock.now
        var checksum = 0
        for _ in 0..<iterations {
            let sorted = TextRecognizer.sortTopToBottomLeftToRight(regions, rowTolerance: 10)
            checksum &+= sorted.count &+ Int(sorted.first?.boundingBox.minX ?? 0) &+ Int(sorted.last?.boundingBox.minY ?? 0)
        }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][OCRKit] sortTopToBottomLeftToRight(2000 regions x%d): %.3f ms (%.3f ms/pass, checksum=%d)", iterations, ms, ms / Double(iterations), checksum))
        #expect(checksum != 0)
    }

    // MARK: - Differential & Edge-Case Correctness Tests

    @Test("Differential: mergeDuplicates spatial hash grid matches brute-force O(N^2) oracle")
    func differentialMergeDuplicatesMatchesOracle() {
        func oracleMerge(_ regions: [SensitiveRegion]) -> [SensitiveRegion] {
            var merged: [SensitiveRegion] = []
            for region in regions where !region.boundingBox.isEmpty {
                let box = region.boundingBox
                let duplicate = merged.firstIndex {
                    let overlap = $0.boundingBox.intersection(box)
                    let smaller = min($0.boundingBox.width * $0.boundingBox.height, box.width * box.height)
                    return !overlap.isNull && overlap.width * overlap.height >= smaller * 0.8
                }
                if let duplicate {
                    let existing = merged[duplicate]
                    merged[duplicate] = SensitiveRegion(
                        kind: existing.kind,
                        matchedText: existing.matchedText,
                        boundingBox: existing.boundingBox.union(box)
                    )
                } else {
                    merged.append(region)
                }
            }
            return merged
        }

        var seed: UInt64 = 0x5EED_CAFE_1122_3344
        func nextUnit() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 11) & 0x1F_FFFF) / CGFloat(0x20_0000)
        }

        for trial in 0..<25 {
            var regions: [SensitiveRegion] = []
            for i in 0..<80 {
                let x = (nextUnit() - 0.1) * 500
                let y = (nextUnit() - 0.1) * 400
                let w: CGFloat = (i % 19 == 0) ? 450 : (20 + nextUnit() * 140)
                let h: CGFloat = (i % 23 == 0) ? 260 : (12 + nextUnit() * 40)
                regions.append(
                    SensitiveRegion(
                        kind: .email,
                        matchedText: "r\(trial)-\(i)",
                        boundingBox: CGRect(x: x, y: y, width: w, height: h)
                    )
                )
            }
            for i in 0..<30 {
                let base = regions[i * 2].boundingBox
                regions.append(
                    SensitiveRegion(
                        kind: .phone,
                        matchedText: "dup-\(i)",
                        boundingBox: base.offsetBy(dx: 3, dy: 2)
                    )
                )
            }
            let actual = SensitiveDataDetector.mergeDuplicates(regions)
            let expected = oracleMerge(regions)
            #expect(actual == expected, "Mismatch in trial \(trial)")
        }
    }

    @Test("Differential: containsHTTPURL matches NSRegularExpression across edge cases")
    func differentialContainsHTTPURLMatchesRegex() throws {
        let regex = try NSRegularExpression(pattern: #"https?://[^\s]+"#, options: .caseInsensitive)
        let samples = [
            "", "http://", "https://", "http:// ", "https://\t", "https://\n",
            "HTTP://x", "hTtPs://example.com", "visit http://a.b/c?d=1 now",
            "ftp://example.com", "mailto:a@b.com", "http:/missing-slash",
            "https://中文.example", "https://\u{00A0}nbsp-only", "prefix https://ok.io\u{00A0}after",
            "a://b", "http://a", "HTTPS://127.0.0.1:8080/path",
        ]
        for s in samples {
            let expected = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
            let actual = TextRecognizer.containsHTTPURL(s)
            #expect(actual == expected, "Mismatch for sample: \(s.debugDescription)")
        }
    }

    @Test("Edge cases: SensitiveDataDetector pre-filter handles Unicode/case/prefix variants")
    func sensitiveDataPrefilterEdgeCases() {
        let awsABIA = "ABIA" + "IOSFODNN7EXAMPLE"
        let awsACCA = "ACCA" + "IOSFODNN7EXAMPLE"
        let awsASIA = "ASIA" + "IOSFODNN7EXAMPLE"
        #expect(SensitiveDataDetector.detectMatches(in: "key \(awsABIA)").map(\.kind) == [.awsKey])
        #expect(SensitiveDataDetector.detectMatches(in: "key \(awsACCA)").map(\.kind) == [.awsKey])
        #expect(SensitiveDataDetector.detectMatches(in: "key \(awsASIA)").map(\.kind) == [.awsKey])
        #expect(SensitiveDataDetector.detectMatches(in: "BEARER abcdefghijklmnopqrstuv").map(\.kind) == [.bearerToken])
        #expect(SensitiveDataDetector.detectMatches(in: "中文前缀 password：secretValue123 后缀").map(\.matchedText) == ["secretValue123"])
        #expect(SensitiveDataDetector.detectMatches(in: "PRIVATE_KEY => myVal99").map(\.matchedText) == ["myVal99"])
        // Minimum-length 15-byte Slack token (xox[baprs]- + 10 chars) must not be skipped by pre-filter.
        let minSlackToken = "xox" + "b-1234567890"
        #expect(minSlackToken.utf8.count == 15)
        #expect(SensitiveDataDetector.detectMatches(in: minSlackToken).map(\.kind) == [.apiSecret])
    }
}
