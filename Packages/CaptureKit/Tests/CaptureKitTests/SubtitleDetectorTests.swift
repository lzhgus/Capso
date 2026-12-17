import CaptureKit
import Testing

@Suite("Automatic subtitle capture")
struct SubtitleDetectorTests {
    @Test("Skips the first frame, OCR spacing changes, empty intervals and duplicate samples")
    func changes() {
        var detector = SubtitleDetector(previous: "今天我们去看海。")
        let readings = [
            "今天 我们 去看海", "今天我们去看海。", "  ", "…", "风从远处吹来",
            "风从远处\n吹来", "", "风从远处吹来", "天边亮起了灯", "今天我们去看海。"
        ]
        #expect(readings.indices.filter { detector.accepts(readings[$0]) } == [4, 8, 9])
    }
}
