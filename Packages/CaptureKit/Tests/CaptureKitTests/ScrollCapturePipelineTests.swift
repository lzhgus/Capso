import CoreGraphics
import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import CaptureKit

/// Runs frames of a synthetic page with a sticky header, a sticky footer and a
/// moving scrollbar thumb through the same detection, matching and stitching
/// steps as `ScrollCaptureController`, and compares against the real page.
@Suite("Scroll capture pipeline")
struct ScrollCapturePipelineTests {
    private let width = 400
    private let header = 60
    private let footer = 40
    private let viewport = 500
    private let scrollbar = 10
    private let page: [UInt8]
    private let pageHeight = 2400

    init() {
        var seed: UInt64 = 7
        func next() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33)
        }
        // Random coloured blocks so every part of the page is distinctive.
        var pixels = [UInt8](repeating: 255, count: width * pageHeight * 4)
        for _ in 0..<(pageHeight / 2) {
            let (x, y) = (next() % (width - scrollbar), next() % pageHeight)
            let (w, h) = (8 + next() % 90, 3 + next() % 16)
            let color = [UInt8(next() % 256), UInt8(next() % 256), UInt8(next() % 256)]
            for row in y..<min(y + h, pageHeight) {
                for col in x..<min(x + w, width - scrollbar) {
                    let i = (row * width + col) * 4
                    pixels[i] = color[0]; pixels[i + 1] = color[1]; pixels[i + 2] = color[2]
                }
            }
        }
        page = pixels
    }

    /// The window as it looks when the page is scrolled down by `scroll` rows.
    private func frame(scrolledTo scroll: Int) -> CGImage {
        let height = header + viewport + footer
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            for col in 0..<width {
                let i = (row * width + col) * 4
                let color: [UInt8]
                if row < header {
                    color = [30, 60, 200]
                } else if row >= header + viewport {
                    color = [200, 40, 40]
                } else if col >= width - scrollbar {
                    let thumbTop = header + scroll * viewport / pageHeight
                    color = (thumbTop..<thumbTop + 80).contains(row) ? [90, 90, 90] : [240, 240, 240]
                } else {
                    let p = ((scroll + row - header) * width + col) * 4
                    color = [page[p], page[p + 1], page[p + 2]]
                }
                pixels[i] = color[0]; pixels[i + 1] = color[1]; pixels[i + 2] = color[2]; pixels[i + 3] = 255
            }
        }
        return makeImage(pixels, height: height)
    }

    private func makeImage(_ pixels: [UInt8], height: Int) -> CGImage {
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func rgbRows(_ image: CGImage, columns: Int) -> [[UInt8]] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(
            data: &data, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (0..<image.height).map { row in
            (0..<columns).flatMap { col -> [UInt8] in
                let i = (row * image.width + col) * 4
                return [data[i], data[i + 1], data[i + 2]]
            }
        }
    }

    private func verticalOffset(
        from earlier: CGImage,
        to later: CGImage,
        ignoring fixed: ScrollCaptureController.FixedRegions
    ) -> Int? {
        guard let area = fixed.scrollingArea(in: earlier),
              let a = earlier.cropping(to: area),
              let b = later.cropping(to: area) else { return nil }
        return ScrollCaptureController.verticalOffset(croppedEarlier: a, croppedLater: b)
    }

    @Test("Sticky header and footer are found and ignored when matching")
    func detectsFixedRegions() throws {
        let regions = ScrollCaptureController.FixedRegions.detect(
            frame1: frame(scrolledTo: 0), frame2: frame(scrolledTo: 150)
        )
        #expect(regions.header == header)
        #expect(regions.footer == footer)

        let offset = verticalOffset(
            from: frame(scrolledTo: 0), to: frame(scrolledTo: 150), ignoring: regions
        )
        #expect(offset == 150)
    }

    @Test("Scrolling back up gives a negative offset")
    func upwardScrollIsNegative() {
        let regions = ScrollCaptureController.FixedRegions(header: header, footer: footer)
        let offset = verticalOffset(
            from: frame(scrolledTo: 400), to: frame(scrolledTo: 300), ignoring: regions
        )
        #expect(offset == -100)
    }

    @Test("Finishing delivers the previewed image once and cancelling always discards it", arguments: [true, false])
    func stopAfterProgress(discard: Bool) async {
        let first = frame(scrolledTo: 0)
        let second = frame(scrolledTo: 130)
        let config = ScrollCaptureConfig(
            captureRect: CGRect(x: 0, y: 0, width: first.width, height: first.height), displayID: 1
        )
        let frames = Mutex([first, second])
        let output = Mutex<[Int?]>([])
        let progressPreviews = Mutex<[CGImage?]>([])
        let controller = ScrollCaptureController(config: config) {
            frames.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let worker = controller.start { progress in
            progressPreviews.withLock { $0.append(progress.previewImage) }
            guard progress.frameCount == 2 else { return }
            controller.stop()
            if discard {
                controller.cancel()
                controller.stop()
            }
        } onComplete: { image in
            output.withLock { $0.append(image?.height) }
        }
        // Bound the wait even if a regression prevents the two test frames from matching.
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            worker.cancel()
        }
        await worker.value
        timeout.cancel()
        #expect(!worker.isCancelled)
        #expect(controller.currentPreviewImage != nil)
        let receivedPreviews = progressPreviews.withLock { $0 }
        #expect(receivedPreviews.count == 2)
        #expect(receivedPreviews.allSatisfy { $0 != nil })
        #expect(output.withLock { $0 } == (discard ? [] : [first.height + 130]))
    }

    @Test("Stitched page matches the real page, with header and footer once")
    func stitchedPageMatchesSource() throws {
        let positions = [0, 130, 260, 200, 390, 520, 700, 880, 1000]
        let stitcher = ScrollStitcher()
        var reference = frame(scrolledTo: positions[0])
        stitcher.setInitialFrame(reference)
        var regions: ScrollCaptureController.FixedRegions?
        var lastStitched = positions[0]

        for position in positions.dropFirst() {
            let shot = frame(scrolledTo: position)
            if regions == nil {
                regions = .detect(frame1: reference, frame2: shot)
                stitcher.setFooterHeight(regions!.footer)
            }
            guard let offset = verticalOffset(from: reference, to: shot, ignoring: regions!),
                  offset >= 3,
                  case .stitched = stitcher.stitch(newFrame: shot, detectedOffset: offset) else { continue }
            reference = shot
            lastStitched = position
        }

        #expect(lastStitched == positions.last)
        let result = try #require(stitcher.finish())
        let expectedBodyRows = lastStitched + viewport
        #expect(result.height == header + expectedBodyRows + footer)

        let rows = rgbRows(result, columns: width - scrollbar)
        let first = rgbRows(frame(scrolledTo: 0), columns: width - scrollbar)
        #expect(Array(rows[0..<header]) == Array(first[0..<header]))
        #expect(Array(rows[(rows.count - footer)...]) == Array(first[(first.count - footer)...]))

        let pageRows = (0..<expectedBodyRows).map { row in
            (0..<(width - scrollbar)).flatMap { col -> [UInt8] in
                let i = (row * width + col) * 4
                return [page[i], page[i + 1], page[i + 2]]
            }
        }
        #expect(Array(rows[header..<(header + expectedBodyRows)]) == pageRows)
    }

    @Test("A frame with no overlap is rejected instead of leaving a gap")
    func noOverlapIsRejected() {
        let stitcher = ScrollStitcher()
        stitcher.setInitialFrame(frame(scrolledTo: 0))
        stitcher.setFooterHeight(footer)
        let result = stitcher.stitch(newFrame: frame(scrolledTo: 900), detectedOffset: header + viewport)
        guard case .alignmentFailed = result else {
            Issue.record("expected alignmentFailed, got \(result)")
            return
        }
    }

    @Test("Pre-scroll local animation does not lock wrong fixed header or footer")
    func preScrollLocalAnimationDoesNotLockWrongFixedRegions() async throws {
        let frame0 = frame(scrolledTo: 0)
        let frameWithBlinkingCursor = frame(scrolledTo: 0, localAnimationAtRow: header + 200)
        let frameScroll1 = frame(scrolledTo: 130)
        let frameScroll2 = frame(scrolledTo: 260)

        let config = ScrollCaptureConfig(
            captureRect: CGRect(x: 0, y: 0, width: frame0.width, height: frame0.height),
            displayID: 1
        )
        let frames = Mutex([frame0, frameWithBlinkingCursor, frameScroll1, frameScroll2])
        let output = Mutex<CGImage?>(nil)
        let controller = ScrollCaptureController(config: config) {
            frames.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let worker = controller.start { progress in
            if progress.frameCount == 3 {
                controller.stop()
            }
        } onComplete: { image in
            output.withLock { $0 = image }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            worker.cancel()
        }
        await worker.value
        timeout.cancel()

        #expect(!worker.isCancelled)
        #expect(controller.lockedFixedRegionsForTesting == ScrollCaptureController.FixedRegions(header: header, footer: footer))
        let result = try #require(output.withLock { $0 })
        #expect(result.height == frame0.height + 260)

        let rows = rgbRows(result, columns: width - scrollbar)
        let firstRows = rgbRows(frame0, columns: width - scrollbar)
        #expect(Array(rows[0..<header]) == Array(firstRows[0..<header]))
        #expect(Array(rows[(rows.count - footer)...]) == Array(firstRows[(firstRows.count - footer)...]))
    }

    private func frame(scrolledTo scroll: Int, localAnimationAtRow animationRow: Int) -> CGImage {
        let height = header + viewport + footer
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            for col in 0..<width {
                let i = (row * width + col) * 4
                let color: [UInt8]
                if (animationRow..<(animationRow + 16)).contains(row), (120..<140).contains(col) {
                    color = [10, 220, 10]
                } else if row < header {
                    color = [30, 60, 200]
                } else if row >= header + viewport {
                    color = [200, 40, 40]
                } else if col >= width - scrollbar {
                    let thumbTop = header + scroll * viewport / pageHeight
                    color = (thumbTop..<thumbTop + 80).contains(row) ? [90, 90, 90] : [240, 240, 240]
                } else {
                    let p = ((scroll + row - header) * width + col) * 4
                    color = [page[p], page[p + 1], page[p + 2]]
                }
                pixels[i] = color[0]; pixels[i + 1] = color[1]; pixels[i + 2] = color[2]; pixels[i + 3] = 255
            }
        }
        return makeImage(pixels, height: height)
    }

    private func pixelBufferFrame(scrolledTo scroll: Int, localAnimationAtRow animationRow: Int? = nil) throws -> CVPixelBuffer {
        let height = header + viewport + footer
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pb
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0..<height {
            let rowPtr = base.advanced(by: row * bpr)
            for col in 0..<width {
                let color: (UInt8, UInt8, UInt8)
                if let animRow = animationRow, (animRow..<(animRow + 16)).contains(row), (120..<140).contains(col) {
                    color = (10, 220, 10)
                } else if row < header {
                    color = (30, 60, 200)
                } else if row >= header + viewport {
                    color = (200, 40, 40)
                } else if col >= width - scrollbar {
                    let thumbTop = header + scroll * viewport / pageHeight
                    color = (thumbTop..<thumbTop + 80).contains(row) ? (90, 90, 90) : (240, 240, 240)
                } else {
                    let p = ((scroll + row - header) * width + col) * 4
                    color = (page[p], page[p + 1], page[p + 2])
                }
                let px = rowPtr.advanced(by: col * 4)
                px[0] = color.2 // B
                px[1] = color.1 // G
                px[2] = color.0 // R
                px[3] = 255     // A
            }
        }
        return buffer
    }

    private final class MockPixelBufferStream: ScrollCaptureController.PixelBufferStreamSource, @unchecked Sendable {
        let mailbox = ScrollCaptureController.StreamFrameMailbox()
        let stopped = Mutex(false)
        private let scriptedEvents: Mutex<[ScrollCaptureController.StreamEvent]>

        init(scriptedEvents: [ScrollCaptureController.StreamEvent] = []) {
            self.scriptedEvents = Mutex(scriptedEvents)
        }

        func nextEvent() async -> ScrollCaptureController.StreamEvent {
            if let next = scriptedEvents.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
                return next
            }
            return await mailbox.nextEvent()
        }

        func stop() async {
            stopped.withLock { $0 = true }
            mailbox.signalStop()
        }
    }

    @Test("Zero-copy raw BGRA ScrollStitcher and HeaderDetector match real page pixels")
    func pixelBufferDirectMatchAndStitch() throws {
        let positions = [0, 130, 260, 390, 520, 700]
        let pb0 = try pixelBufferFrame(scrolledTo: positions[0])
        let pb1 = try pixelBufferFrame(scrolledTo: positions[1])

        let detected = HeaderDetector.detectFixedRegions(frame1: pb0, frame2: pb1)
        #expect(detected.header == header)
        #expect(detected.footer == footer)

        let stitcher = ScrollStitcher()
        CVPixelBufferLockBaseAddress(pb0, .readOnly)
        stitcher.setInitialRawBGRA(
            baseAddress: try #require(CVPixelBufferGetBaseAddress(pb0)),
            width: CVPixelBufferGetWidth(pb0),
            height: CVPixelBufferGetHeight(pb0),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb0)
        )
        CVPixelBufferUnlockBaseAddress(pb0, .readOnly)
        stitcher.setFooterHeight(footer)

        var lastPos = positions[0]
        for pos in positions.dropFirst() {
            let nextPB = try pixelBufferFrame(scrolledTo: pos)
            let offset = pos - lastPos
            CVPixelBufferLockBaseAddress(nextPB, .readOnly)
            let stitched = stitcher.stitchRawBGRA(
                baseAddress: try #require(CVPixelBufferGetBaseAddress(nextPB)),
                width: CVPixelBufferGetWidth(nextPB),
                height: CVPixelBufferGetHeight(nextPB),
                bytesPerRow: CVPixelBufferGetBytesPerRow(nextPB),
                detectedOffset: offset
            )
            CVPixelBufferUnlockBaseAddress(nextPB, .readOnly)
            guard case .stitched = stitched else { continue }
            lastPos = pos
        }

        #expect(lastPos == positions.last)
        #expect(stitcher.previewImage != nil)
        let result = try #require(stitcher.finish())
        let expectedBodyRows = lastPos + viewport
        #expect(result.height == header + expectedBodyRows + footer)

        let rows = rgbRows(result, columns: width - scrollbar)
        let first = rgbRows(frame(scrolledTo: 0), columns: width - scrollbar)
        #expect(Array(rows[0..<header]) == Array(first[0..<header]))
        #expect(Array(rows[(rows.count - footer)...]) == Array(first[(first.count - footer)...]))

        let pageRows = (0..<expectedBodyRows).map { row in
            (0..<(width - scrollbar)).flatMap { col -> [UInt8] in
                let i = (row * width + col) * 4
                return [page[i], page[i + 1], page[i + 2]]
            }
        }
        #expect(Array(rows[header..<(header + expectedBodyRows)]) == pageRows)
    }

    @Test("Live streaming CVPixelBuffer pipeline stitches accurately and ignores identical and animated frames")
    func streamingPipelineEndToEnd() async throws {
        let pb0 = try pixelBufferFrame(scrolledTo: 0)
        let pbStaticDup = try pixelBufferFrame(scrolledTo: 0)
        let pbAnim = try pixelBufferFrame(scrolledTo: 0, localAnimationAtRow: header + 200)
        let pb1 = try pixelBufferFrame(scrolledTo: 130)
        let pb2 = try pixelBufferFrame(scrolledTo: 260)
        let pbUp = try pixelBufferFrame(scrolledTo: 180)
        let pb3 = try pixelBufferFrame(scrolledTo: 390)

        let stream = MockPixelBufferStream(scriptedEvents: [
            .frame(pb0), .frame(pbStaticDup), .frame(pbAnim),
            .frame(pb1), .frame(pb2), .frame(pbUp), .frame(pb3),
        ])
        let config = ScrollCaptureConfig(
            captureRect: CGRect(x: 0, y: 0, width: width, height: header + viewport + footer),
            displayID: 1
        )
        let output = Mutex<CGImage?>(nil)
        let progressCount = Mutex(0)
        let controller = ScrollCaptureController(
            config: config,
            pixelBufferStreamProvider: { stream },
            fallbackFrameProvider: nil
        )

        let worker = controller.start { progress in
            let c = progressCount.withLock { count -> Int in
                count += 1
                return count
            }
            if c == 4 {
                controller.stop()
            }
        } onComplete: { image in
            output.withLock { $0 = image }
        }

        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            worker.cancel()
        }
        await worker.value
        timeout.cancel()

        #expect(!worker.isCancelled)
        #expect(stream.stopped.withLock { $0 })
        #expect(!controller.didFallbackToPollingForTesting)
        #expect(controller.lockedFixedRegionsForTesting == ScrollCaptureController.FixedRegions(header: header, footer: footer))

        let result = try #require(output.withLock { $0 })
        #expect(result.height == header + viewport + footer + 390)

        let rows = rgbRows(result, columns: width - scrollbar)
        let first = rgbRows(frame(scrolledTo: 0), columns: width - scrollbar)
        #expect(Array(rows[0..<header]) == Array(first[0..<header]))
        #expect(Array(rows[(rows.count - footer)...]) == Array(first[(first.count - footer)...]))
    }

    @Test("StreamFrameMailbox coalesces bursts with drop-while-busy backpressure and delivers latest frame")
    func mailboxLatestFrameCoalescing() async throws {
        let mailbox = ScrollCaptureController.StreamFrameMailbox()
        let pb0 = try pixelBufferFrame(scrolledTo: 0)
        let pb1 = try pixelBufferFrame(scrolledTo: 130)
        let pb2 = try pixelBufferFrame(scrolledTo: 260)
        let pb3 = try pixelBufferFrame(scrolledTo: 390)

        // Deliver 4 frames while consumer is busy -> first 3 are coalesced/dropped, latest kept.
        mailbox.deliver(pb0)
        mailbox.deliver(pb1)
        mailbox.deliver(pb2)
        mailbox.deliver(pb3)
        #expect(mailbox.droppedFrameCount == 3)

        let event = await mailbox.nextEvent()
        guard case .frame(let delivered) = event else {
            Issue.record("Expected coalesced .frame event")
            return
        }
        // Delivered frame must be pb3.
        #expect(delivered === pb3)

        mailbox.signalStop()
        let stopEvent = await mailbox.nextEvent()
        guard case .stopped = stopEvent else {
            Issue.record("Expected .stopped after signalStop")
            return
        }

        // Clean stream termination (hadError == false) drains the last buffered frame before reporting end.
        let cleanMailbox = ScrollCaptureController.StreamFrameMailbox()
        cleanMailbox.deliver(pb2)
        cleanMailbox.markStreamEnded(hadError: false)
        guard case .frame(let drained) = await cleanMailbox.nextEvent() else {
            Issue.record("Expected buffered frame to drain before clean streamEnded")
            return
        }
        #expect(drained === pb2)
        guard case .streamEnded(hadError: false) = await cleanMailbox.nextEvent() else {
            Issue.record("Expected .streamEnded(hadError: false) after draining last frame")
            return
        }
    }

    @Test("Stream start failure and mid-session stream error gracefully fall back to polling")
    func streamFailureFallsBackToPolling() async throws {
        // Case 1: stream fails to start -> immediate polling fallback
        let cg0 = frame(scrolledTo: 0)
        let cg1 = frame(scrolledTo: 130)
        let config = ScrollCaptureConfig(
            captureRect: CGRect(x: 0, y: 0, width: cg0.width, height: cg0.height),
            displayID: 1
        )
        let pollFrames1 = Mutex([cg0, cg1])
        let out1 = Mutex<CGImage?>(nil)
        let controller1 = ScrollCaptureController(
            config: config,
            pixelBufferStreamProvider: { nil },
            fallbackFrameProvider: { pollFrames1.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
        )
        let worker1 = controller1.start { progress in
            if progress.frameCount == 2 { controller1.stop() }
        } onComplete: { img in
            out1.withLock { $0 = img }
        }
        let timeout1 = Task { try await Task.sleep(for: .seconds(5)); worker1.cancel() }
        await worker1.value
        timeout1.cancel()
        #expect(!worker1.isCancelled)
        #expect(controller1.didFallbackToPollingForTesting)
        #expect(out1.withLock { $0 }?.height == cg0.height + 130)

        // Case 2: stream delivers frame 0 + frame 1 (offset +130), then errors -> polling stitches frame 2 (+130)
        let pb0 = try pixelBufferFrame(scrolledTo: 0)
        let pb1 = try pixelBufferFrame(scrolledTo: 130)
        let cg2 = frame(scrolledTo: 260)
        let stream2 = MockPixelBufferStream(scriptedEvents: [
            .frame(pb0), .frame(pb1), .streamEnded(hadError: true),
        ])
        let pollFrames2 = Mutex([cg2])
        let out2 = Mutex<CGImage?>(nil)
        let controller2 = ScrollCaptureController(
            config: config,
            pixelBufferStreamProvider: { stream2 },
            fallbackFrameProvider: { pollFrames2.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
        )
        let worker2 = controller2.start { progress in
            if progress.frameCount == 3 { controller2.stop() }
        } onComplete: { img in
            out2.withLock { $0 = img }
        }

        let timeout2 = Task { try await Task.sleep(for: .seconds(5)); worker2.cancel() }
        await worker2.value
        timeout2.cancel()
        #expect(!worker2.isCancelled)
        #expect(controller2.didFallbackToPollingForTesting)
        #expect(controller2.activeTransport == .polling)
        #expect(out2.withLock { $0 }?.height == cg0.height + 260)

        // Case 3: clean stream end before any frame arrives -> falls back to polling
        let stream3 = MockPixelBufferStream()
        let pollFrames3 = Mutex([cg0, cg1])
        let out3 = Mutex<CGImage?>(nil)
        let controller3 = ScrollCaptureController(
            config: config,
            pixelBufferStreamProvider: { stream3 },
            fallbackFrameProvider: { pollFrames3.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
        )
        let worker3 = controller3.start { progress in
            if progress.frameCount == 2 { controller3.stop() }
        } onComplete: { img in
            out3.withLock { $0 = img }
        }
        stream3.mailbox.markStreamEnded(hadError: false)
        let timeout3 = Task { try await Task.sleep(for: .seconds(5)); worker3.cancel() }
        await worker3.value
        timeout3.cancel()
        #expect(!worker3.isCancelled)
        #expect(controller3.didFallbackToPollingForTesting)
        #expect(out3.withLock { $0 }?.height == cg0.height + 130)
    }

    @Test("Default ScrollCaptureController prefers live SCStream while mock frameProvider uses polling, and live stream throttles preview snapshots")
    func liveStreamDefaultAndPreviewThrottling() async throws {
        let config = ScrollCaptureConfig(
            captureRect: CGRect(x: 0, y: 0, width: width, height: header + viewport + footer),
            displayID: 1
        )
        let defaultController = ScrollCaptureController(config: config)
        #expect(defaultController.prefersLiveStream == true)

        let pollingController = ScrollCaptureController(config: config, frameProvider: { nil })
        #expect(pollingController.prefersLiveStream == false)

        // Pre-build frames and deliver each next frame deterministically from onProgress
        // (zero sleep flakiness, zero mailbox drop under Debug load).
        final class FrameQueue: @unchecked Sendable {
            var remaining: [CVPixelBuffer]
            init(_ frames: [CVPixelBuffer]) { self.remaining = frames }
            func pop() -> CVPixelBuffer? { remaining.isEmpty ? nil : remaining.removeFirst() }
        }
        let pb0 = try pixelBufferFrame(scrolledTo: 0)
        let queue = FrameQueue([
            try pixelBufferFrame(scrolledTo: 100),
            try pixelBufferFrame(scrolledTo: 200),
            try pixelBufferFrame(scrolledTo: 300),
        ])

        let stream = MockPixelBufferStream()
        let previews = Mutex<[Bool]>([])
        let heights = Mutex<[Int]>([])
        let transportObserved = Mutex<ScrollCaptureController.CaptureTransport?>(nil)
        let controller = ScrollCaptureController(
            config: config,
            pixelBufferStreamProvider: { stream },
            fallbackFrameProvider: nil,
            livePreviewMinInterval: .seconds(10)
        )
        #expect(controller.prefersLiveStream == true)

        let worker = controller.start { progress in
            transportObserved.withLock { $0 = controller.activeTransport }
            previews.withLock { $0.append(progress.previewImage != nil) }
            heights.withLock { $0.append(progress.currentHeight) }
            if let next = queue.pop() {
                stream.mailbox.deliver(next)
            } else {
                controller.stop()
            }
        } onComplete: { _ in }

        stream.mailbox.deliver(pb0)

        let timeout = Task { try await Task.sleep(for: .seconds(5)); worker.cancel() }
        await worker.value
        timeout.cancel()

        #expect(!worker.isCancelled)
        #expect(transportObserved.withLock { $0 } == .liveStream)
        let recordedPreviews = previews.withLock { $0 }
        let recordedHeights = heights.withLock { $0 }
        #expect(recordedPreviews == [true, false, false, false])
        #expect(recordedHeights.count == 4)
        #expect(recordedHeights.last == header + viewport + footer + 300)
    }

    @Test("Throttled live scroll burst emits a trailing preview snapshot once scrolling pauses")
    func trailingPreviewFlushesAfterFastBurstStops() async throws {
        let config = ScrollCaptureConfig(
            captureRect: CGRect(x: 0, y: 0, width: width, height: header + viewport + footer),
            displayID: 1
        )
        final class BurstQueue: @unchecked Sendable {
            var remaining: [CVPixelBuffer]
            init(_ frames: [CVPixelBuffer]) { self.remaining = frames }
            func pop() -> CVPixelBuffer? { remaining.isEmpty ? nil : remaining.removeFirst() }
        }
        let pb0 = try pixelBufferFrame(scrolledTo: 0)
        let queue = BurstQueue([
            try pixelBufferFrame(scrolledTo: 120),
            try pixelBufferFrame(scrolledTo: 240),
        ])
        let stream = MockPixelBufferStream()
        let events = Mutex<[(height: Int, frameCount: Int, hasPreview: Bool)]>([])
        let controller = ScrollCaptureController(
            config: config,
            pixelBufferStreamProvider: { stream },
            fallbackFrameProvider: nil,
            livePreviewMinInterval: .milliseconds(40)
        )

        let worker = controller.start { progress in
            events.withLock {
                $0.append((progress.currentHeight, progress.frameCount, progress.previewImage != nil))
            }
            if let next = queue.pop() {
                stream.mailbox.deliver(next)
            } else if progress.frameCount == 3 && progress.previewImage != nil {
                // Trailing preview snapshot arrived after the burst paused!
                controller.stop()
            }
        } onComplete: { _ in }

        stream.mailbox.deliver(pb0)

        let timeout = Task { try await Task.sleep(for: .seconds(5)); worker.cancel() }
        await worker.value
        timeout.cancel()

        #expect(!worker.isCancelled)
        let recorded = events.withLock { $0 }
        // Must receive initial preview (frame 1), reach frame 3 at height +240, and finish with a non-nil preview at frame 3.
        #expect(recorded.first?.hasPreview == true)
        #expect(recorded.last?.frameCount == 3)
        #expect(recorded.last?.height == header + viewport + footer + 240)
        #expect(recorded.last?.hasPreview == true)
    }
}
