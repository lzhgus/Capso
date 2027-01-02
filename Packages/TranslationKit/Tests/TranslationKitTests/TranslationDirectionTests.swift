import Testing
@testable import TranslationKit

struct TranslationDirectionTests {
    @Test(arguments: [
        "用 Swift 写 macOS 应用",
        "请打开 Settings 里的 Translation 页面",
        "我们把 TranslationCoordinator 改了一下",
        "这个 PR 合并之后再发 Release",
        "在 GitHub Actions 里跑 CI",
        "Claude Code 怎么用？",
        "下载 Xcode",
        "在GitHub上看PullRequest",
        "请用USB-C连接显示器",
        "查看 VeryLongIdentifier 的内容"
    ])
    func chineseWithForeignTerms(_ text: String) {
        let direction = TranslationDirection(text: text, target: "zh-Hans", second: "en")
        #expect(direction.source == "zh-Hans")
        #expect(direction.target == "en")
    }

    @Test(arguments: [
        "Press 确定",
        "Open 设置 and select 高级",
        "Choose 确定 or 取消",
        "The word 你好 means hello",
        "Tap 设置 to open Settings",
        "Click 保存更改 to continue.",
        "Choose 另存为 from the File menu.",
        "Press「取消」to go back, then select 确定.",
        "Please click重新开始to continue."
    ])
    func englishWithChineseLabels(_ text: String) {
        let direction = TranslationDirection(text: text, target: "en", second: "zh-Hans")
        #expect(direction.source == "en")
        #expect(direction.target == "zh-Hans")
        #expect(TranslationDirection(text: text, target: "zh-Hans", second: "en").target == "zh-Hans")
    }

    @Test func inlineCodeCommentDoesNotReverseDirection() {
        let direction = TranslationDirection(text: "let x = 1 // 计算总数", target: "zh-Hans", second: "en")
        #expect(direction.target == "zh-Hans")
    }

    @Test(arguments: [
        ("你好", "zh-Hans", "en", "zh-Hans", "en"),
        ("你好", "zh-Hant", "en", "zh-Hant", "en"),
        ("Cliquez sur 确定 pour continuer.", "fr", "zh-Hans", "fr", "zh-Hans"),
        ("Bitte wählen Sie 保存 aus dem Menü.", "de", "en", "de", "en"),
        ("文件", "zh-Hant", nil, "zh-Hant", "zh-Hant"),
        ("這個軟體可以錄製螢幕", "zh-Hans", "en", "zh-Hant", "zh-Hans"),
        ("这个软件可以录制屏幕", "zh-Hant", "en", "zh-Hans", "zh-Hant"),
        ("下載 Xcode", "zh-Hans", "en", "zh-Hant", "zh-Hans"),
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
