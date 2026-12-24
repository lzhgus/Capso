import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import CaptureKit

@Suite("CaptureKit Performance Benchmarks", .serialized)
struct CaptureKitPerformanceBenchmarks {
    private static func makeRealisticPage(width: Int, height: Int) -> [UInt8] {
        var seed: UInt64 = 0x517CC1B727220A95
        @inline(__always) func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33)
        }
        var pixels = [UInt8](repeating: 248, count: width * height * 4)
        for _ in 0..<(height * 2) {
            let x = next() % max(1, width - 20)
            let y = next() % height
            let w = 16 + next() % 180
            let h = 4 + next() % 24
            let r = UInt8(next() & 0xFF)
            let g = UInt8(next() & 0xFF)
            let b = UInt8(next() & 0xFF)
            for row in y..<min(y + h, height) {
                let rowBase = row * width * 4
                for col in x..<min(x + w, width - 16) {
                    let i = rowBase + col * 4
                    pixels[i] = b
                    pixels[i + 1] = g
                    pixels[i + 2] = r
                    pixels[i + 3] = 255
                }
            }
        }
        return pixels
    }

    private static func makeBGRAImage(pixels: [UInt8], width: Int, height: Int) -> CGImage {
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private static func sliceFrame(
        page: [UInt8],
        width: Int,
        viewportHeight: Int,
        scrollY: Int
    ) -> CGImage {
        let start = scrollY * width * 4
        let count = viewportHeight * width * 4
        let slice = Array(page[start..<(start + count)])
        return makeBGRAImage(pixels: slice, width: width, height: viewportHeight)
    }

    @Test("Benchmark: ScrollCaptureController.verticalOffset (1280x900 Retina scroll)")
    func benchScrollVerticalOffset() {
        let width = 1280
        let height = 900
        let page = Self.makeRealisticPage(width: width, height: 2200)
        let frameA = Self.sliceFrame(page: page, width: width, viewportHeight: height, scrollY: 0)
        let frameB = Self.sliceFrame(page: page, width: width, viewportHeight: height, scrollY: 240)
        let frameC = Self.sliceFrame(page: page, width: width, viewportHeight: height, scrollY: 480)

        // Warmup
        _ = ScrollCaptureController.verticalOffset(croppedEarlier: frameA, croppedLater: frameB)

        let iterations = 10
        let clock = ContinuousClock()
        var checksum = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let offset = (i & 1 == 0)
                    ? ScrollCaptureController.verticalOffset(croppedEarlier: frameA, croppedLater: frameB)
                    : ScrollCaptureController.verticalOffset(croppedEarlier: frameB, croppedLater: frameC)
                checksum &+= offset ?? -99999
            }
        }
        #expect(checksum == iterations * 240)
        let perCallMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][CaptureKit] verticalOffset (1280x900): %.3f ms/call (total %.2f ms for %d iters, sum=%d)",
                     perCallMs / Double(iterations), perCallMs, iterations, checksum))
    }

    @Test("Benchmark: ScrollStitcher 20-frame Retina stitch (1440x900, +300px/frame)")
    func benchScrollStitcher() {
        let width = 1440
        let height = 900
        let page = Self.makeRealisticPage(width: width, height: 1500)
        let f0 = Self.sliceFrame(page: page, width: width, viewportHeight: height, scrollY: 0)
        let f1 = Self.sliceFrame(page: page, width: width, viewportHeight: height, scrollY: 300)

        let iterations = 5
        let stitchesPerRun = 20
        let clock = ContinuousClock()
        var totalHeightSum = 0
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                let stitcher = ScrollStitcher()
                stitcher.setInitialFrame(f0)
                for _ in 0..<stitchesPerRun {
                    _ = stitcher.stitch(newFrame: f1, detectedOffset: 300)
                }
                if let img = stitcher.finish() {
                    totalHeightSum &+= img.height
                }
            }
        }
        #expect(totalHeightSum == iterations * (height + stitchesPerRun * 300))
        let totalMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][CaptureKit] ScrollStitcher (20x 1440x300): %.3f ms/run (%.3f ms/stitch, sum=%d)",
                     totalMs / Double(iterations), totalMs / Double(iterations * stitchesPerRun), totalHeightSum))
    }

    @Test("Benchmark: MultiWindowCompositor.prepareLayerImage (2000x1400 Retina window)")
    func benchMultiWindowPrepareLayer() {
        let width = 2000
        let height = 1400
        let pixels = Self.makeRealisticPage(width: width, height: height)
        let image = Self.makeBGRAImage(pixels: pixels, width: width, height: height)
        let pointSize = CGSize(width: 1000, height: 700)

        // Warmup
        _ = MultiWindowCompositor.prepareLayerImage(image, pointSize: pointSize, cornerRadiusPoints: 16)

        let iterations = 10
        let clock = ContinuousClock()
        var checksum = 0
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                if let out = MultiWindowCompositor.prepareLayerImage(
                    image,
                    pointSize: pointSize,
                    cornerRadiusPoints: 16
                ) {
                    checksum &+= out.width &+ out.height
                }
            }
        }
        #expect(checksum == iterations * (width + height))
        let totalMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][CaptureKit] MultiWindowCompositor.prepareLayerImage (2000x1400): %.3f ms/call (sum=%d)",
                     totalMs / Double(iterations), checksum))
    }

    @Test("Benchmark: CaptureMagnifier.samplePixel + luminance + hex (2560x1600 Display P3)")
    func benchMagnifierSamplePixel() throws {
        let width = 2560
        let height = 1600
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        ctx.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())

        // Warmup
        _ = CaptureMagnifier.samplePixel(in: image, x: 100, y: 100)

        let iterations = 2000
        let clock = ContinuousClock()
        var checksum = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let x = (i * 37) % width
                let y = (i * 53) % height
                if let sample = CaptureMagnifier.samplePixel(in: image, x: x, y: y) {
                    checksum &+= sample.r &+ sample.g &+ sample.b &+ (sample.isDark ? 1 : 0)
                    checksum &+= sample.formatted(as: .hex).utf8.count
                }
            }
        }
        #expect(checksum > 0)
        let totalUs = Double(elapsed.components.seconds) * 1e6
            + Double(elapsed.components.attoseconds) / 1e12
        print(String(format: "[BENCH][CaptureKit] CaptureMagnifier.samplePixel+lum+hex (2560x1600 P3): %.3f µs/call (total %.2f ms for %d iters, sum=%d)",
                     totalUs / Double(iterations), totalUs / 1000.0, iterations, checksum))
    }

    @Test("Benchmark: SubtitleFrameGate.evaluate (1920x200 subtitle band)")
    func benchSubtitleFrameGate() {
        let width = 1920
        let height = 200
        let pixelsA = Self.makeRealisticPage(width: width, height: height)
        var pixelsB = pixelsA
        pixelsB[(height / 2 * width + width / 2) * 4] ^= 0x10
        let bandA = Self.makeBGRAImage(pixels: pixelsA, width: width, height: height)
        let bandB = Self.makeBGRAImage(pixels: pixelsB, width: width, height: height)

        var gate = SubtitleFrameGate(forceRecheckInterval: 1000)
        gate.seed(with: bandA)

        let iterations = 100
        let clock = ContinuousClock()
        var changedCount = 0
        let elapsed = clock.measure {
            for i in 0..<iterations {
                let eval = gate.evaluate(i % 10 == 9 ? bandB : bandA)
                if eval.shouldRecognize {
                    changedCount += 1
                }
            }
        }
        #expect(changedCount == 10)
        let totalMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[BENCH][CaptureKit] SubtitleFrameGate.evaluate (1920x200): %.3f ms/call (total %.2f ms for %d iters, changed=%d)",
                     totalMs / Double(iterations), totalMs, iterations, changedCount))
    }

    @Test("Benchmark: ContentEnumerator.windows(from:) (200 windows)")
    func benchContentEnumerator() {
        var entries: [[String: Any]] = []
        entries.reserveCapacity(200)
        for i in 0..<200 {
            let isTiny = (i % 3 == 0)
            let isOffscreen = (i % 5 == 0)
            let pid = pid_t(100 + (i % 25))
            let frame = isTiny
                ? CGRect(x: 0, y: 0, width: 24, height: 24)
                : CGRect(x: CGFloat(i * 5), y: CGFloat(i * 3), width: 900, height: 600)
            entries.append([
                kCGWindowNumber as String: NSNumber(value: UInt32(i + 1)),
                kCGWindowName as String: "  Window Title \(i)  ",
                kCGWindowOwnerName as String: "  App \(pid)  ",
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowBounds as String: frame.dictionaryRepresentation,
                kCGWindowLayer as String: NSNumber(value: i % 7 == 0 ? 25 : 0),
                kCGWindowAlpha as String: NSNumber(value: i % 11 == 0 ? 0.0 : 1.0),
                kCGWindowIsOnscreen as String: NSNumber(value: !isOffscreen),
                kCGWindowSharingState as String: NSNumber(value: CGWindowSharingType.readOnly.rawValue),
            ])
        }
        var apps: [pid_t: ContentEnumerator.RunningApplicationMetadata] = [:]
        for p in 100..<125 {
            apps[pid_t(p)] = .init(bundleIdentifier: "com.example.app\(p)", localizedName: "App \(p)")
        }

        let iterations = 500
        let clock = ContinuousClock()
        var totalFound = 0
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                let res = ContentEnumerator.windows(
                    from: entries,
                    runningAppForPID: { apps[$0] },
                    ownBundleIdentifier: "com.capso.app",
                    ownPID: 999
                )
                totalFound &+= res.count
            }
        }
        #expect(totalFound > 0)
        let totalUs = Double(elapsed.components.seconds) * 1e6
            + Double(elapsed.components.attoseconds) / 1e12
        print(String(format: "[BENCH][CaptureKit] ContentEnumerator.windows (200 entries): %.3f µs/call (total %.2f ms for %d iters, found=%d)",
                     totalUs / Double(iterations), totalUs / 1000.0, iterations, totalFound))
    }

    @Test("Benchmark: Phase 2 CaptureMagnifierSampler vs static CaptureMagnifier.samplePixel (2560x1600 P3)")
    func benchMagnifierSamplerVsStatic() throws {
        let width = 2560
        let height = 1600
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        ctx.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let sampler = CaptureMagnifierSampler(image: image)

        // Warmup
        _ = CaptureMagnifier.samplePixel(in: image, x: 100, y: 100)
        _ = sampler.samplePixel(x: 100, y: 100)

        let iterations = 4000
        let clock = ContinuousClock()
        var beforeSum = 0
        let beforeElapsed = clock.measure {
            for i in 0..<iterations {
                let x = (i * 37) % width
                let y = (i * 53) % height
                if let s = CaptureMagnifier.samplePixel(in: image, x: x, y: y) {
                    beforeSum &+= s.r &+ s.g &+ s.b
                }
            }
        }
        var afterSum = 0
        let afterElapsed = clock.measure {
            for i in 0..<iterations {
                let x = (i * 37) % width
                let y = (i * 53) % height
                if let s = sampler.samplePixel(x: x, y: y) {
                    afterSum &+= s.r &+ s.g &+ s.b
                }
            }
        }
        #expect(beforeSum > 0 && afterSum > 0)
        let beforeUs = (Double(beforeElapsed.components.seconds) * 1e6 + Double(beforeElapsed.components.attoseconds) / 1e12) / Double(iterations)
        let afterUs = (Double(afterElapsed.components.seconds) * 1e6 + Double(afterElapsed.components.attoseconds) / 1e12) / Double(iterations)
        print(String(
            format: "[BENCH][CaptureKit][P2] Magnifier samplePixel (2560x1600 P3): BEFORE(static)=%.3f us/call | AFTER(Sampler)=%.4f us/call | speedup=%.1fx",
            beforeUs, afterUs, beforeUs / max(afterUs, 1e-9)
        ))
    }

    @Test("Benchmark: Phase 3 Magnifier Display P3 BEFORE (reused 1x1 CGContext like old CaptureOverlayView) vs AFTER (CaptureMagnifierSampler)")
    func benchMagnifierP3OverlayBeforeVsAfter() throws {
        let width = 2560
        let height = 1600
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        ctx.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())

        // Reproduces old CaptureOverlayView.MagnifierPixelSampler Display P3 fallback (reused 1x1 CGContext).
        let reusedCtx = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        reusedCtx.setBlendMode(.copy)
        reusedCtx.interpolationQuality = .none
        let rawBytes = try #require(reusedCtx.data).assumingMemoryBound(to: UInt8.self)

        let sampler = CaptureMagnifierSampler(image: image)
        _ = sampler.samplePixel(x: 100, y: 100)

        let iterations = 4000
        let clock = ContinuousClock()
        var beforeSum = 0
        let beforeElapsed = clock.measure {
            for i in 0..<iterations {
                let x = (i * 37) % width
                let y = (i * 53) % height
                if let px = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) {
                    reusedCtx.draw(px, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    beforeSum &+= Int(rawBytes[0]) &+ Int(rawBytes[1]) &+ Int(rawBytes[2])
                }
            }
        }
        var afterSum = 0
        let afterElapsed = clock.measure {
            for i in 0..<iterations {
                let x = (i * 37) % width
                let y = (i * 53) % height
                if let s = sampler.samplePixel(x: x, y: y) {
                    afterSum &+= s.r &+ s.g &+ s.b
                }
            }
        }
        #expect(beforeSum > 0 && afterSum > 0)
        let beforeUs = (Double(beforeElapsed.components.seconds) * 1e6 + Double(beforeElapsed.components.attoseconds) / 1e12) / Double(iterations)
        let afterUs = (Double(afterElapsed.components.seconds) * 1e6 + Double(afterElapsed.components.attoseconds) / 1e12) / Double(iterations)
        print(String(
            format: "[BENCH][CaptureKit][P3] Magnifier P3 Overlay (2560x1600): BEFORE(reused-1x1-CGContext)=%.3f us/call | AFTER(CaptureMagnifierSampler)=%.4f us/call | speedup=%.1fx",
            beforeUs, afterUs, beforeUs / max(afterUs, 1e-9)
        ))
    }

    @Test("Benchmark: Phase 3 WindowInfo NSRunningApplication Metadata Cache (real live PIDs across 50 snapshots)")
    func benchWindowInfoMetadataCacheLivePIDs() {
        let liveList = (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]]) ?? []

        // Build a deterministic 200-window snapshot using real running process PIDs from this machine
        // so BEFORE measures real NSRunningApplication(processIdentifier:) AppKit/LaunchServices cost.
        let runningApps = NSWorkspace.shared.runningApplications
        let sampleApps = Array(runningApps.prefix(25))
        let entries: [[String: Any]]
        if !liveList.isEmpty && liveList.count >= 20 {
            entries = liveList
        } else {
            var synthetic: [[String: Any]] = []
            synthetic.reserveCapacity(100)
            for i in 0..<100 {
                let app = sampleApps[i % max(1, sampleApps.count)]
                synthetic.append([
                    kCGWindowNumber as String: NSNumber(value: UInt32(i + 1)),
                    kCGWindowName as String: "Window \(i)",
                    kCGWindowOwnerName as String: app.localizedName ?? "App",
                    kCGWindowOwnerPID as String: NSNumber(value: app.processIdentifier),
                    kCGWindowBounds as String: CGRect(x: 100, y: 100, width: 900, height: 600).dictionaryRepresentation,
                    kCGWindowLayer as String: NSNumber(value: 0),
                    kCGWindowAlpha as String: NSNumber(value: 1.0),
                    kCGWindowIsOnscreen as String: NSNumber(value: true),
                    kCGWindowSharingState as String: NSNumber(value: CGWindowSharingType.readOnly.rawValue),
                ])
            }
            entries = synthetic
        }

        let liveLookup: @Sendable (pid_t) -> ContentEnumerator.RunningApplicationMetadata? = { pid in
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
            return ContentEnumerator.RunningApplicationMetadata(
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName,
                activationPolicyRawValue: app.activationPolicy.rawValue
            )
        }
        let cache = ContentEnumerator.RunningApplicationMetadataCache(
            ttl: 5.0,
            negativeTTL: 2.0,
            maxEntries: 256,
            lookup: liveLookup
        )

        // Warmup 1 pass
        _ = ContentEnumerator.windows(from: entries, runningAppForPID: liveLookup)
        _ = ContentEnumerator.windows(from: entries, runningAppCache: cache)

        let snapshots = 50
        let clock = ContinuousClock()
        var beforeCount = 0
        let beforeElapsed = clock.measure {
            for _ in 0..<snapshots {
                beforeCount &+= ContentEnumerator.windows(from: entries, runningAppForPID: liveLookup).count
            }
        }
        var afterCount = 0
        let afterElapsed = clock.measure {
            for _ in 0..<snapshots {
                afterCount &+= ContentEnumerator.windows(from: entries, runningAppCache: cache).count
            }
        }
        #expect(beforeCount == afterCount)
        let beforeUs = (Double(beforeElapsed.components.seconds) * 1e6 + Double(beforeElapsed.components.attoseconds) / 1e12) / Double(snapshots)
        let afterUs = (Double(afterElapsed.components.seconds) * 1e6 + Double(afterElapsed.components.attoseconds) / 1e12) / Double(snapshots)
        print(String(
            format: "[BENCH][CaptureKit][P3] ContentEnumerator.windows (%d entries, real NSRunningApplication): BEFORE(uncached)=%.1f us/snapshot | AFTER(PID cache)=%.1f us/snapshot | speedup=%.2fx (hits=%d, misses=%d)",
            entries.count, beforeUs, afterUs, beforeUs / max(afterUs, 1e-6), cache.stats.hits, cache.stats.misses
        ))
    }
}
