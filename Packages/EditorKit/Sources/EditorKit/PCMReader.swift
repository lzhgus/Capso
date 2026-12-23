import AVFoundation
import os

/// Decodes audio to 16 kHz interleaved Float32, which is plenty for measuring loudness.
/// Reads run on a dedicated serial queue off Swift's cooperative pool so multiple callers
/// (waveform, normalization, silence detection) never starve cooperative threads or collide
/// inside concurrent AVAssetReader AAC decode sessions.
enum PCMReader {
    static let sampleRate = 16_000.0
    static let queue = DispatchQueue(label: "com.capso.editorkit.pcm-reader", qos: .userInitiated)

    /// Runs a synchronous audio-reading closure on `PCMReader.queue` off Swift's cooperative pool,
    /// propagating `Task` cancellation via `checkCancelled`.
    static func runOnQueue<T: Sendable>(
        _ operation: @escaping @Sendable (_ checkCancelled: () throws -> Void) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    let checkCancelled: () throws -> Void = {
                        if cancelled.withLock({ $0 }) {
                            throw CancellationError()
                        }
                    }
                    continuation.resume(with: Result {
                        try checkCancelled()
                        let result = try operation(checkCancelled)
                        try checkCancelled()
                        return result
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// Zero-copy fast path for contiguous Float32-aligned `CMBlockBuffer`s, falling back to
    /// copying into a reusable `scratch` buffer when non-contiguous or unaligned.
    @inline(__always)
    static func withFloatSamples<R>(
        from blockBuffer: CMBlockBuffer,
        maxFloatCount: Int? = nil,
        scratch: inout [Float],
        body: (UnsafeBufferPointer<Float>) throws -> R
    ) throws -> R? {
        let byteCount = CMBlockBufferGetDataLength(blockBuffer)
        let availableFloats = byteCount / MemoryLayout<Float>.size
        let floatCount = maxFloatCount.map { min(availableFloats, $0) } ?? availableFloats
        guard floatCount > 0 else { return nil }

        let copyByteCount = floatCount * MemoryLayout<Float>.size
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let ptrStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        if ptrStatus == kCMBlockBufferNoErr,
           let rawPtr = dataPointer,
           lengthAtOffset >= copyByteCount,
           Int(bitPattern: rawPtr) % MemoryLayout<Float>.alignment == 0 {
            let typedPtr = UnsafeRawPointer(rawPtr).assumingMemoryBound(to: Float.self)
            return try body(UnsafeBufferPointer(start: typedPtr, count: floatCount))
        }

        if scratch.count < floatCount {
            scratch = [Float](repeating: 0, count: floatCount)
        }
        let status = scratch.withUnsafeMutableBytes { bytes in
            bytes.baseAddress.map {
                CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: copyByteCount, destination: $0)
            } ?? kCMBlockBufferNoErr
        }
        guard status == kCMBlockBufferNoErr else { throw CocoaError(.fileReadCorruptFile) }

        return try scratch.withUnsafeBufferPointer { buf in
            try body(UnsafeBufferPointer(start: buf.baseAddress, count: floatCount))
        }
    }

    /// Mixing down to mono makes sound that is the same on both sides 3 dB louder, so levels have
    /// to be measured in stereo.
    static func outputSettings(channels: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    /// Reads the asset's audio as mixed by `audioTracks`. Tracks missing from it are heard at
    /// full volume.
    /// - Returns: `nil` without reading anything if no track is audible.
    static func readMix<State: Sendable>(
        of asset: AVAsset,
        audioTracks: [AudioTrackMix],
        channels: Int,
        timeRange: CMTimeRange? = nil,
        initialState: State,
        onSamples: @escaping @Sendable (_ state: inout State, _ firstFrame: Int, _ samples: UnsafeBufferPointer<Float>) -> Void
    ) async throws -> State? {
        var audible: [AVAssetTrack] = []
        var parameters: [AVMutableAudioMixInputParameters] = []
        for (index, track) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
            let volume = audioTracks.first { $0.id == index }?.effectiveVolume ?? 1
            guard volume > 0 else { continue }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.setVolume(volume, at: .zero)
            audible.append(track)
            parameters.append(input)
        }
        guard !audible.isEmpty else { return nil }

        let output = AVAssetReaderAudioMixOutput(audioTracks: audible, audioSettings: outputSettings(channels: channels))
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        output.audioMix = mix
        return try await read(
            output, of: asset, timeRange: timeRange, initialState: initialState, onSamples: onSamples
        )
    }

    /// `firstFrame` is the position of the start of `samples` from the start of the asset. It can
    /// be negative, as encoders may put priming samples before the start.
    static func read<State: Sendable>(
        _ output: AVAssetReaderOutput,
        of asset: AVAsset,
        timeRange: CMTimeRange? = nil,
        initialState: State,
        onSamples: @escaping @Sendable (_ state: inout State, _ firstFrame: Int, _ samples: UnsafeBufferPointer<Float>) -> Void
    ) async throws -> State {
        let job = ReadJob(
            asset: asset,
            output: output,
            timeRange: timeRange,
            initialState: initialState,
            onSamples: onSamples
        )
        return try await job.run(on: queue)
    }

    /// `@unchecked Sendable`: `asset` and `output` are touched only on `queue` once scheduled;
    /// only the lock-protected `cancelled` flag is shared across threads.
    private final class ReadJob<State: Sendable>: @unchecked Sendable {
        private let asset: AVAsset
        private let output: AVAssetReaderOutput
        private let timeRange: CMTimeRange?
        private var state: State
        private let onSamples: @Sendable (_ state: inout State, _ firstFrame: Int, _ samples: UnsafeBufferPointer<Float>) -> Void
        private let cancelled = OSAllocatedUnfairLock(initialState: false)

        init(
            asset: AVAsset,
            output: AVAssetReaderOutput,
            timeRange: CMTimeRange?,
            initialState: State,
            onSamples: @escaping @Sendable (_ state: inout State, _ firstFrame: Int, _ samples: UnsafeBufferPointer<Float>) -> Void
        ) {
            self.asset = asset
            self.output = output
            self.timeRange = timeRange
            self.state = initialState
            self.onSamples = onSamples
        }

        func run(on queue: DispatchQueue) async throws -> State {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<State, Error>) in
                    queue.async {
                        continuation.resume(with: Result { try self.execute() })
                    }
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
        }

        private func checkCancelled() throws {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
        }

        private func execute() throws -> State {
            try checkCancelled()
            let reader = try AVAssetReader(asset: asset)
            if let timeRange { reader.timeRange = timeRange }
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CocoaError(.fileReadUnsupportedScheme) }
            reader.add(output)
            try checkCancelled()
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            defer { reader.cancelReading() }

            var scratch: [Float] = []

            while let buffer = output.copyNextSampleBuffer() {
                try checkCancelled()
                guard let data = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let byteCount = CMBlockBufferGetDataLength(data)
                let floatCount = byteCount / MemoryLayout<Float>.size
                guard floatCount > 0 else { continue }

                let firstFrame = (CMSampleBufferGetPresentationTimeStamp(buffer).seconds * sampleRate).rounded()
                guard let position = Int(exactly: firstFrame) else { continue }

                // Zero-copy fast path when CMBlockBuffer is contiguous and Float-aligned.
                var lengthAtOffset = 0
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<CChar>?
                let ptrStatus = CMBlockBufferGetDataPointer(
                    data,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer
                )
                if ptrStatus == kCMBlockBufferNoErr,
                   let rawPtr = dataPointer,
                   lengthAtOffset >= floatCount * MemoryLayout<Float>.size,
                   Int(bitPattern: rawPtr) % MemoryLayout<Float>.alignment == 0 {
                    let typedPtr = UnsafeRawPointer(rawPtr).assumingMemoryBound(to: Float.self)
                    onSamples(&state, position, UnsafeBufferPointer(start: typedPtr, count: floatCount))
                    continue
                }

                // Fallback: reuse single scratch buffer instead of allocating per sample buffer.
                if scratch.count < floatCount {
                    scratch = [Float](repeating: 0, count: floatCount)
                }
                let copyByteCount = floatCount * MemoryLayout<Float>.size
                let status = scratch.withUnsafeMutableBytes { bytes in
                    bytes.baseAddress.map {
                        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: copyByteCount, destination: $0)
                    } ?? kCMBlockBufferNoErr
                }
                guard status == kCMBlockBufferNoErr else { throw CocoaError(.fileReadCorruptFile) }

                scratch.withUnsafeBufferPointer { buf in
                    onSamples(&state, position, UnsafeBufferPointer(start: buf.baseAddress, count: floatCount))
                }
            }
            try checkCancelled()
            if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
            return state
        }
    }
}
