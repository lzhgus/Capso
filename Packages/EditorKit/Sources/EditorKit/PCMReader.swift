import AVFoundation

/// Decodes audio to 16 kHz interleaved Float32, which is plenty for measuring loudness.
enum PCMReader {
    static let sampleRate = 16_000.0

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
    /// - Returns: `false` without reading anything if no track is audible.
    static func readMix(
        of asset: AVAsset,
        audioTracks: [AudioTrackMix],
        channels: Int,
        timeRange: CMTimeRange? = nil,
        onSamples: (_ firstFrame: Int, _ samples: [Float]) -> Void
    ) async throws -> Bool {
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
        guard !audible.isEmpty else { return false }

        let output = AVAssetReaderAudioMixOutput(audioTracks: audible, audioSettings: outputSettings(channels: channels))
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        output.audioMix = mix
        try read(output, of: asset, timeRange: timeRange, onSamples: onSamples)
        return true
    }

    /// `firstFrame` is the position of the start of `samples` from the start of the asset. It can
    /// be negative, as encoders may put priming samples before the start.
    static func read(
        _ output: AVAssetReaderOutput,
        of asset: AVAsset,
        timeRange: CMTimeRange? = nil,
        onSamples: (_ firstFrame: Int, _ samples: [Float]) -> Void
    ) throws {
        let reader = try AVAssetReader(asset: asset)
        if let timeRange { reader.timeRange = timeRange }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CocoaError(.fileReadUnsupportedScheme) }
        reader.add(output)
        try Task.checkCancellation()
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }

        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let byteCount = CMBlockBufferGetDataLength(data)
            var samples = [Float](repeating: 0, count: byteCount / MemoryLayout<Float>.size)
            let status = samples.withUnsafeMutableBytes { bytes in
                bytes.baseAddress.map {
                    CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: $0)
                } ?? kCMBlockBufferNoErr
            }
            guard status == kCMBlockBufferNoErr else { throw CocoaError(.fileReadCorruptFile) }

            let firstFrame = (CMSampleBufferGetPresentationTimeStamp(buffer).seconds * sampleRate).rounded()
            guard !samples.isEmpty, let position = Int(exactly: firstFrame) else { continue }
            onSamples(position, samples)
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
    }
}
