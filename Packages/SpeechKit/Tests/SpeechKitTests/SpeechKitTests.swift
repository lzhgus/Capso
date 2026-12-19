// Packages/SpeechKit/Tests/SpeechKitTests/SpeechKitTests.swift

import EditorKit
import Testing
@testable import SpeechKit

@Suite("SpeechKit")
struct SpeechKitTests {
    @Test("module initializes and bridges EditorKit subtitle models")
    func moduleSmokeTest() {
        #expect(SpeechKitInfo.moduleName == "SpeechKit")
        let cue = SubtitleCue(startTime: 0, endTime: 1.5, primaryText: "Hello")
        #expect(cue.duration == 1.5)
    }
}
