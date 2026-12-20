import AppKit
import AVFoundation
import CaptureKit
import CoreMedia
import Testing

@Suite("SubtitleSession")
@MainActor
struct SubtitleSessionTests {
    @Test("Resuming after editing does not undo the edit or repeat the current subtitle")
    func testResumingAfterEditingDoesNotUndoTheEditOrRepeatTheCurrentSubtitle() async throws {
        let frames = [makeFrame(0.2), makeFrame(0.4), makeFrame(0.6), makeFrame(0), makeFrame(0.6), makeFrame(1)]
        let source = SubtitleSource(duration: 5.0 / 3, frameInterval: 1 / 30) { time in
            frames[Int((time * 3).rounded())]
        }
        func cue(_ strip: CGImage) -> String {
            let value = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
            return value == 0 ? "" : String(Int((value * 10).rounded()))
        }
        for (manual, deleteLast) in [(true, true), (true, false), (false, true), (false, false)] {
            let session = try await SubtitleSession(source: source)
            if manual {
                try await session.seek(to: 1.0 / 3)
                try await session.append()
                try await session.seek(to: 2.0 / 3)
                try await session.append()
            } else {
                let firstPass = Task {
                    try await session.scan { strip in
                        let text = cue(strip)
                        if text.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
                        return text
                    }
                }
                do {
                    try await firstPass.value
                    Issue.record("Expected to pause during the blank interval")
                } catch is CancellationError {}
            }
            #expect(session.stack.strips.count == 2)
            let last = try #require(session.stack.strips.last)
            if deleteLast { session.stack.remove(id: last.id) }
            else { session.stack.move(id: last.id, by: -1) }
            let edited = session.stack.strips.map(\.id)
            // Switch from manual while paused or after playback has advanced into the gap.
            let playhead: TimeInterval? = manual && !deleteLast ? 1 : nil
            try await session.scan(startingAt: playhead) { cue($0) }
            #expect(session.stack.strips.dropLast().map(\.id) == edited)
            #expect(cue(try #require(session.stack.strips.last).image) == "10")
        }
    }

    @Test("Consecutive frame steps keep moving at 24fps")
    func testConsecutiveFrameStepsKeepMovingAt24FPS() throws {
        let image = makeFrame(0)
        let source = SubtitleSource(duration: 1, frameInterval: 1 / 24) { _ in image }
        var time: TimeInterval = 0
        for _ in 0..<12 {
            time = try #require(source.steppedTime(from: time, by: 1))
        }
        #expect(abs(time - 0.5) <= 0.0001)
    }

    @Test("Screen selection matches the frozen Retina pixels and live capture rect")
    func testScreenSelectionMatchesTheFrozenRetinaPixelsAndLiveCaptureRect() throws {
        let screen = makeFrame(1, filling: CGRect(x: 20, y: 10, width: 80, height: 40))
        let selection = try SubtitleScreenSelection(
            rect: CGRect(x: 10, y: 5, width: 40, height: 20),
            screenSize: CGSize(width: 80, height: 50), frozenImage: screen
        )
        #expect(selection.captureRect == CGRect(x: 10, y: 25, width: 40, height: 20))
        let first = try #require(selection.firstFrame)
        #expect(first.width == 80)
        #expect(first.height == 40)
        let pixels = NSBitmapImageRep(cgImage: first)
        #expect(pixels.colorAt(x: 0, y: 0)?.redComponent == 1)
        #expect(pixels.colorAt(x: 79, y: 39)?.redComponent == 1)
    }

    @Test("Fractional selection uses the same pixel boundaries for frozen and live frames")
    func testFractionalSelectionUsesTheSamePixelBoundariesForFrozenAndLiveFrames() throws {
        let selection = try SubtitleScreenSelection(
            rect: CGRect(x: 10.25, y: 5.25, width: 40, height: 22.5),
            screenSize: CGSize(width: 80, height: 50), frozenImage: makeFrame(1)
        )
        let first = try #require(selection.firstFrame)
        #expect(first.width == 81)
        #expect(first.height == 46)
        #expect(selection.captureRect == CGRect(x: 10, y: 22, width: 40.5, height: 23))
    }

