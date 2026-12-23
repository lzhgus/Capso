// Packages/SpeechKit/Sources/SpeechKit/SpeechRMSEnvelopeAccumulator.swift

import Accelerate
import Foundation

/// Vectorized `vDSP` 10 ms RMS dBFS envelope accumulator shared between `AcousticEditAnalyzer`
/// and streaming single-pass speech transcription (`AVAudioTrackExtractor.streamMono16kAudio`),
/// guaranteeing bit-for-bit identical envelopes without a second PCM decode pass.
struct SpeechRMSEnvelopeAccumulator {
    static let silenceFloorDBFS: Float = -120.0

    let frameSize: Int
    private let vFrameSize: vDSP_Length
    private var zeroRef: Float
    private let minSumSq: Float
    private var lowClip: Float = SpeechRMSEnvelopeAccumulator.silenceFloorDBFS
    private var highClip: Float = 0.0

    private var envelope: [Float]
    private var remainder: [Float]
    private var remainderCount: Int = 0
    private var batchSumSq: [Float]
    private var batchDBFS: [Float]
    private(set) var totalSamplesRead: Int = 0

    init(
        sampleRate: Double = 16_000.0,
        frameDuration: TimeInterval = 0.01,
        estimatedFrameCount: Int = 1024
    ) {
        let size = max(1, Int((sampleRate * frameDuration).rounded()))
        self.frameSize = size
        self.vFrameSize = vDSP_Length(size)
        self.zeroRef = Float(size)
        self.minSumSq = Float(1e-12) * Float(size)

        var env: [Float] = []
        env.reserveCapacity(max(64, estimatedFrameCount))
        self.envelope = env
        self.remainder = [Float](repeating: 0, count: size)

        var sumSq: [Float] = []
        sumSq.reserveCapacity(256)
        self.batchSumSq = sumSq

        var dbfs: [Float] = []
        dbfs.reserveCapacity(256)
        self.batchDBFS = dbfs
    }

    mutating func append(_ samples: UnsafePointer<Float>, count sampleCount: Int) {
        guard sampleCount > 0 else { return }
        totalSamplesRead &+= sampleCount

        var offset = 0

        // 1. Complete any pending partial boundary frame from the previous buffer.
        if remainderCount > 0 {
            let needed = frameSize - remainderCount
            if sampleCount < needed {
                remainder.withUnsafeMutableBufferPointer { remBuf in
                    remBuf.baseAddress!.advanced(by: remainderCount).update(from: samples, count: sampleCount)
                }
                remainderCount &+= sampleCount
                return
            }
            remainder.withUnsafeMutableBufferPointer { remBuf in
                remBuf.baseAddress!.advanced(by: remainderCount).update(from: samples, count: needed)
                var sumSq: Float = 0
                vDSP_svesq(remBuf.baseAddress!, 1, &sumSq, vFrameSize)
                let rms = sqrtf(sumSq / zeroRef)
                envelope.append(AcousticEditAnalyzer.rmsToDBFS(rms))
            }
            remainderCount = 0
            offset = needed
        }

        // 2. Process all full frames directly from `samples` with zero copying, converting
        //    the entire chunk's frame energies to dBFS in one vectorized vDSP_vdbcon pass.
        let remaining = sampleCount - offset
        let fullFrames = remaining / frameSize
        if fullFrames > 0 {
            if batchSumSq.count < fullFrames {
                batchSumSq = [Float](repeating: 0, count: fullFrames)
            }
            batchSumSq.withUnsafeMutableBufferPointer { sumBuf in
                let dst = sumBuf.baseAddress!
                var ptr = samples.advanced(by: offset)
                for f in 0..<fullFrames {
                    var sumSq: Float = 0
                    vDSP_svesq(ptr, 1, &sumSq, vFrameSize)
                    dst[f] = sumSq
                    ptr = ptr.advanced(by: frameSize)
                }
            }
            flushBatchSumSq(fullFrames)
            offset &+= fullFrames * frameSize
        }

        // 3. Stash only the tiny (< frameSize) trailing samples into `remainder`.
        let tail = sampleCount - offset
        if tail > 0 {
            remainder.withUnsafeMutableBufferPointer { remBuf in
                remBuf.baseAddress!.update(from: samples.advanced(by: offset), count: tail)
            }
            remainderCount = tail
        }
    }

    mutating func finish() -> (envelope: [Float], totalSamplesRead: Int) {
        if remainderCount >= frameSize / 2 {
            var rms: Float = 0
            remainder.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    vDSP_rmsqv(base, 1, &rms, vDSP_Length(remainderCount))
                }
            }
            envelope.append(AcousticEditAnalyzer.rmsToDBFS(rms))
            remainderCount = 0
        }
        return (envelope, totalSamplesRead)
    }

    @inline(__always)
    private mutating func flushBatchSumSq(_ count: Int) {
        guard count > 0 else { return }
        if batchDBFS.count < count {
            batchDBFS = [Float](repeating: 0, count: count)
        }
        let n = vDSP_Length(count)
        let minSq = minSumSq
        var ref = zeroRef
        var lo = lowClip
        var hi = highClip
        batchSumSq.withUnsafeMutableBufferPointer { srcBuf in
            batchDBFS.withUnsafeMutableBufferPointer { dstBuf in
                let src = srcBuf.baseAddress!
                let dst = dstBuf.baseAddress!
                for i in 0..<count {
                    let v = src[i]
                    if !v.isFinite || v <= minSq {
                        src[i] = minSq
                    }
                }
                vDSP_vdbcon(src, 1, &ref, dst, 1, n, 0)
                vDSP_vclip(dst, 1, &lo, &hi, dst, 1, n)
                envelope.append(contentsOf: UnsafeBufferPointer(start: dst, count: count))
            }
        }
    }
}
