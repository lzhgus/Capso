import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing

/// Creates a bi-planar NV12 video `CMSampleBuffer` for `RecordingWriter` tests.
func makeNV12VideoSampleBuffer(
    width: Int = 160,
    height: Int = 120,
    pts: CMTime,
    duration: CMTime = .invalid,
    dts: CMTime = .invalid,
    lumaFill: Int32 = 16
) throws -> CMSampleBuffer {
    var buffer: CVPixelBuffer?
    let result = CVPixelBufferCreate(
        nil,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
        &buffer
    )
    try #require(result == kCVReturnSuccess)
    let image = try #require(buffer)
    try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    for plane in 0..<CVPixelBufferGetPlaneCount(image) {
        if let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) {
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let planeHeight = CVPixelBufferGetHeightOfPlane(image, plane)
            memset(base, plane == 0 ? lumaFill : 128, bytesPerRow * planeHeight)
        }
    }
    return try CMSampleBuffer(
        imageBuffer: image,
        formatDescription: CMVideoFormatDescription(imageBuffer: image),
        sampleTiming: CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: dts
        )
    )
}

func readTrackPresentationTimestamps(asset: AVAsset, track: AVAssetTrack) throws -> [CMTime] {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        ]
    )
    reader.add(output)
    try #require(reader.startReading())

    var timestamps: [CMTime] = []
    while let sample = output.copyNextSampleBuffer() {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if pts.isValid, !pts.isIndefinite {
            timestamps.append(pts)
        }
    }
    try #require(reader.status == .completed)
    return timestamps
}

func readAudioSampleRanges(asset: AVAsset, track: AVAssetTrack) throws -> [(start: Double, duration: Double)] {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
        ]
    )
    reader.add(output)
    try #require(reader.startReading())

    var ranges: [(start: Double, duration: Double)] = []
    while let sample = output.copyNextSampleBuffer() {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let dur = CMSampleBufferGetDuration(sample)
        if pts.isValid, !pts.isIndefinite, dur.isValid, !dur.isIndefinite {
            ranges.append((start: pts.seconds, duration: dur.seconds))
        }
    }
    try #require(reader.status == .completed)
    return ranges
}

func metadataTitle(
    isolation: isolated (any Actor)? = #isolation,
    in metadata: [AVMetadataItem]
) async throws -> String? {
    try await AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle)
        .first?.load(.stringValue)
}

func audioTrackTitles(
    isolation: isolated (any Actor)? = #isolation,
    of tracks: [AVAssetTrack]
) async throws -> [String?] {
    var titles: [String?] = []
    for track in tracks {
        titles.append(try await metadataTitle(in: track.load(.commonMetadata)))
    }
    return titles
}