    @Test("New first frame seeds automatic scan at current video position")
    func testNewFirstFrameSeedsAutomaticScanAtCurrentVideoPosition() async throws {
        let old = makeFrame(0)
        let new = makeFrame(1)
        let source = SubtitleSource(duration: 1, frameInterval: 1 / 30) { $0 < 0.5 ? old : new }
        let session = try await SubtitleSession(source: source)
        try await session.seek(to: 0.5)
        try await session.replaceFirstFrame()
        try await session.scan { image in
            NSBitmapImageRep(cgImage: image).colorAt(x: 0, y: 0)!.redComponent == 1 ? "新首帧" : "原首帧"
        }
        #expect(session.stack.strips.isEmpty)
        #expect(NSBitmapImageRep(cgImage: session.stack.firstFrame).colorAt(x: 0, y: 0)?.redComponent == 1)
    }

    @Test("Paused live recognition cannot append late results")
    func testPausedLiveRecognitionCannotAppendLateResults() async throws {
        let first = makeFrame(0)
        let second = makeFrame(1)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in second }
        let session = try await SubtitleSession(source: source, firstFrame: first)
        let scan = Task {
            try await session.scan { image in
                let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 0, y: 0)!
                if pixel.redComponent == 0 { return "第一句" }
                withUnsafeCurrentTask { $0?.cancel() }
                return "取消后才识别完的台词"
            }
        }
        do {
            try await scan.value
            Issue.record("The paused scan should stop")
        } catch is CancellationError {}
        #expect(session.stack.strips.isEmpty)
        try await session.append()
        #expect(session.stack.strips.count == 1)
    }

    @Test("Automatic scan keeps only new bands and includes the last partial interval")
    func testAutomaticScanKeepsOnlyNewBandsAndIncludesTheLastPartialInterval() async throws {
        let frames = [makeFrame(0), makeFrame(0.25), makeFrame(0.5), makeFrame(1)]
        let source = SubtitleSource(duration: 1.1, frameInterval: 1 / 30) { time in
            frames[time < 0.4 ? 0 : time < 0.8 ? 1 : time < 1.08 ? 2 : 3]
        }
        let session = try await SubtitleSession(source: source)
        try await session.scan { strip in
            #expect(strip.height == 20)
            let color = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
            if color < 0.1 { return "首句" }
            if color < 0.4 { return "第二句" }
            if color < 0.8 { return "" }
            return "最后一句"
        }
        #expect(session.stack.strips.count == 2)
        #expect(session.stack.height == 140)
        #expect(session.position == 1.1)
    }

    @Test("Live append reads fresh pixels but keeps original selection as first frame")
    func testLiveAppendReadsFreshPixelsButKeepsOriginalSelectionAsFirstFrame() async throws {
        let first = makeFrame(0)
        let live = makeFrame(1)
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in live }
        let session = try await SubtitleSession(source: source, firstFrame: first)
        try await session.append()
        let result = NSBitmapImageRep(cgImage: try session.stack.render())
        #expect(result.pixelsHigh == 120)
        #expect(result.colorAt(x: 50, y: 99)?.redComponent == 0)
        #expect(result.colorAt(x: 50, y: 100)?.redComponent == 1)
    }

    @Test("Video scan reaches the end even when samples share a frame", arguments: [Int32(1), 3, 10])
    func testVideoFileScanBatchesDecoding(fps: Int32) async throws {
        let url = try makeTwoToneVideo(fps: fps)
        defer { try? FileManager.default.removeItem(at: url) }

        let source = try await SubtitleSource.video(url: url)
        let session = try await SubtitleSession(source: source)
        try await session.scan { strip in
            let brightness = NSBitmapImageRep(cgImage: strip).colorAt(x: 20, y: 5)!.redComponent
            return brightness > 0.5 ? "second-line" : "first-line"
        }

        #expect(session.position == source.duration)
        #expect(session.stack.strips.count == 1)
        #expect(session.stack.height == session.stack.firstFrame.height + session.band.rows.count)
    }

    @Test("SubtitleFrameGate skips identical frames ignoring row padding and forces periodic rechecks")
    func testSubtitleFrameGateSkipsIdenticalAndPeriodicallyRechecks() throws {
        var gate = SubtitleFrameGate(forceRecheckInterval: 3)
        let band1 = makePaddedImage(width: 17, height: 8, paddingBytesPerRow: 12, shade: 120, paddingByte: 0xAA)
        let band2 = makePaddedImage(width: 17, height: 8, paddingBytesPerRow: 28, shade: 120, paddingByte: 0x55)
        let bandChanged = makePaddedImage(width: 17, height: 8, paddingBytesPerRow: 12, shade: 120, paddingByte: 0xAA, alteredPixelX: 9)

        let first = gate.shouldRecognize(band1)
        #expect(first)
        // Different trailing padding bytes and bytesPerRow, identical visible pixels -> skipped.
        let second = gate.shouldRecognize(band2)
        #expect(!second)
        let third = gate.shouldRecognize(band1)
        #expect(!third)
        // 3rd consecutive identical frame triggers periodic forced recheck.
        let recheck = gate.shouldRecognize(band2)
        #expect(recheck)
        // After recheck, counter resets so next identical frame is skipped again.
        let afterRecheck = gate.shouldRecognize(band1)
        #expect(!afterRecheck)
        // Single-pixel change triggers OCR immediately.
        let changed = gate.shouldRecognize(bandChanged)
        #expect(changed)
        // Reset forces next frame to run OCR even if identical.
        gate.reset()
        let afterReset = gate.shouldRecognize(bandChanged)
        #expect(afterReset)
    }

    @Test("Automatic scan skips OCR on static frames while still advancing position and resetting on seek")
    func testAutomaticScanSkipsStaticFramesAndResetsOnSeek() async throws {
        let staticFrame = makeFrame(0.3)
        let source = SubtitleSource(duration: 2.0, frameInterval: 1 / 30) { _ in staticFrame }
        let session = try await SubtitleSession(source: source)

        var recognizeCalls = 0
        // 7 samples (t = 0, 1/3, 2/3, 1, 4/3, 5/3, 2.0) + 1 initial baseline = 8 opportunities.
        // With forceRecheckInterval = 4: baseline (1) + 4th identical sample (1) = 2 total OCR calls.
        try await session.scan(frameGateForceRecheckInterval: 4) { _ in
            recognizeCalls += 1
            return "Static Line"
        }

        #expect(session.position == 2.0)
        #expect(session.stack.strips.isEmpty)
        #expect(recognizeCalls == 2)

        // Seeking resets both lastCue and frame gate baseline.
        try await session.seek(to: 0)
        var afterSeekCalls = 0
        try await session.scan(frameGateForceRecheckInterval: 10) { _ in
            afterSeekCalls += 1
            return "Static Line"
        }
        #expect(session.position == 2.0)
        #expect(afterSeekCalls == 1)
    }

    @Test("SubtitleFrameGate two-phase evaluation never advances baseline until commit")
    func testSubtitleFrameGateTwoPhaseDoesNotAdvanceUntilCommit() throws {
        var gate = SubtitleFrameGate(forceRecheckInterval: 2)
        let bandA = makePaddedImage(width: 17, height: 8, paddingBytesPerRow: 12, shade: 40, paddingByte: 0xAA)
        let bandB = makePaddedImage(width: 17, height: 8, paddingBytesPerRow: 12, shade: 180, paddingByte: 0x55)

        gate.seed(with: bandA)

        // Evaluating bandB without committing must keep baseline on bandA.
        let evalB1 = gate.evaluate(bandB)
        #expect(evalB1.shouldRecognize)
        let evalB2 = gate.evaluate(bandB)
        #expect(evalB2.shouldRecognize, "Uncommitted evaluation must not suppress subsequent identical frames of B")

        // bandA still matches the uncommitted baseline (1st identical -> skip).
        let evalA1 = gate.evaluate(bandA)
        #expect(!evalA1.shouldRecognize)
        // 2nd identical hits forced recheck without committing yet.
        let evalA2 = gate.evaluate(bandA)
        #expect(evalA2.shouldRecognize)
        // If forced recheck is cancelled before commit, next identical frame still triggers recheck.
        let evalA3 = gate.evaluate(bandA)
        #expect(evalA3.shouldRecognize)
        gate.commit(evalA3)
        // Once committed, recheck counter resets so next identical frame skips.
        #expect(!gate.evaluate(bandA).shouldRecognize)

        // Committing evalB2 advances baseline to bandB.
        gate.commit(evalB2)
        #expect(!gate.evaluate(bandB).shouldRecognize)
        #expect(gate.evaluate(bandA).shouldRecognize)
    }

    @Test("Cancelling automatic scan before commit does not skip a short subtitle on restart")
    func testCancelledScanBeforeCommitDoesNotSkipShortSubtitleOnRestart() async throws {
        let frameA = makeFrame(0.2)
        let frameB = makeFrame(0.8)
        var step = 0
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in
            step += 1
            return frameB
        }
        let session = try await SubtitleSession(source: source, firstFrame: frameA)

        // First scan cancels inside recognize(B) before compact strip/append can commit.
        var firstScanOCRCalls = 0
        let cancelledScan = Task {
            try await session.scan(frameGateForceRecheckInterval: 10) { strip in
                firstScanOCRCalls += 1
                let shade = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
                if shade < 0.5 { return "Line A" }
                withUnsafeCurrentTask { $0?.cancel() }
                return "Line B"
            }
        }
        do {
            try await cancelledScan.value
            Issue.record("Expected first scan to cancel before committing Line B")
        } catch is CancellationError {}
        #expect(firstScanOCRCalls == 2)
        #expect(session.stack.strips.isEmpty)

        // Immediately restarting on the same band while B is still on screen must
        // recognize and append B exactly once instead of skipping it.
        let resumedScan = Task {
            try await session.scan(frameGateForceRecheckInterval: 10) { strip in
                let shade = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
                return shade < 0.5 ? "Line A" : "Line B"
            }
        }
        for _ in 0..<40 where session.stack.strips.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        resumedScan.cancel()
        _ = try? await resumedScan.value

        #expect(session.stack.strips.count == 1)
    }

    @Test("Live scan exits promptly when subtitle band changes instead of looping forever")
    func testLiveScanExitsWhenBandChanges() async throws {
        let frameA = makeFrame(0.2)
        let frameB = makeFrame(0.8)
        var frameFetches = 0
        let source = SubtitleSource(duration: nil, frameInterval: 0) { _ in
            frameFetches += 1
            return frameB
        }
        let session = try await SubtitleSession(source: source, firstFrame: frameA)
        let originalBand = session.band
        let shiftedBand = originalBand.dragged(from: 90, to: 60, previewHeight: 100)
        #expect(shiftedBand != originalBand)

        let scanTask = Task {
            try await session.scan(frameGateForceRecheckInterval: 10) { strip in
                let shade = NSBitmapImageRep(cgImage: strip).colorAt(x: 0, y: 0)!.redComponent
                if shade > 0.5 {
                    session.band = shiftedBand
                }
                return shade < 0.5 ? "Line A" : "Line B"
            }
        }

        // Wait bounded time; a zombie loop would never finish on its own.
        let exited = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = try? await scanTask.value
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        scanTask.cancel()
        #expect(exited, "Live scan must terminate when session.band changes")
        #expect(session.stack.strips.isEmpty, "Frame processed under superseded band must not append")
        let fetchesAtExit = frameFetches
        try await Task.sleep(for: .milliseconds(50))
        #expect(frameFetches == fetchesAtExit)
    }

    private func makePaddedImage(
        width: Int,
        height: Int,
        paddingBytesPerRow: Int,
        shade: UInt8,
        paddingByte: UInt8,
        alteredPixelX: Int? = nil
    ) -> CGImage {
        let rowBytes = width * 4
        let bytesPerRow = rowBytes + paddingBytesPerRow
        var data = [UInt8](repeating: paddingByte, count: bytesPerRow * height)
        for row in 0..<height {
            for col in 0..<width {
                let offset = row * bytesPerRow + col * 4
                let value: UInt8 = (row == height / 2 && col == alteredPixelX) ? shade &+ 1 : shade
                data[offset] = value
                data[offset + 1] = value
                data[offset + 2] = value
                data[offset + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(data) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func makeTwoToneVideo(fps: Int32) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("subtitle-scan-\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: url)

        let width = 80
        let height = 60
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        for i in 0..<10 {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            let buffer = pb!
            CVPixelBufferLockBaseAddress(buffer, [])
            let fill: Int32 = i < 5 ? 0 : 255
            memset(CVPixelBufferGetBaseAddress(buffer)!, fill, CVPixelBufferGetBytesPerRow(buffer) * height)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps))
        }
        input.markAsFinished()
        let group = DispatchGroup()
        group.enter()
        writer.finishWriting { group.leave() }
        group.wait()
        return url
    }

    private func makeFrame(
        _ shade: CGFloat, filling rect: CGRect = CGRect(x: 0, y: 0, width: 160, height: 100)
    ) -> CGImage {
        let context = CGContext(
            data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(rect)
        return context.makeImage()!
    }
}
