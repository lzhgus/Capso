import Testing
@testable import TranslationKit

struct TranslationDirectionTests {
    @Test(arguments: [
        ("你的试用明天结束", "zh-Hans", "en", "zh-Hans", "en"),
        ("Your trial ends tomorrow.", "zh-Hans", "en", "en", "zh-Hans"),
        ("请在 Mac 上打开 PDF 文件并保存。", "zh-Hans", "en", "zh-Hans", "en"),
        ("Please click 保存 to keep this document.", "en", "ja", "en", "ja"),
        ("明日の予定です", "ja", "en", "ja", "en"),
        ("這裡的檔案將會繼續保留", "zh-Hant", "en", "zh-Hant", "en"),
        ("這裡的檔案將會繼續保留", "zh-Hans", "en", "zh-Hant", "zh-Hans"),
        ("这些文件将继续保留", "zh-Hant", "en", "zh-Hans", "zh-Hant"),
        ("x", "tr", "en", nil, "tr"),
        ("PDF", "fr", "ja", nil, "fr"),
        ("中A", "zh-Hans", "en", nil, "zh-Hans"),
        ("Hello", "en", "fr", "en", "fr"),
        ("https://example.org/a?name=test", "en", "fr", nil, "en"),
        ("123,456.78!", "zh-Hans", "en", nil, "zh-Hans"),
        ("看这里 https://example.org/english", "zh-Hans", "en", "zh-Hans", "en"),
        ("Your trial ends tomorrow.", "en", nil, "en", "en")
    ] as [(String, String, String?, String?, String)])
    func directions(_ row: (String, String, String?, String?, String)) {
        let direction = TranslationDirection(text: row.0, target: row.1, second: row.2)
        #expect(direction.source == row.3)
        #expect(direction.target == row.4)
        #expect(direction.isSameLanguage == (row.3 == row.4))
    }
}
