import AVFoundation

/// Names written to a recording's audio tracks so an editor can tell them apart.
enum RecordingAudioTrackMetadata: String, CaseIterable {
    case systemAudio = "System Audio"
    case microphone = "Microphone"

    var items: [AVMetadataItem] {
        let item = AVMutableMetadataItem()
        item.keySpace = .common
        item.key = AVMetadataKey.commonKeyTitle as NSString
        item.value = rawValue as NSString
        return [item]
    }
}
