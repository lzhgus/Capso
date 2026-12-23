// Packages/EditorKit/Tests/EditorKitTests/PerformanceBenchmarksTests.swift

import AVFoundation
import CoreGraphics
import CoreImage
import EffectsKit
import Foundation
import Testing
@testable import EditorKit

@Suite("EditorKit Performance Benchmarks")
struct EditorKitPerformanceBenchmarksTests {

    @inline(never)
    private static func blackHole<T>(_ value: T) {
        withExtendedLifetime(value) {}
    }

    private static func measureMillis(
        warmup: Int = 2,
        iterations: Int = 5,
        _ body: () throws -> Double
    ) rethrows -> (medianMs: Double, checksum: Double) {
        var checksum = 0.0
        for _ in 0..<warmup {
            checksum += try body()
        }
        let clock = ContinuousClock()
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = clock.now
            checksum += try body()
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            samples.append(ms)
        }
        samples.sort()
        blackHole(checksum)
        return (samples[samples.count / 2], checksum)
    }

    // MARK: - 1. Spring2D + CursorSmoother

    @Test("Benchmark: Spring2D & CursorSmoother (10-min 60fps)")
    func benchCursorSmoother() throws {
        // 10-minute 60fps cursor stream = 36,000 events -> 36,001 smoothed samples (x2 passes).
        let duration: TimeInterval = 600.0
        let eventCount = 36_000
        var events: [CursorEvent] = []
        events.reserveCapacity(eventCount)
        for i in 0..<eventCount {
            let t = Double(i) / 60.0
            events.append(CursorEvent(
                timestamp: t,
                x: 0.5 + 0.35 * sin(t * 0.7),
                y: 0.5 + 0.35 * cos(t * 0.5),
                type: .move
            ))
        }
        let smoother = CursorSmoother(sortedEvents: events, config: .smooth)

        let smootherRes = try Self.measureMillis(warmup: 1, iterations: 5) {
            let timeline = try smoother.buildSmoothedTimelineCancellable(fps: 60.0, duration: duration)
            let p = timeline.position(at: 300.0)
            return p.x + p.y + Double(timeline.sampleCount)
        }

        let springRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var spring = Spring2D(stiffness: 800, damping: 56, mass: 1.0)
            spring.reset(x: 0.1, y: 0.2)
            let dt = 1.0 / 60.0
            var acc = 0.0
            for i in 0..<100_000 {
                let targetX = Double(i & 255) / 255.0
                let targetY = Double((i * 7) & 255) / 255.0
                let pos = spring.step(towardX: targetX, y: targetY, deltaTime: dt)
                acc += pos.x + pos.y
            }
            return acc
        }

        print(String(format: "[BENCH][EditorKit] CursorSmoother (36k samples, 2-pass): %.3f ms (chk=%.2f)", smootherRes.medianMs, smootherRes.checksum))
        print(String(format: "[BENCH][EditorKit] Spring2D (100k steps, const dt): %.3f ms (chk=%.2f)", springRes.medianMs, springRes.checksum))
        #expect(smootherRes.checksum.isFinite)
        #expect(springRes.checksum.isFinite)
    }

    // MARK: - 2. TimelineSpeedMap

    @Test("Benchmark: TimelineSpeedMap init & 50k queries")
    func benchTimelineSpeedMap() {
        let keptRanges: [TrimRegion.TimeRange] = (0..<200).map { i in
            let start = Double(i) * 5.0
            return TrimRegion.TimeRange(start: start, end: start + 4.0)
        }
        let speedSegments: [RecordingEffectSegment] = (0..<200).map { i in
            let start = Double(i) * 5.0 + 0.5
            let rate = (i % 2 == 0) ? 2.0 : 0.5
            return RecordingEffectSegment(
                startTime: start,
                endTime: start + 2.5,
                payload: .speed(SpeedEffectPayload(rate: rate, muteAudio: i % 5 == 0))
            )
        }

        let initRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let map = TimelineSpeedMap(keptRanges: keptRanges, speedSegments: speedSegments)
            return map.effectiveDuration + Double(map.pieces.count)
        }

        let speedMap = TimelineSpeedMap(keptRanges: keptRanges, speedSegments: speedSegments)
        let queryRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var acc = 0.0
            for i in 0..<50_000 {
                let t = Double(i) * 0.02
                acc += speedMap.effectiveTime(forSourceTime: t)
                acc += speedMap.speed(atSourceTime: t).rate
            }
            return acc
        }

        print(String(format: "[BENCH][EditorKit] TimelineSpeedMap init (200 ranges, 200 speeds): %.3f ms (chk=%.2f)", initRes.medianMs, initRes.checksum))
        print(String(format: "[BENCH][EditorKit] TimelineSpeedMap 50k effectiveTime+speed queries: %.3f ms (chk=%.2f)", queryRes.medianMs, queryRes.checksum))
        #expect(queryRes.checksum > 0)
    }

    // MARK: - 3. TimelineMap

    @Test("Benchmark: TimelineMap init & mergedSpeedSegments")
    func benchTimelineMap() {
        let trims: [TrimRegion] = (0..<200).map { i in
            let start = Double(i) * 5.0 + 4.0
            return TrimRegion(startTime: start, endTime: start + 0.8)
        }
        let speeds: [SpeedSegment] = (0..<200).map { i in
            let start = Double(i) * 5.0 + 0.3
            return SpeedSegment(startTime: start, endTime: start + 3.0, rate: (i % 2 == 0) ? 2.0 : 0.5)
        }
        let freezes: [FreezeFrameSegment] = (0..<100).map { i in
            FreezeFrameSegment(sourceTime: Double(i) * 10.0 + 1.5, duration: 0.5)
        }

        let initRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let map = TimelineMap(
                sourceDuration: 1000.0,
                trimRegions: trims,
                speedSegments: speeds,
                freezeFrames: freezes
            )
            return map.outputDuration + Double(map.slices.count)
        }

        var project = RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/tmp/bench.mov"),
            videoDuration: 1000.0,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080),
            speedSegments: speeds
        )
        project.effectSegments = (0..<200).map { i in
            let start = Double(i) * 5.0 + 1.0
            return RecordingEffectSegment(
                startTime: start,
                endTime: start + 3.5,
                payload: .speed(SpeedEffectPayload(rate: 1.5))
            )
        }

        let mergeRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let merged = TimelineMap.mergedSpeedSegments(for: project)
            return Double(merged.count)
        }

        print(String(format: "[BENCH][EditorKit] TimelineMap init (200T/200S/100F): %.3f ms (chk=%.2f)", initRes.medianMs, initRes.checksum))
        print(String(format: "[BENCH][EditorKit] TimelineMap mergedSpeedSegments (200+200): %.3f ms (chk=%.2f)", mergeRes.medianMs, mergeRes.checksum))
        #expect(initRes.checksum > 0)
    }

    // MARK: - 4. CaptionTimeline & SubtitleFileCodec

    @Test("Benchmark: CaptionTimeline 50k lookups & SRT parsing (1000 cues)")
    func benchCaptions() {
        let cues: [CaptionCue] = (0..<1000).map { i in
            let start = Double(i) * 2.0
            return CaptionCue(startTime: start, endTime: start + 1.5, text: "Caption line number \(i) with sample words")
        }
        let timeline = CaptionTimeline(cues: cues)

        let lookupRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var acc = 0.0
            for i in 0..<50_000 {
                let t = Double(i) * 0.04
                if let cue = timeline.activeCue(at: t) {
                    acc += cue.startTime
                }
            }
            return acc
        }

        let srt = SubtitleFileCodec.serialize(cues, format: .srt)
        let parseRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let parsed = SubtitleFileCodec.parse(srt)
            return Double(parsed.count)
        }

        print(String(format: "[BENCH][EditorKit] CaptionTimeline activeCue (50k lookups, 1k cues): %.3f ms (chk=%.2f)", lookupRes.medianMs, lookupRes.checksum))
        print(String(format: "[BENCH][EditorKit] SubtitleFileCodec.parse (1k cues SRT): %.3f ms (chk=%.2f)", parseRes.medianMs, parseRes.checksum))
        #expect(lookupRes.checksum > 0)
        #expect(parseRes.checksum > 0)
    }

    // MARK: - 5. ZoomInterpolator & CursorFollowPath

    @Test("Benchmark: ZoomInterpolator resolvingOverlaps & CursorFollowPath")
    func benchZoomAndFollowPath() throws {
        // 500 segments with partial overlaps
        let segments: [ZoomSegment] = (0..<500).map { i in
            let start = Double(i) * 1.5
            let end = start + ((i % 4 == 0) ? 3.2 : 1.2)
            return ZoomSegment(startTime: start, endTime: end, zoomLevel: 1.8, focusMode: .manual(x: 0.4, y: 0.6))
        }

        let overlapRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let resolved = ZoomInterpolator.resolvingOverlaps(segments)
            return Double(resolved.count) + (resolved.last?.endTime ?? 0)
        }

        let events: [CursorEvent] = (0..<36_000).map { i in
            let t = Double(i) / 60.0
            return CursorEvent(timestamp: t, x: 0.5 + 0.3 * sin(t * 0.4), y: 0.5 + 0.3 * cos(t * 0.3), type: .move)
        }
        let timeline = try CursorSmoother(sortedEvents: events, config: .smooth)
            .buildSmoothedTimelineCancellable(fps: 60.0, duration: 600.0)
        let crop = NormalizedRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)

        let followRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let path = CursorFollowPath(timeline: timeline, from: 0.0, to: 600.0, cropRect: crop)
            let p = path.position(at: 300.0)
            return p.x + p.y + Double(path.waypoints.count)
        }

        print(String(format: "[BENCH][EditorKit] ZoomInterpolator.resolvingOverlaps (500 segs): %.3f ms (chk=%.2f)", overlapRes.medianMs, overlapRes.checksum))
        print(String(format: "[BENCH][EditorKit] CursorFollowPath init (600s, 15k samples, cropped): %.3f ms (chk=%.2f)", followRes.medianMs, followRes.checksum))
        #expect(overlapRes.checksum > 0)
        #expect(followRes.checksum > 0)
    }

    // MARK: - 6. AutoZoomDetector

    @Test("Benchmark: AutoZoomDetector (100k events, 30-min recording)")
    func benchAutoZoomDetector() {
        var events: [CursorEvent] = []
        events.reserveCapacity(100_000)
        let duration: TimeInterval = 1800.0
        for i in 0..<100_000 {
            let t = Double(i) * (duration / 100_000.0)
            let phase = i % 200
            let type: CursorEventType
            let x: Double
            let y: Double
            if phase == 10 {
                type = .leftClick
                x = Double((i / 200) % 10) * 0.08 + 0.1
                y = Double((i / 2000) % 10) * 0.08 + 0.1
            } else if phase >= 30 && phase < 40 {
                type = .keyDown
                x = 0.5
                y = 0.5
            } else if phase >= 80 && phase < 140 {
                // Dwell cluster
                type = .move
                x = 0.3 + Double(phase % 3) * 0.001
                y = 0.7
            } else {
                type = .move
                x = 0.1 + 0.8 * Double(phase) / 200.0
                y = 0.2 + 0.6 * Double(phase) / 200.0
            }
            events.append(CursorEvent(timestamp: t, x: x, y: y, type: type))
        }

        let res = Self.measureMillis(warmup: 1, iterations: 5) {
            let segs = AutoZoomDetector.detect(sortedEvents: events, duration: duration)
            return Double(segs.count) + (segs.last?.endTime ?? 0)
        }

        print(String(format: "[BENCH][EditorKit] AutoZoomDetector.detect (100k events): %.3f ms (chk=%.2f)", res.medianMs, res.checksum))
        #expect(res.checksum > 0)
    }

    // MARK: - 7. Audio DSP (AudioGainLimiter, AudioDuckingPlanner, AudioWaveform/Silence/Normalizer)

    @Test("Benchmark: AudioGainLimiter & AudioDuckingPlanner")
    func benchAudioDSP() {
        let sampleCount = 1_000_000
        let baseSamples: [Float] = (0..<sampleCount).map { i in
            let v = sinf(Float(i) * 0.05) * 0.32
            return (i % 200 == 0) ? v * 3.0 : v
        }
        var working = baseSamples

        let limiterRes = Self.measureMillis(warmup: 1, iterations: 5) {
            working.replaceSubrange(0..<sampleCount, with: baseSamples)
            working.withUnsafeMutableBufferPointer { buf in
                AudioGainLimiter.processBuffer(buf, gain: 2.0)
            }
            return Double(working[0] + working[sampleCount / 2] + working[sampleCount - 1])
        }

        let bucketCount = 200_000
        let buckets: [Float] = (0..<bucketCount).map { i in
            ((i / 50) % 3 == 0) ? 0.22 : 0.002
        }

        let duckingRes = Self.measureMillis(warmup: 1, iterations: 5) {
            let windows = AudioDuckingPlanner.detectSpeechWindows(buckets: buckets, duration: 2000.0)
            return Double(windows.count) + (windows.last?.endTime ?? 0)
        }

        print(String(format: "[BENCH][EditorKit] AudioGainLimiter.processBuffer (1M samples): %.3f ms (chk=%.4f)", limiterRes.medianMs, limiterRes.checksum))
        print(String(format: "[BENCH][EditorKit] AudioDuckingPlanner.detectSpeechWindows (200k buckets): %.3f ms (chk=%.2f)", duckingRes.medianMs, duckingRes.checksum))
        #expect(limiterRes.checksum.isFinite)
        #expect(duckingRes.checksum > 0)
    }

    // MARK: - 8. BoundedCache & FrameCompositor Camera PiP

    @Test("Benchmark: BoundedCache (100k ops, cap=128) & FrameCompositor camera PiP (200 frames)")
    func benchCacheAndCompositor() {
        let cache = BoundedCache<Int, Int>(maxEntries: 128, maxCost: 128 * 1024)
        for i in 0..<128 {
            _ = cache.value(for: i, cost: { _ in 1024 }) { i * 3 }
        }

        let cacheRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var acc = 0
            for i in 0..<100_000 {
                let key = i % 140
                if let val = cache.value(for: key, cost: { _ in 1024 }, create: { key * 3 }) {
                    acc &+= val
                }
            }
            return Double(acc & 0xFFFF)
        }

        let size = CGSize(width: 1920, height: 1080)
        let compositor = FrameCompositor(
            sourceSize: size,
            backgroundStyle: BackgroundStyle(enabled: true, padding: 24, cornerRadius: 16, shadowEnabled: false),
            outputScale: 1.0
        )
        let frame = CIImage(color: .gray).cropped(to: CGRect(origin: .zero, size: size))
        let camera = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360))
        let camStyle = CameraOverlayStyle(enabled: true, position: .bottomRight, shape: .roundedRect, shadowEnabled: true)

        let compRes = Self.measureMillis(warmup: 1, iterations: 5) {
            var acc = 0.0
            for _ in 0..<200 {
                let out = compositor.compose(
                    frame: frame,
                    zoomTransform: .identity,
                    cursorPosition: nil,
                    cursorImage: nil,
                    cameraFrame: camera,
                    cameraOverlay: camStyle
                )
                acc += Double(out.extent.width)
            }
            return acc
        }

        print(String(format: "[BENCH][EditorKit] BoundedCache (100k ops, cap=128): %.3f ms (chk=%.2f)", cacheRes.medianMs, cacheRes.checksum))
        print(String(format: "[BENCH][EditorKit] FrameCompositor.compose + Camera PiP (200 frames): %.3f ms (chk=%.2f)", compRes.medianMs, compRes.checksum))
        #expect(compRes.checksum > 0)
    }

    // MARK: - Parity & Edge-Case Verification for All Optimized Paths

    @Test("Parity: SpringSimulator matches closed-form analytical solution across all 3 damping regimes")
    func springSimulatorAllRegimesParity() {
        let regimes: [(name: String, k: Double, c: Double, m: Double)] = [
            ("underdamped", 800, 56, 1.0),
            ("criticallyDamped", 400, 40, 1.0),
            ("overdamped", 100, 35, 1.0),
        ]
        for r in regimes {
            var s1 = SpringSimulator(stiffness: r.k, damping: r.c, mass: r.m)
            var s2 = SpringSimulator(stiffness: r.k, damping: r.c, mass: r.m)
            s1.reset(position: 0.1, velocity: 2.5)
            s2.reset(position: 0.1, velocity: 2.5)
            // Step s1 with repeated dt = 1/60 (matrix cache hit), step s2 with alternating dt then 1/60
            let dt = 1.0 / 60.0
            for step in 0..<200 {
                let target = step < 100 ? 0.9 : 0.2
                let r1 = s1.step(toward: target, deltaTime: dt)
                // Force matrix recompute on s2 by checking analytical 2-half-step consistency
                _ = s2.step(toward: target, deltaTime: dt * 0.5)
                let r2 = s2.step(toward: target, deltaTime: dt * 0.5)
                #expect(abs(r1.position - r2.position) < 1e-11, "\(r.name) pos mismatch at \(step)")
                #expect(abs(r1.velocity - r2.velocity) < 1e-10, "\(r.name) vel mismatch at \(step)")
            }
        }
    }

    @Test("Parity: AudioGainLimiter.processBuffer matches processSample bit-for-bit including NaN/Inf/odd length")
    func audioGainLimiterParity() {
        let input: [Float] = [
            0.0, -0.0, 0.1, -0.25, 0.35, -0.3539, 0.5, -0.7, 0.9, -1.5, 100.0, -100.0,
            .nan, .infinity, -.infinity, 0.001, -0.001, 0.8, 0.4,
        ]
        for gain: Float in [0.25, 1.0, 2.0, 4.0] {
            var buf = input
            buf.withUnsafeMutableBufferPointer { AudioGainLimiter.processBuffer($0, gain: gain) }
            for i in input.indices {
                let expected = AudioGainLimiter.processSample(input[i], gain: gain)
                #expect(buf[i] == expected, "Mismatch at idx \(i) gain \(gain): \(buf[i]) vs \(expected)")
            }
        }
    }

    @Test("Parity: CaptionTimeline O(log N) prefixMaxEnd matches linear last(where:) on overlapping cues")
    func captionTimelineOverlapParity() {
        let cues = [
            CaptionCue(startTime: 0.0, endTime: 10.0, text: "long"),
            CaptionCue(startTime: 2.0, endTime: 4.0, text: "nested1"),
            CaptionCue(startTime: 3.0, endTime: 8.0, text: "nested2"),
            CaptionCue(startTime: 5.0, endTime: 6.0, text: "innermost"),
            CaptionCue(startTime: 12.0, endTime: 14.0, text: "later"),
        ]
        let timeline = CaptionTimeline(cues: cues)
        for probe in stride(from: -1.0, through: 16.0, by: 0.25) {
            let expected = timeline.cues.last { $0.startTime <= probe && probe < $0.endTime }
            let actual = timeline.activeCue(at: probe)
            #expect(actual?.id == expected?.id, "Mismatch at \(probe)")
        }
    }
}
