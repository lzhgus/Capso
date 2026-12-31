import AVFoundation
import Foundation
import Testing
@testable import CameraKit

@Suite("CameraTimestampMapper")
struct CameraTimestampMapperTests {
    private func seconds(_ mapper: inout CameraTimestampMapper, _ hostTime: Double) -> Double? {
        mapper.adjustedPTS(for: hostTime)?.seconds
    }

    @Test("Nothing maps before the origin, which itself is zero")
    func origin() {
        var mapper = CameraTimestampMapper()
        #expect(seconds(&mapper, 100) == nil)
        mapper.setOrigin(hostTime: 100)
        mapper.setOrigin(hostTime: 500)
        #expect(seconds(&mapper, 99.9) == nil)
        #expect(seconds(&mapper, 100) == 0)
        #expect(seconds(&mapper, 100.5) == 0.5)
    }

    @Test("Every pause is left out")
    func pauses() {
        var mapper = CameraTimestampMapper()
        mapper.setOrigin(hostTime: 10)
        mapper.pause(at: 11)
        mapper.pause(at: 11.5)
        // Captured before the pause but delivered after it.
        #expect(seconds(&mapper, 10.5) == 0.5)
        #expect(seconds(&mapper, 11) == nil)
        #expect(seconds(&mapper, 12.9) == nil)
        mapper.resume(at: 13)
        mapper.resume(at: 20)
        #expect(seconds(&mapper, 12) == nil)
        #expect(seconds(&mapper, 13) == 1)
        mapper.pause(at: 14)
        mapper.resume(at: 17)
        #expect(seconds(&mapper, 17.5) == 2.5)
    }

    @Test("A pause before the origin only counts from the origin on")
    func pauseBeforeOrigin() {
        var mapper = CameraTimestampMapper()
        mapper.pause(at: 1)
        mapper.resume(at: 2)
        mapper.pause(at: 4)
        mapper.setOrigin(hostTime: 5)
        mapper.resume(at: 6)
        #expect(seconds(&mapper, 7) == 1)
    }

    @Test("Times never repeat or go back")
    func monotonic() {
        var mapper = CameraTimestampMapper()
        mapper.setOrigin(hostTime: 0)
        #expect(seconds(&mapper, 1) == 1)
        #expect(seconds(&mapper, 1) == nil)
        #expect(seconds(&mapper, 0.5) == nil)
        #expect(seconds(&mapper, .nan) == nil)
        #expect(seconds(&mapper, 1.5) == 1.5)
    }
}

