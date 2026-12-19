import AVFoundation
import EditorKit
import MediaToolbox

/// Applies gain and limiting while the player plays, the same way the export does. A mix's own
/// volume can only go up to 1.
enum AudioGainTap {
    private final class TapContext {
        let gain: Float
        /// Written in `prepare` and read in `process`, which never overlap.
        var isFloat32 = false

        init(gain: Float) { self.gain = gain }
    }

    static func makeTap(gain: Float) -> MTAudioProcessingTap? {
        // Balanced by `finalize`.
        let context = Unmanaged.passRetained(TapContext(gain: gain))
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
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, frameCount, bufferList, flagsOut, nil, frameCountOut
                )
                let context = AudioGainTap.context(of: tap)
                guard status == noErr, context.isFloat32 else { return }
                for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
                    AudioGainLimiter.processBuffer(UnsafeMutableBufferPointer<Float>(buffer), gain: context.gain)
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

    private static func context(of tap: MTAudioProcessingTap) -> TapContext {
        Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
}
