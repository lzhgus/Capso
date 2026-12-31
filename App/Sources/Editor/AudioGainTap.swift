import AVFoundation
import EditorKit
import MediaToolbox

/// The same five-millisecond envelope handles a zero-length join in the
/// composition and a removed interval during source-file fallback.
enum AudioGainTap {
    private final class TapContext {
        let gain: Float?
        // Owned by this tap until finalize, including across mix replacements.
        // The render callback only borrows this immutable, contiguous snapshot.
        let cuts: UnsafeBufferPointer<TrimRegion.TimeRange>
        /// Written in `prepare` and read in `process`, which never overlap.
        var isFloat32 = false

        init(gain: Float?, cuts: [TrimRegion.TimeRange]) {
            self.gain = gain
            guard !cuts.isEmpty else {
                self.cuts = UnsafeBufferPointer(start: nil, count: 0)
                return
            }
            let storage = UnsafeMutableBufferPointer<TrimRegion.TimeRange>.allocate(capacity: cuts.count)
            for (index, cut) in cuts.enumerated() {
                storage.initializeElement(at: index, to: cut)
            }
            self.cuts = UnsafeBufferPointer(storage)
        }

        deinit {
            if !cuts.isEmpty { cuts.deallocate() }
        }
    }

    static func makeTap(gain: Float?, cuts: [TrimRegion.TimeRange] = []) -> MTAudioProcessingTap? {
        // Balanced by `finalize`.
        let context = Unmanaged.passRetained(TapContext(gain: gain, cuts: cuts))
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: context.toOpaque(),
            init: { _, clientInfo, storage in storage.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, processingFormat in
                let format = processingFormat.pointee
                AudioGainTap.context(of: tap).isFloat32 = format.mFormatID == kAudioFormatLinearPCM
                    && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                    && format.mBitsPerChannel == 32
            },
            unprepare: nil,
            process: { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
                let context = AudioGainTap.context(of: tap)
                var source = CMTimeRange.invalid
                let status: OSStatus
                if context.cuts.isEmpty {
                    status = MTAudioProcessingTapGetSourceAudio(tap, frameCount, bufferList, flagsOut, nil, frameCountOut)
                } else {
                    status = MTAudioProcessingTapGetSourceAudio(tap, frameCount, bufferList, flagsOut, &source, frameCountOut)
                }
                guard status == noErr, context.isFloat32 else { return }
                for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
                    let samples = UnsafeMutableBufferPointer<Float>(buffer)
                    if let gain = context.gain { AudioGainLimiter.processBuffer(samples, gain: gain) }
                    if !context.cuts.isEmpty {
                        AudioGainTap.silenceCuts(
                            in: samples, channels: Int(buffer.mNumberChannels), frames: frameCountOut.pointee,
                            source: source, cuts: context.cuts
                        )
                    }
                }
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap
        )
        guard status == noErr, let tap else {
            // `init` never ran, so neither will `finalize`.
            context.release()
            return nil
        }
        return tap
    }

    /// The tap supplies a fresh source range after every seek. Use that range
    /// directly, never a running sample counter or the player's wall clock.
    static func silenceCuts(
        in samples: UnsafeMutableBufferPointer<Float>, channels: Int, frames: Int,
        source: CMTimeRange, cuts: UnsafeBufferPointer<TrimRegion.TimeRange>
    ) {
        guard channels > 0, frames > 0, frames <= samples.count / channels,
              source.isValid, source.start.isNumeric, source.duration.isNumeric else { return }
        let start = source.start.seconds, duration = source.duration.seconds
        guard start.isFinite, duration.isFinite, duration > 0 else { return }
        let fade = 0.005
        let step = duration / Double(frames)
        var low = 0, high = cuts.count
        while low < high {
            let mid = (low + high) / 2
            if cuts[mid].end + fade <= start { low = mid + 1 } else { high = mid }
        }
        for i in low..<cuts.count {
            let cut = cuts[i]
            if cut.start - fade >= start + duration { break }
            let first = Int(max(0, (cut.start - fade - start) / step))
            let after = Int(min(Double(frames), ((cut.end + fade - start) / step).rounded(.up)))
            for frame in first..<after {
                let time = start + Double(frame) * step
                let distance = max(cut.start - time - step, time - cut.end)
                let scale = Float(min(1, max(0, distance / fade)))
                let offset = frame * channels
                for channel in 0..<channels {
                    samples[offset + channel] *= scale
                }
            }
        }
    }

    private static func context(of tap: MTAudioProcessingTap) -> TapContext {
        Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
}