@Suite("CameraTrackRecorder", .serialized)
struct CameraTrackRecorderTests {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("capso-camera-\(UUID().uuidString).mov")
    }

    private func makeFrame(width: Int = 320, height: Int = 180) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try #require(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 0x80, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        return frame
    }

    /// Feeds frames at 30 fps, slowly enough for the real-time encoder to accept all of them.
    private func feed(_ recorder: CameraTrackRecorder, _ frames: Range<Int>, width: Int = 320, height: Int = 180) async throws {
        for index in frames {
            recorder.append(try makeFrame(width: width, height: height), hostTime: 100 + Double(index) / 30)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func frameTimes(of url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var times: [Double] = []
        while let buffer = output.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(buffer) != nil {
                times.append(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
            }
        }
        return times
    }

    @Test("The camera track can be read across edits without frame reordering")
    func noFrameReordering() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = CameraTrackRecorder(url: url)
        recorder.setOrigin(hostTime: 100)
        try await feed(recorder, 0..<60)
        try #require(await recorder.finish() == url)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let reordered = try await track.load(.requiresFrameReordering)
        #expect(!reordered)
    }

    @Test("Frames are written in sync across a pause")
    func recordsAcrossPause() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = CameraTrackRecorder(url: url)

        try await feed(recorder, 0..<10)
        recorder.setOrigin(hostTime: 100 + 9.5 / 30)
        try await feed(recorder, 10..<40)
        recorder.pause(at: 100 + 39.5 / 30)
        try await feed(recorder, 40..<70)
        recorder.resume(at: 100 + 69.5 / 30)
        try await feed(recorder, 70..<100)

        #expect(await recorder.finish() == url)
        let times = try await frameTimes(of: url)
        // The frame waiting when the origin was set, then 30 before and 30 after the pause.
        #expect(times.count == 61)
        #expect(times.first == 0)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 > $0 && $1 - $0 < 0.04 }, "\(times)")
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        #expect(abs(duration - 2) < 0.05, "\(duration)")
    }

    @Test("The video starts at zero even if the camera's first frame is late")
    func lateFirstFrame() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = CameraTrackRecorder(url: url)
        recorder.setOrigin(hostTime: 100)
        try await feed(recorder, 15..<30)

        #expect(await recorder.finish() == url)
        let times = try await frameTimes(of: url)
        #expect(times.count == 15)
        #expect(times.first == 0)
        #expect(abs(times[1] - 16.0 / 30) < 0.01)
    }

    @Test("A frame landing right on the origin after an early frame does not fail with a duplicate zero PTS")
    func frameOnOriginAfterEarlyFrame() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = CameraTrackRecorder(url: url)

        recorder.append(try makeFrame(), hostTime: 99.9)
        recorder.setOrigin(hostTime: 100.0)
        // Exact same hostTime as origin would compute PTS == 0.
        recorder.append(try makeFrame(), hostTime: 100.0)
        try await Task.sleep(for: .milliseconds(5))
        recorder.append(try makeFrame(), hostTime: 100.0 + 1.0 / 30)
        try await Task.sleep(for: .milliseconds(5))

        #expect(await recorder.finish() == url)
        let times = try await frameTimes(of: url)
        #expect(times.count == 2)
        #expect(times.first == 0)
        #expect(abs(times[1] - 1.0 / 30) < 0.01)
    }

    @Test("Odd frame sizes are rounded to even ones")
    func oddSize() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = CameraTrackRecorder(url: url)
        recorder.setOrigin(hostTime: 100)
        try await feed(recorder, 0..<3, width: 321, height: 241)
        #expect(await recorder.finish() == url)
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.naturalSize) == CGSize(width: 320, height: 240))
    }

    @Test("A recording without frames leaves no file", arguments: [false, true])
    func nothingWritten(receivesEarlyFrames: Bool) async throws {
        let url = temporaryURL()
        let recorder = CameraTrackRecorder(url: url)
        if receivesEarlyFrames { try await feed(recorder, 0..<3) }
        #expect(await recorder.finish() == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("The manager returns nothing unless frames arrived, and discarding deletes the file")
    @MainActor
    func manager() async throws {
        let manager = CameraManager()
        #expect(await manager.stopRecording() == nil)
        manager.startRecording(to: temporaryURL())
        manager.setRecordingOrigin(hostTime: 1)
        #expect(await manager.stopRecording() == nil)

        let url = temporaryURL()
        let recorder = CameraTrackRecorder(url: url)
        recorder.setOrigin(hostTime: 100)
        try await feed(recorder, 0..<3)
        #expect(FileManager.default.fileExists(atPath: url.path))
        recorder.discard()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try await feed(recorder, 3..<5)
        #expect(await recorder.finish() == nil)
    }

    @Test("Sample buffers on the host clock keep their times")
    func sampleBuffers() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let host = CMClockGetHostTimeClock()
        let recorder = CameraTrackRecorder(url: url)
        let start = CMClockGetTime(host)
        recorder.setOrigin(hostTime: start.seconds)
        for index in 0..<3 {
            var format: CMVideoFormatDescription?
            let frame = try makeFrame()
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: frame, formatDescriptionOut: &format)
            var timing = CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: start + CMTime(value: CMTimeValue(index), timescale: 30),
                decodeTimeStamp: .invalid
            )
            var sample: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: nil, imageBuffer: frame, formatDescription: try #require(format),
                sampleTiming: &timing, sampleBufferOut: &sample
            )
            recorder.append(try #require(sample), clock: index == 1 ? nil : host)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await recorder.finish() == url)
        let times = try await frameTimes(of: url)
        #expect(times.count == 3)
        #expect(zip(times, [0, 1.0 / 30, 2.0 / 30]).allSatisfy { abs($0 - $1) < 0.01 }, "\(times)")
    }
}
