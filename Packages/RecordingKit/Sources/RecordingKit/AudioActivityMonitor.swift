import Accelerate
import CoreMedia
import Foundation
import os
import Synchronization

public enum AudioIssue: Sendable, Equatable {
    case microphoneSilent
    case microphoneStopped
    case systemAudioStopped
}

/// Fed from the recording queue; reports each audio problem at most once per recording.
final class AudioActivityMonitor: @unchecked Sendable {
    enum MicrophonePeakSample: Sendable, Equatable {
        case measured(Float)
        case unknownFormat
        case skipped
    }

    static let silenceThresholdDecibels: Float = -80
    static let silenceWindow: TimeInterval = 8
    static let stallTimeout: TimeInterval = 5

    private struct State: Sendable {
        var startTime: Date?
        var pausedAt: Date?
        var lastMicrophoneBuffer: Date?
        var lastSystemAudioBuffer: Date?
        var microphoneHeard = false
        var reported: Set<AudioIssue> = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    /// Lock-free mirror of `pausedAt == nil && !microphoneHeard && !reported.contains(.microphoneSilent)`.
    private let needsPeakAtomic = Atomic<Bool>(false)

    @inline(__always)
    private func syncNeedsPeak(_ state: State) {
        let needed = state.pausedAt == nil
            && !state.microphoneHeard
            && !state.reported.contains(.microphoneSilent)
        needsPeakAtomic.store(needed, ordering: .relaxed)
    }

    func start(expectMicrophone: Bool, expectSystemAudio: Bool, at time: Date) {
        lock.withLock { state in
            state.startTime = time
            state.pausedAt = nil
            state.lastMicrophoneBuffer = expectMicrophone ? time : nil
            state.lastSystemAudioBuffer = expectSystemAudio ? time : nil
            state.microphoneHeard = false
            state.reported = []
            syncNeedsPeak(state)
        }
    }

    func pause(at time: Date) {
        lock.withLock { state in
            guard state.startTime != nil, state.pausedAt == nil else { return }
            state.pausedAt = time
            syncNeedsPeak(state)
        }
    }

    func resume(at time: Date) {
        lock.withLock { state in
            guard let pauseStart = state.pausedAt else { return }
            let delta = max(0, time.timeIntervalSince(pauseStart))
            if let start = state.startTime {
                state.startTime = start.addingTimeInterval(delta)
            }
            if let lastMic = state.lastMicrophoneBuffer {
                state.lastMicrophoneBuffer = lastMic.addingTimeInterval(delta)
            }
            if let lastSys = state.lastSystemAudioBuffer {
                state.lastSystemAudioBuffer = lastSys.addingTimeInterval(delta)
            }
            state.pausedAt = nil
            syncNeedsPeak(state)
        }
    }

    var needsMicrophonePeak: Bool {
        needsPeakAtomic.load(ordering: .relaxed)
    }

    func microphoneBuffer(peak: MicrophonePeakSample, at time: Date) {
        lock.withLock { state in
            guard state.pausedAt == nil else { return }
            state.lastMicrophoneBuffer = time
            switch peak {
            case .measured(let decibels):
                if decibels > Self.silenceThresholdDecibels {
                    state.microphoneHeard = true
                    syncNeedsPeak(state)
                }
            case .unknownFormat:
                state.microphoneHeard = true
                syncNeedsPeak(state)
            case .skipped:
                break
            }
        }
    }

    func systemAudioBuffer(at time: Date) {
        lock.withLock { state in
            guard state.pausedAt == nil else { return }
            state.lastSystemAudioBuffer = time
        }
    }

    func newIssues(at now: Date) -> [AudioIssue] {
        lock.withLock { state in
            guard let startTime = state.startTime, state.pausedAt == nil else { return [] }
            var issues: [AudioIssue] = []
            if let last = state.lastMicrophoneBuffer {
                if now.timeIntervalSince(last) > Self.stallTimeout {
                    issues.append(.microphoneStopped)
                } else if !state.microphoneHeard, now.timeIntervalSince(startTime) >= Self.silenceWindow {
                    issues.append(.microphoneSilent)
                }
            }
            if let last = state.lastSystemAudioBuffer, now.timeIntervalSince(last) > Self.stallTimeout {
                issues.append(.systemAudioStopped)
            }
            let fresh = issues.filter { !state.reported.contains($0) }
            if !fresh.isEmpty {
                state.reported.formUnion(fresh)
                syncNeedsPeak(state)
            }
            return fresh
        }
    }
}

enum AudioLevel {
    /// Loudest absolute sample in dBFS, or `nil` when the buffer isn't 32-bit float PCM.
    static func peakDecibels(of buffer: CMSampleBuffer) -> Float? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(buffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let format = asbdPtr.pointee
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return nil }

        // Fast path: for tightly-packed, native-endian, contiguous 32-bit float PCM
        // (interleaved OR planar without inter-plane padding), the max magnitude across
        // all channels equals a single `vDSP_maxmgv` over all floats in the `CMBlockBuffer`,
        // avoiding `AudioBufferList` queries and heap allocation.
        let isNativeLittleEndian = (format.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0
        let isPlanar = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let expectedBytesPerFrame: UInt32 = isPlanar ? 4 : (format.mChannelsPerFrame &* 4)
        if isNativeLittleEndian,
           format.mBytesPerFrame == expectedBytesPerFrame,
           let dataBuffer = CMSampleBufferGetDataBuffer(buffer) {
            let numSamples = CMSampleBufferGetNumSamples(buffer)
            let channelCount = Int(format.mChannelsPerFrame)
            let (totalFloats, o1) = numSamples.multipliedReportingOverflow(by: channelCount)
            let (expectedBytes, o2) = totalFloats.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
            if !o1, !o2, totalFloats > 0 {
                var lengthAtOffset = 0
                var totalLength = 0
                var dataPtr: UnsafeMutablePointer<CChar>?
                if CMBlockBufferGetDataPointer(
                    dataBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPtr
                ) == noErr,
                   let dataPtr,
                   totalLength == expectedBytes,
                   lengthAtOffset == expectedBytes,
                   (Int(bitPattern: dataPtr) & (MemoryLayout<Float>.alignment - 1)) == 0 {
                    var peak: Float = 0
                    dataPtr.withMemoryRebound(to: Float.self, capacity: totalFloats) { floatPtr in
                        vDSP_maxmgv(floatPtr, 1, &peak, vDSP_Length(totalFloats))
                    }
                    return 20 * log10(max(peak, 1e-8))
                }
            }
        }

        // General fallback for non-contiguous or unaligned block buffers.
        var listSize = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
        ) == noErr, listSize > 0 else { return nil }

        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block
        ) == noErr else { return nil }

        let peak: Float = withExtendedLifetime(block) {
            var peak: Float = 0
            for channel in UnsafeMutableAudioBufferListPointer(list) {
                guard let data = channel.mData, channel.mDataByteSize >= 4 else { continue }
                var channelPeak: Float = 0
                vDSP_maxmgv(
                    data.assumingMemoryBound(to: Float.self), 1,
                    &channelPeak,
                    vDSP_Length(channel.mDataByteSize) >> 2
                )
                if channelPeak > peak { peak = channelPeak }
            }
            return peak
        }
        return 20 * log10(max(peak, 1e-8))
    }
}
