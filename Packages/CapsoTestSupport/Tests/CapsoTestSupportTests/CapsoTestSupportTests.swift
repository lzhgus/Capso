import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import Testing
@testable import CapsoTestSupport

@Suite("CapsoTestSupport")
struct CapsoTestSupportTests {

    // MARK: - ImageTestFixtures

    @Test("makeSolidImage overloads produce exact RGBA pixels")
    func solidImageOverloads() throws {
        let u8 = try makeSolidImage(width: 16, height: 12, r: 210, g: 80, b: 30, a: 255)
        #expect(u8.width == 16)
        #expect(u8.height == 12)
        let center = sampleCenterRGBA(u8)
        #expect(center.r == 210)
        #expect(center.g == 80)
        #expect(center.b == 30)
        #expect(center.a == 255)

        let translucent = try makeSolidImage(width: 8, height: 8, r: 200, g: 100, b: 50, a: 128)
        let px = samplePixel(translucent, x: 3, y: 4)
        #expect(abs(Int(px.r) - 200) <= 2)
        #expect(abs(Int(px.g) - 100) <= 2)
        #expect(abs(Int(px.b) - 50) <= 2)
        #expect(px.a == 128)

        let fromStruct = try makeSolidImage(width: 6, height: 6, rgba: TestRGBA(r: 10, g: 220, b: 40, a: 255))
        let structPx = sampleCenterRGBA(fromStruct)
        #expect(structPx.r == 10 && structPx.g == 220 && structPx.b == 40 && structPx.a == 255)

        let fromTuple = try makeSolidImage(width: 6, height: 6, rgba: (r: 15, g: 25, b: 245, a: 255))
        let tuplePx = sampleCenterRGBA(fromTuple)
        #expect(tuplePx.r == 15 && tuplePx.g == 25 && tuplePx.b == 245 && tuplePx.a == 255)

        let fromFloat = try makeSolidImage(width: 6, height: 6, red: 1.0, green: 0.0, blue: 0.5, alpha: 1.0)
        let floatPx = sampleCenterRGBA(fromFloat)
        #expect(floatPx.r == 255 && floatPx.g == 0 && abs(Int(floatPx.b) - 128) <= 1 && floatPx.a == 255)

        let fromCGColor = try makeSolidImage(width: 6, height: 6, color: TestRGBA.green.cgColor)
        let cgPx = sampleCenterRGBA(fromCGColor)
        #expect(cgPx.r == 0 && cgPx.g == 255 && cgPx.b == 0 && cgPx.a == 255)

        #expect(throws: CapsoTestSupportError.self) {
            _ = try makeSolidImage(width: 0, height: 10, r: 0, g: 0, b: 0)
        }
    }

    @Test("samplePixel uses top-left coordinate convention consistently")
    func samplePixelTopLeftConvention() throws {
        // Draw into a standard CGContext (origin bottom-left):
        // top half (y in CGContext: 10..<20) = pure red; bottom half (y in CGContext: 0..<10) = pure blue.
        let ctx = try makeBitmapContext(width: 20, height: 20)
        ctx.setFillColor(TestRGBA.blue.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        ctx.setFillColor(TestRGBA.red.cgColor)
        ctx.fill(CGRect(x: 0, y: 10, width: 20, height: 10))
        let image = try #require(ctx.makeImage())

        // In top-left pixel coordinates, y=2 is near the TOP (red), y=17 is near the BOTTOM (blue).
        let topPixel = samplePixel(image, x: 5, y: 2)
        let bottomPixel = samplePixel(image, x: 5, y: 17)
        #expect(topPixel.r == 255 && topPixel.g == 0 && topPixel.b == 0)
        #expect(bottomPixel.r == 0 && bottomPixel.g == 0 && bottomPixel.b == 255)
    }

    @Test("makeGradientImage and makeCheckerboardImage produce expected spatial patterns")
    func gradientAndCheckerboard() throws {
        let horizontalGrad = try makeGradientImage(
            width: 64,
            height: 16,
            startColor: .black,
            endColor: .white,
            horizontal: true
        )
        let leftPx = samplePixel(horizontalGrad, x: 1, y: 8)
        let rightPx = samplePixel(horizontalGrad, x: 62, y: 8)
        #expect(leftPx.r < 20)
        #expect(rightPx.r > 235)

        let verticalGrad = try makeGradientImage(
            width: 16,
            height: 64,
            startColor: .white,
            endColor: .black,
            horizontal: false
        )
        let topPx = samplePixel(verticalGrad, x: 8, y: 1)
        let bottomPx = samplePixel(verticalGrad, x: 8, y: 62)
        #expect(topPx.r > 235)
        #expect(bottomPx.r < 20)

        let checker = try makeCheckerboardImage(width: 32, height: 32, squareSize: 8, light: .white, dark: .black)
        #expect(samplePixel(checker, x: 2, y: 2).r == 255)
        #expect(samplePixel(checker, x: 10, y: 2).r == 0)
        #expect(samplePixel(checker, x: 2, y: 10).r == 0)
        #expect(samplePixel(checker, x: 10, y: 10).r == 255)
    }

    @Test("makeBGRAPixelBuffer writes BGRA bytes and supports custom drawing")
    func bgraPixelBufferBuilders() throws {
        let pb = try makeBGRAPixelBuffer(width: 16, height: 12, r: 240, g: 120, b: 30, a: 255)
        #expect(CVPixelBufferGetWidth(pb) == 16)
        #expect(CVPixelBufferGetHeight(pb) == 12)
        #expect(CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA)

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        #expect(base[0] == 30)  // B
        #expect(base[1] == 120) // G
        #expect(base[2] == 240) // R
        #expect(base[3] == 255) // A

        let drawn = try makeBGRAPixelBuffer(width: 8, height: 8) { ctx in
            ctx.setFillColor(TestRGBA.green.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        CVPixelBufferLockBaseAddress(drawn, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(drawn, .readOnly) }
        let drawnBase = try #require(CVPixelBufferGetBaseAddress(drawn)).assumingMemoryBound(to: UInt8.self)
        #expect(drawnBase[0] == 0)
        #expect(drawnBase[1] == 255)
        #expect(drawnBase[2] == 0)
        #expect(drawnBase[3] == 255)

        // Premultiplication check for translucent fill (a = 128)
        let translucent = try makeBGRAPixelBuffer(width: 8, height: 8, r: 200, g: 100, b: 50, a: 128)
        let lockStatus = CVPixelBufferLockBaseAddress(translucent, .readOnly)
        #expect(lockStatus == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(translucent, .readOnly) }
        let tBase = try #require(CVPixelBufferGetBaseAddress(translucent)).assumingMemoryBound(to: UInt8.self)
        #expect(tBase[0] == 25)  // premultiplied B: (50 * 128 + 127) / 255 = 25
        #expect(tBase[1] == 50)  // premultiplied G: (100 * 128 + 127) / 255 = 50
        #expect(tBase[2] == 100) // premultiplied R: (200 * 128 + 127) / 255 = 100
        #expect(tBase[3] == 128) // A
    }

    @Test("meanBrightness and maxChannelDifference compute accurate metrics")
    func brightnessAndDiffMetrics() throws {
        let black = try makeSolidImage(width: 20, height: 20, rgba: .black)
        let white = try makeSolidImage(width: 20, height: 20, rgba: .white)
        let nearWhite = try makeSolidImage(width: 20, height: 20, r: 250, g: 255, b: 255)
        let smaller = try makeSolidImage(width: 10, height: 10, rgba: .white)

        #expect(meanBrightness(black) == 0.0)
        #expect(abs(meanBrightness(white) - 255.0) < 0.01)

        // Checkerboard half white / half black => ~127.5 mean brightness overall, 255 in top-left tile, 0 in next tile
        let checker = try makeCheckerboardImage(width: 32, height: 32, squareSize: 16)
        #expect(abs(meanBrightness(checker) - 127.5) < 0.01)
        #expect(abs(meanBrightness(checker, in: CGRect(x: 0, y: 0, width: 16, height: 16)) - 255.0) < 0.01)
        #expect(meanBrightness(checker, in: CGRect(x: 16, y: 0, width: 16, height: 16)) == 0.0)

        #expect(maxChannelDifference(white, white) == 0)
        #expect(maxChannelDifference(white, nearWhite) == 5)
        #expect(maxChannelDifference(black, white) == 255)
        #expect(maxChannelDifference(white, smaller) == 255)
    }

    // MARK: - MediaTestFixtures

    @Test("makeVideoFile builds solid and time-varying video with dual-track audio, inspectable by extractFrame and videoTrackInfo")
    func videoFileWithTimeVaryingColorAndDualAudio() async throws {
        try await withTemporaryDirectory(prefix: "capso-media-test") { dir in
            let videoURL = dir.url(named: "dual-track.mov")
            try await makeVideoFile(
                url: videoURL,
                width: 160,
                height: 120,
                fps: 20,
                duration: 0.6,
                frameColor: { _, timeSeconds in
                    timeSeconds < 0.3 ? .red : .blue
                },
                audioConfig: .dualTrack(
                    track0Frequency: 440,
                    track0Amplitude: 0.3,
                    track1Frequency: 880,
                    track1Amplitude: 0.2
                )
            )

            let info = try await videoTrackInfo(url: videoURL)
            #expect(info.videoTrackCount == 1)
            #expect(info.audioTrackCount == 2)
            #expect(info.naturalSize == CGSize(width: 160, height: 120))
            #expect(info.displaySize == CGSize(width: 160, height: 120))
            #expect(abs(info.duration - 0.6) < 0.15)

            let earlyFrame = try await extractFrame(from: videoURL, at: 0.05)
            let lateFrame = try await extractFrame(from: videoURL, at: 0.45)
            let earlyPx = sampleCenterRGBA(earlyFrame)
            let latePx = sampleCenterRGBA(lateFrame)
            #expect(earlyPx.r > 200 && earlyPx.b < 50, "Expected red early frame, got \(earlyPx)")
            #expect(latePx.b > 200 && latePx.r < 50, "Expected blue late frame, got \(latePx)")

            let rms = try await measureAudioRMS(url: videoURL)
            #expect(rms > 0.08, "Expected audible RMS from dual-track sine fixture, got \(rms)")
        }
    }

    @Test("makeVideoFile supports rotated preferredTransform and video-only mp4")
    func rotatedMP4Video() async throws {
        try await withTemporaryDirectory(prefix: "capso-rot-test") { dir in
            let mp4URL = dir.url(named: "rotated.mp4")
            let rotate90 = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
            try await makeVideoFile(
                url: mp4URL,
                width: 160,
                height: 120,
                fps: 15,
                duration: 0.3,
                color: .green,
                audioConfig: .none,
                transform: rotate90
            )

            let info = try await videoTrackInfo(url: mp4URL)
            #expect(info.videoTrackCount == 1)
            #expect(info.audioTrackCount == 0)
            #expect(info.naturalSize == CGSize(width: 160, height: 120))
            #expect(info.displaySize == CGSize(width: 120, height: 160))

            let frame = try await extractFrame(from: mp4URL, at: 0.1)
            #expect(frame.width == 120)
            #expect(frame.height == 160)
            let px = sampleCenterRGBA(frame)
            #expect(px.g > 200 && px.r < 50 && px.b < 50)

            // Video-only asset: measureAudioRMS returns 0 by default, throws when requireSamples == true.
            #expect(try await measureAudioRMS(url: mp4URL) == 0)
            await #expect(throws: CapsoTestSupportError.self) {
                _ = try await measureAudioRMS(url: mp4URL, requireSamples: true)
            }
        }
    }

    @Test("VideoTrackInfo computes bounding displaySize accurately for 45-degree rotation")
    func videoTrackInfo45DegreeRotation() {
        let natural = CGSize(width: 100, height: 50)
        let rotate45 = CGAffineTransform(rotationAngle: .pi / 4)
        let info = VideoTrackInfo(
            duration: 1.0,
            naturalSize: natural,
            preferredTransform: rotate45,
            videoTrackCount: 1,
            audioTrackCount: 0
        )
        let expectedSide = (100.0 + 50.0) * (2.0.squareRoot() / 2.0)
        #expect(abs(info.displaySize.width - expectedSide) < 1e-6)
        #expect(abs(info.displaySize.height - expectedSide) < 1e-6)
    }

    @Test("makeVideoFile validates frameTimestamps and preserves frames past default duration")
    func videoFileFrameTimestampsValidationAndExtension() async throws {
        try await withTemporaryDirectory(prefix: "capso-ts-test") { dir in
            // Reject negative and decreasing timestamps
            await #expect(throws: CapsoTestSupportError.self) {
                try await makeVideoFile(url: dir.url(named: "neg.mov"), frameTimestamps: [-0.1, 0.2])
            }
            await #expect(throws: CapsoTestSupportError.self) {
                try await makeVideoFile(url: dir.url(named: "dec.mov"), frameTimestamps: [0.4, 0.2])
            }
            await #expect(throws: CapsoTestSupportError.self) {
                try await makeVideoFile(url: dir.url(named: "nan.mov"), frameTimestamps: [0.0, .nan])
            }

            // Frame timestamps extending past default 0.5s duration must not be truncated
            let extendedURL = dir.url(named: "extended.mov")
            try await makeVideoFile(
                url: extendedURL,
                width: 160,
                height: 120,
                fps: 20,
                frameColor: { idx, _ in idx == 0 ? .red : .blue },
                frameTimestamps: [0.0, 0.85]
            )
            let info = try await videoTrackInfo(url: extendedURL)
            #expect(info.duration >= 0.85, "Expected duration >= 0.85s, got \(info.duration)")
            let lateFrame = try await extractFrame(from: extendedURL, at: 0.85)
            let latePx = sampleCenterRGBA(lateFrame)
            #expect(latePx.b > 200 && latePx.r < 50, "Expected blue frame at 0.85s, got \(latePx)")
        }
    }

    @Test("makeVideoFile handles task cancellation and KVO writer failure during confirmed backpressure without hanging")
    func videoFileCancellationAndWriterFailure() async throws {
        try await withTemporaryDirectory(prefix: "capso-cancel-test") { dir in
            // 1. Pre-cancelled task (self-cancelled deterministically before calling makeVideoFile) throws CancellationError
            let preCancelledTask = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await makeVideoFile(url: dir.url(named: "precancel.mov"), duration: 0.5)
            }
            await #expect(throws: CancellationError.self) {
                _ = try await preCancelledTask.value
            }

            // 2. Mid-write cancellation AFTER confirmed backpressure deterministically throws CancellationError
            let midCancelURL = dir.url(named: "midcancel.mov")
            let midBackpressure = AsyncSignal()
            let midTerminalBox = OSAllocatedUnfairLock<AssetWriterTerminalSource?>(initialState: nil)
            let midCancelTask = Task {
                try await makeVideoFileImpl(
                    url: midCancelURL,
                    width: 320,
                    height: 240,
                    fps: 30,
                    duration: 10.0,
                    audioConfig: .stereo(),
                    stallAudioDrainForTesting: true,
                    onVideoBackpressure: { midBackpressure.signal() },
                    onTerminalSource: { source in
                        midTerminalBox.withLock { $0 = source }
                    }
                )
            }
            try #require(await midBackpressure.wait(timeout: .seconds(5)))
            midCancelTask.cancel()

            let midCompleted = AsyncSignal()
            let midResultBox = OSAllocatedUnfairLock<Result<URL, any Error>?>(initialState: nil)
            let midCollector = Task {
                do {
                    let url = try await midCancelTask.value
                    midResultBox.withLock { $0 = .success(url) }
                } catch {
                    midResultBox.withLock { $0 = .failure(error) }
                }
                midCompleted.signal()
            }
            try #require(await midCompleted.wait(timeout: .seconds(5)))
            await midCollector.value
            let midResult = try #require(midResultBox.withLock { $0 })
            switch midResult {
            case .success:
                Issue.record("Expected CancellationError when cancelled during backpressure, but writing succeeded")
            case let .failure(error):
                #expect(error is CancellationError, "Expected CancellationError, got \(error)")
            }
            #expect(midTerminalBox.withLock { $0 } == .taskCancellation)

            // 3. External writer.cancelWriting() AFTER KVO registration & confirmed backpressure wakes via KVO
            let failURL = dir.url(named: "kvo-fail.mov")
            let kvoBackpressure = AsyncSignal()
            let cancelHandleBox = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
            let kvoTerminalBox = OSAllocatedUnfairLock<AssetWriterTerminalSource?>(initialState: nil)
            let kvoTask = Task {
                try await makeVideoFileImpl(
                    url: failURL,
                    width: 320,
                    height: 240,
                    fps: 30,
                    duration: 10.0,
                    audioConfig: .stereo(),
                    stallAudioDrainForTesting: true,
                    onVideoBackpressure: { kvoBackpressure.signal() },
                    onWriterHandle: { cancelWriter in
                        cancelHandleBox.withLock { $0 = cancelWriter }
                    },
                    onTerminalSource: { source in
                        kvoTerminalBox.withLock { $0 = source }
                    }
                )
            }
            // Wait until KVO is registered, initial status check has passed, and videoInput is genuinely backpressured.
            try #require(await kvoBackpressure.wait(timeout: .seconds(5)))
            let triggerExternalCancel = try #require(cancelHandleBox.withLock { $0 })
            triggerExternalCancel()

            let kvoCompleted = AsyncSignal()
            let kvoResultBox = OSAllocatedUnfairLock<Result<URL, any Error>?>(initialState: nil)
            let kvoCollector = Task {
                do {
                    let url = try await kvoTask.value
                    kvoResultBox.withLock { $0 = .success(url) }
                } catch {
                    kvoResultBox.withLock { $0 = .failure(error) }
                }
                kvoCompleted.signal()
            }
            try #require(await kvoCompleted.wait(timeout: .seconds(5)))
            await kvoCollector.value
            let kvoResult = try #require(kvoResultBox.withLock { $0 })
            switch kvoResult {
            case .success:
                Issue.record("Expected CapsoTestSupportError when writer was externally cancelled during backpressure, but writing succeeded")
            case let .failure(error):
                #expect(error is CapsoTestSupportError, "Expected CapsoTestSupportError, got \(error)")
            }
            #expect(kvoTerminalBox.withLock { $0 } == .kvo)
        }
    }

    @Test("measureAudioRMS distinguishes decoded silence from missing samples with requireSamples")
    func measureAudioRMSRequireSamples() async throws {
        try await withTemporaryDirectory(prefix: "capso-rms-test") { dir in
            let silentURL = dir.url(named: "silent.mov")
            try await makeVideoFile(
                url: silentURL,
                width: 160,
                height: 120,
                fps: 15,
                duration: 0.3,
                audioConfig: .silent(tracks: 1, channels: 1)
            )
            let silentRMS = try await measureAudioRMS(url: silentURL, requireSamples: true)
            #expect(silentRMS < 0.001)

            // Out-of-bounds timeRange decodes 0 samples -> throws when requireSamples == true.
            let emptyRange = CMTimeRange(
                start: CMTime(seconds: 5.0, preferredTimescale: 600),
                duration: CMTime(seconds: 0.5, preferredTimescale: 600)
            )
            await #expect(throws: CapsoTestSupportError.self) {
                _ = try await measureAudioRMS(url: silentURL, timeRange: emptyRange, requireSamples: true)
            }
        }
    }

    @Test("makeAudioSampleBuffer builds interleaved and planar Float32 PCM buffers accurately")
    func audioSampleBufferInterleavedAndPlanar() throws {
        let pts = CMTime(value: 48_000, timescale: 48_000)

        let interleaved = try makeAudioSampleBuffer(
            sampleRate: 48_000,
            channels: 2,
            frameCount: 256,
            pts: pts,
            value: { frame, channel in channel == 0 ? Float(frame) / 256.0 : -0.5 },
            interleaved: true
        )
        #expect(CMSampleBufferGetNumSamples(interleaved) == 256)
        #expect(CMSampleBufferGetPresentationTimeStamp(interleaved) == pts)

        var interleavedABL = AudioBufferList()
        var interleavedBlock: CMBlockBuffer?
        let statusI = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            interleaved,
            bufferListSizeNeededOut: nil,
            bufferListOut: &interleavedABL,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &interleavedBlock
        )
        #expect(statusI == noErr)
        #expect(interleavedABL.mNumberBuffers == 1)
        let ptrI = try #require(interleavedABL.mBuffers.mData).assumingMemoryBound(to: Float.self)
        #expect(abs(ptrI[0] - 0.0) < 1e-6)
        #expect(abs(ptrI[1] - (-0.5)) < 1e-6)
        #expect(abs(ptrI[20] - (10.0 / 256.0)) < 1e-6)
        #expect(abs(ptrI[21] - (-0.5)) < 1e-6)

        let planar = try makeAudioSampleBuffer(
            sampleRate: 48_000,
            channels: 2,
            frameCount: 128,
            pts: pts,
            value: { _, channel in channel == 0 ? 0.25 : -0.75 },
            interleaved: false
        )
        #expect(CMSampleBufferGetNumSamples(planar) == 128)
        let formatDesc = try #require(CMSampleBufferGetFormatDescription(planar))
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)).pointee
        #expect((asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0)

        var neededSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            planar,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
        var planarBlock: CMBlockBuffer?
        let statusP = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            planar,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &planarBlock
        )
        #expect(statusP == noErr)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        #expect(buffers.count == 2)
        let ch0 = try #require(buffers[0].mData).assumingMemoryBound(to: Float.self)
        let ch1 = try #require(buffers[1].mData).assumingMemoryBound(to: Float.self)
        #expect(abs(ch0[0] - 0.25) < 1e-6)
        #expect(abs(ch1[0] - (-0.75)) < 1e-6)
    }

    @Test("makeWAVFile writes continuous and segmented WAV fixtures readable by AVAudioFile")
    func wavFileCreation() async throws {
        try await withTemporaryDirectory(prefix: "capso-wav-test") { dir in
            let monoURL = dir.url(named: "tone.wav")
            try makeWAVFile(url: monoURL, sampleRate: 16_000, channels: 1, duration: 0.5, frequency: 440, amplitude: 0.4)
            let file = try AVAudioFile(forReading: monoURL)
            #expect(file.fileFormat.sampleRate == 16_000)
            #expect(file.fileFormat.channelCount == 1)
            #expect(file.length == 8_000)
            let rms = try await measureAudioRMS(url: monoURL)
            #expect(abs(rms - (0.4 / Float(sqrt(2.0)))) < 0.03)

            let segmentedURL = dir.url(named: "segmented.wav")
            try makeWAVFile(
                url: segmentedURL,
                sampleRate: 16_000,
                channels: 2,
                segments: [.tone(duration: 0.25, frequency: 440, amplitude: 0.5), .silence(duration: 0.25)]
            )
            let segFile = try AVAudioFile(forReading: segmentedURL)
            #expect(segFile.fileFormat.channelCount == 2)
            #expect(segFile.length == 8_000)

            let toneRMS = try await measureAudioRMS(
                url: segmentedURL,
                timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 0.2, preferredTimescale: 600))
            )
            let silenceRMS = try await measureAudioRMS(
                url: segmentedURL,
                timeRange: CMTimeRange(start: CMTime(seconds: 0.3, preferredTimescale: 600), duration: CMTime(seconds: 0.15, preferredTimescale: 600))
            )
            #expect(toneRMS > 0.25)
            #expect(silenceRMS < 0.001)
        }
    }

    // MARK: - TestEnvironment

    @Test("TemporaryTestDirectory and withTemporaryDirectory create and clean up isolated directories")
    func temporaryDirectoryLifecycle() async throws {
        var syncURL: URL?
        try withTemporaryDirectory(prefix: "capso-sync-tmp") { dir in
            syncURL = dir.url
            let fileURL = dir.url(named: "hello.txt")
            try Data("hello".utf8).write(to: fileURL)
            let nested = try dir.makeSubdirectory(named: "sub")
            #expect(FileManager.default.fileExists(atPath: fileURL.path))
            #expect(FileManager.default.fileExists(atPath: nested.path))
        }
        let capturedSyncURL = try #require(syncURL)
        #expect(!FileManager.default.fileExists(atPath: capturedSyncURL.path))

        var asyncURL: URL?
        try await withTemporaryDirectory(prefix: "capso-async-tmp") { dir in
            await Task.yield()
            asyncURL = dir.url
            try Data("world".utf8).write(to: dir.url(named: "async.txt"))
            #expect(FileManager.default.fileExists(atPath: dir.url.path))
        }
        let capturedAsyncURL = try #require(asyncURL)
        #expect(!FileManager.default.fileExists(atPath: capturedAsyncURL.path))
    }

    @Test("IsolatedUserDefaults and withIsolatedUserDefaults isolate and remove persistent domains")
    func isolatedUserDefaultsLifecycle() async throws {
        let isolated = try IsolatedUserDefaults(prefix: "capso-defaults-unit")
        let suite = isolated.suiteName
        isolated.defaults.set("value-1", forKey: "testKey")
        #expect(isolated.defaults.string(forKey: "testKey") == "value-1")
        isolated.cleanup()

        let reopened = try #require(UserDefaults(suiteName: suite))
        #expect(reopened.string(forKey: "testKey") == nil)

        let returned = try withIsolatedUserDefaults(prefix: "capso-defaults-scoped") { defaults -> Int in
            defaults.set(42, forKey: "answer")
            return defaults.integer(forKey: "answer")
        }
        #expect(returned == 42)

        let asyncReturned = try await withIsolatedUserDefaults(prefix: "capso-defaults-async") { defaults -> String? in
            await Task.yield()
            defaults.set("ok", forKey: "k")
            return defaults.string(forKey: "k")
        }
        #expect(asyncReturned == "ok")
    }

    @Test("waitUntil succeeds immediately, waits for async mutation, and reports timeout cleanly")
    func waitUntilBehavior() async throws {
        let immediate = try await waitUntil(timeout: .milliseconds(200)) { true }
        #expect(immediate)

        let flag = OSAllocatedUnfairLock(initialState: false)
        let signal = AsyncSignal()
        let producer = Task {
            try await signal.wait()
            flag.withLock { $0 = true }
        }
        signal.signal()
        let becameTrue = try await waitUntil(timeout: .seconds(1), pollInterval: .milliseconds(5)) {
            flag.withLock { $0 }
        }
        #expect(becameTrue)
        try await producer.value

        let timedOut = try await waitUntil(timeout: .milliseconds(30), pollInterval: .milliseconds(10)) {
            false
        }
        #expect(!timedOut)

        // Immediate t = 0 check succeeds even with zero timeout
        #expect(try await waitUntil(timeout: .zero) { true })

        // Slow condition exceeding timeout is rejected strictly
        let lateCondition = try await waitUntil(timeout: .milliseconds(15), pollInterval: .milliseconds(5)) {
            try await Task.sleep(for: .milliseconds(40))
            return true
        }
        #expect(!lateCondition)
    }

    @Test("waitUntil inherits MainActor isolation without requiring Sendable closures")
    @MainActor
    func waitUntilMainActorIsolation() async throws {
        var counter = 0
        let ok = try await waitUntil(timeout: .milliseconds(200), pollInterval: .milliseconds(1)) {
            counter += 1
            return counter >= 2
        }
        #expect(ok)
        #expect(counter == 2)
    }

    @Test("AsyncSignal wakes multiple waiters, supports reset, timeout, and cancellation")
    func asyncSignalBehavior() async throws {
        let signal = AsyncSignal()
        #expect(!signal.isSignaled)

        let timedOut = try await signal.wait(timeout: .milliseconds(20))
        #expect(!timedOut)

        let wokeCount = OSAllocatedUnfairLock(initialState: 0)
        let started = AsyncGate(isOpen: false)

        async let w1: Void = {
            started.open()
            try await signal.wait()
            wokeCount.withLock { $0 += 1 }
        }()
        async let w2: Void = {
            try await signal.wait()
            wokeCount.withLock { $0 += 1 }
        }()

        try await started.wait()
        signal.signal()
        #expect(signal.isSignaled)
        _ = try await (w1, w2)
        #expect(wokeCount.withLock { $0 } == 2)

        // Already signaled returns immediately
        #expect(try await signal.wait(timeout: .milliseconds(50)))

        // Reset + cancellation
        signal.reset()
        #expect(!signal.isSignaled)
        let cancellable = Task {
            try await signal.wait()
        }
        cancellable.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancellable.value
        }
    }

    @Test("AsyncGate supports waitUntilWaiting, FIFO releaseOne, open, close, and timeout")
    func asyncGateBehavior() async throws {
        let gate = AsyncGate(isOpen: false)
        #expect(!gate.isOpen)
        #expect(gate.waitingCount == 0)

        let timedOut = try await gate.wait(timeout: .milliseconds(20))
        #expect(!timedOut)

        let order = OSAllocatedUnfairLock(initialState: [Int]())
        let firstReady = AsyncSignal()

        let t1 = Task {
            firstReady.signal()
            try await gate.wait()
            order.withLock { $0.append(1) }
        }
        try await firstReady.wait()
        let gotFirst = try await gate.waitUntilWaiting(count: 1, timeout: .seconds(1))
        #expect(gotFirst)

        let t2 = Task {
            try await gate.wait()
            order.withLock { $0.append(2) }
        }
        let gotBoth = try await gate.waitUntilWaiting(count: 2, timeout: .seconds(1))
        #expect(gotBoth)
        #expect(gate.waitingCount == 2)

        // Admit only the first waiter in FIFO order
        #expect(gate.releaseOne())
        try await t1.value
        #expect(order.withLock { $0 } == [1])
        #expect(gate.waitingCount == 1)

        // Open gate for remaining and future waiters
        gate.open()
        try await t2.value
        #expect(order.withLock { $0 } == [1, 2])
        #expect(gate.isOpen)

        // Subsequent wait passes immediately while open
        try await gate.wait()

        // Close again
        gate.close()
        #expect(!gate.isOpen)
        #expect(!gate.releaseOne())
    }

    @Test("AsyncGate wait(timeout:) never loses a FIFO releaseOne() permit during simultaneous timeout race")
    func asyncGateTimeoutReleaseNoLostPermits() async throws {
        let iterations = 80
        var releasedCount = 0
        var admittedCount = 0

        for i in 0..<iterations {
            let gate = AsyncGate(isOpen: false)
            // Vary timeout right around the release timing so timeout expiry and releaseOne() actively race.
            let timeoutUS = 50 + (i % 5) * 100
            let waiterTask = Task {
                try await gate.wait(timeout: .microseconds(timeoutUS))
            }
            let releaserTask = Task {
                if i.isMultiple(of: 2) {
                    try? await Task.sleep(for: .microseconds(timeoutUS))
                } else {
                    _ = try? await gate.waitUntilWaiting(count: 1, timeout: .milliseconds(50))
                }
                return gate.releaseOne()
            }
            let didRelease = await releaserTask.value
            let wasAdmitted = try await waiterTask.value
            if didRelease { releasedCount += 1 }
            if wasAdmitted { admittedCount += 1 }
        }

        #expect(admittedCount == releasedCount, "Every successful releaseOne() must admit its waiter (released=\(releasedCount), admitted=\(admittedCount))")
        #expect(releasedCount > 0)
    }

    @Test("AsyncGate waitIgnoringCancellation waits through barrier and preserves Task.isCancelled")
    func asyncGateWaitIgnoringCancellation() async throws {
        let gate = AsyncGate(isOpen: false)
        let entered = AsyncSignal()
        let sawCancelledAfterBarrier = OSAllocatedUnfairLock(initialState: false)

        let worker = Task {
            entered.signal()
            await gate.waitIgnoringCancellation()
            sawCancelledAfterBarrier.withLock { $0 = Task.isCancelled }
        }

        try await entered.wait()
        #expect(try await gate.waitUntilWaiting(count: 1, timeout: .seconds(1)))

        // Cancel BEFORE opening the gate: worker must remain suspended until gate opens, then observe cancellation.
        worker.cancel()
        #expect(gate.waitingCount == 1)
        #expect(!sawCancelledAfterBarrier.withLock { $0 })

        gate.open()
        await worker.value
        #expect(sawCancelledAfterBarrier.withLock { $0 })
    }

    @Test("measureMedianMicroseconds measures sync and async workloads accurately")
    func measureMedianMicrosecondsBehavior() async throws {
        var runs = 0
        let syncUS = measureMedianMicroseconds(warmup: 2, iterations: 5) {
            runs += 1
            blackBox(runs)
        }
        #expect(runs == 7)
        #expect(syncUS >= 0)

        var asyncRuns = 0
        let asyncUS = await measureMedianMicroseconds(warmup: 1, iterations: 4) {
            await Task.yield()
            asyncRuns += 1
            blackBox(asyncRuns)
        }
        #expect(asyncRuns == 5)
        #expect(asyncUS >= 0)
    }
}
