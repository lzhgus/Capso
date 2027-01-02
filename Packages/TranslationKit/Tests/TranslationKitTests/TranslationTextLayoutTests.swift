import CoreGraphics
import Foundation
import Testing
@testable import TranslationKit

@Suite("Translation text layout")
struct TranslationTextLayoutTests {
    @Test("Visual line wraps stay in one paragraph while larger gaps start a new paragraph")
    func preservesVisualParagraphs() {
        let regions = [
            region("A readable translation", x: 20, y: 10, width: 180),
            region("should keep its context.", x: 20, y: 34, width: 170),
            region("A second paragraph stays separate.", x: 20, y: 82, width: 230),
        ]

        #expect(TranslationTextLayout.compose(regions) == "A readable translation should keep its context.\n\nA second paragraph stays separate.")
    }

    @Test("CJK visual line wraps do not gain spaces")
    func joinsCJKWithoutSpaces() {
        let regions = [
            region("翻译结果应该保持", x: 10, y: 10, width: 140),
            region("自然的中文阅读节奏。", x: 10, y: 34, width: 160),
        ]

        #expect(TranslationTextLayout.compose(regions) == "翻译结果应该保持自然的中文阅读节奏。")
    }

    @Test("List items and code-like lines keep their line breaks")
    func preservesStructuredLines() {
        let regions = [
            region("• First item", x: 10, y: 10, width: 100),
            region("• Second item", x: 10, y: 34, width: 110),
            region("let value = 42", x: 10, y: 80, width: 120),
            region("print(value)", x: 30, y: 104, width: 90),
        ]

        #expect(TranslationTextLayout.compose(regions) == "• First item\n• Second item\n\nlet value = 42\nprint(value)")
    }

    @Test("Separated columns are never flattened into one sentence")
    func separatesColumnsOnTheSameRow() {
        let regions = [
            region("Left column", x: 10, y: 10, width: 100),
            region("Right column", x: 360, y: 10, width: 110),
        ]

        #expect(TranslationTextLayout.compose(regions) == "Left column\n\nRight column")
    }

    @Test("Multi-line columns read top-to-bottom instead of interleaving by row")
    func ordersMultiLineColumns() {
        let regions = [
            region("Left one", x: 10, y: 10, width: 100),
            region("Right one", x: 360, y: 10, width: 110),
            region("Left two", x: 10, y: 34, width: 100),
            region("Right two", x: 360, y: 34, width: 110),
        ]

        #expect(TranslationTextLayout.compose(regions) == "Left one Left two\n\nRight one Right two")
    }

    @Test("Indented code keeps indentation and explicit lines")
    func preservesCodeIndentation() {
        let regions = [
            region("func run() {", x: 10, y: 10, width: 100),
            region("    continuation()", x: 30, y: 34, width: 140),
            region("}", x: 10, y: 58, width: 10),
        ]

        #expect(TranslationTextLayout.compose(regions) == "func run() {\n    continuation()\n}")
    }

    @Test("Chinese numbered lists keep item boundaries")
    func preservesChineseNumberedLists() {
        let regions = [
            region("1、第一项", x: 10, y: 10, width: 80),
            region("2、第二项", x: 10, y: 34, width: 80),
        ]

        #expect(TranslationTextLayout.compose(regions) == "1、第一项\n2、第二项")
    }

    @Test("Text without OCR geometry keeps explicit line breaks")
    func preservesTextOnlyInput() {
        let regions = [
            TranslationTextLine(text: "First line\n\nSecond line", frame: .zero),
        ]

        #expect(TranslationTextLayout.compose(regions) == "First line\n\nSecond line")
    }

    private func lines(_ texts: [String]) -> [TranslationTextLine] {
        texts.enumerated().map { i, text in
            region(text, x: 0, y: CGFloat(i * 10), width: CGFloat(text.count * 5), height: 8)
        }
    }

    @Test func menusAndTerminalOutputStaySeparate() {
        for labels in [["Open", "Save As…", "Settings", "Quit"], ["显示", "声音", "通知"],
                       ["$ git status", "On branch main", "$ pwd", "/tmp/project"]] {
            #expect(TranslationTextLayout.compose(lines(labels)) == labels.joined(separator: "\n"))
        }
    }

    @Test func recoversMissingCodeIndentation() {
        let input = [
            region("func run() {", x: 10, y: 0, width: 120),
            region("doWork()", x: 50, y: 24, width: 80),
            region("}", x: 10, y: 48, width: 10),
        ]
        #expect(TranslationTextLayout.compose(input) == "func run() {\n    doWork()\n}")
    }

    @Test func keepsCodeWhenVisionMisreadsDelimitersAndDropsBraces() {
        for call in ["board.clearContents ()", "board. clearContents)", "board.clearContents (]"] {
            let input = [
                region("func copy(_ text: String) {", x: 0, y: 0, width: 270),
                region("let board = NSPasteboard.general", x: 40, y: 24, width: 320),
                region(call, x: 40, y: 48, width: 210),
                region("if text. isEmpty {", x: 40, y: 96, width: 170),
                region("return", x: 80, y: 120, width: 60),
                region("board.setString(text, forType: .string)", x: 40, y: 168, width: 390)
            ]
            let result = TranslationTextLayout.tidy(input)
            #expect(result.keptOriginalLines)
            #expect(result.text == """
            func copy(_ text: String) {
                let board = NSPasteboard.general
                \(call)

                if text. isEmpty {
                    return
                board.setString(text, forType: .string)
            """)
        }
    }

    @Test func shortControlFlowFragmentsSupportDamagedCode() {
        let input = [
            region("def check(value) 1", x: 0, y: 0, width: 180),
            region("if ready", x: 40, y: 24, width: 80),
            region("return", x: 80, y: 48, width: 60),
            region("else", x: 40, y: 72, width: 40),
            region("end", x: 0, y: 96, width: 30)
        ]
        #expect(TranslationTextLayout.tidy(input).isCode)
        #expect(TranslationTextLayout.compose(input) == "def check(value) 1\n    if ready\n        return\n    else\nend")
    }

    @Test func splitStatementUsesOnlyTheFirstBoxForIndentation() {
        let input = [
            region("import os", x: 23.92, y: 27.53, width: 82.15, height: 14.94),
            region("def read_", x: 23.83, y: 69.14, width: 78.33, height: 17.72),
            region("_name(path) :", x: 95.68, y: 69.76, width: 108.56, height: 18.43),
            region("if not path:", x: 59.74, y: 91.84, width: 108.54, height: 17.06),
            region("return", x: 93.97, y: 115.86, width: 58.06, height: 12.28),
            region("else:", x: 59.62, y: 137.22, width: 46.7, height: 14.61),
            region("print (os.path.basename(path))", x: 95.89, y: 157.49, width: 262.23, height: 19.01)
        ]
        // Both underscores belong to Vision's output. Keep the source spans intact.
        let result = TranslationTextLayout.tidy(input)
        #expect(result.text == """
        import os

        def read__name(path) :
            if not path:
                return
            else:
                print (os.path.basename(path))
        """)
        for span in result.spans {
            #expect((result.text as NSString).substring(with: span.range) == input[span.source].text)
        }
    }

    @Test func memberCallsTolerateSpacingWithoutTreatingAnnotationsAsCalls() {
        #expect(TranslationTextLayout.tidy(lines(["cache . flush ()", "cache.save (value)"])).isCode)
        #expect(!TranslationTextLayout.tidy(lines(["Total (USD)", "Cost (monthly)"])).isCode)
        #expect(!TranslationTextLayout.tidy(lines(["请调用 print(value)", "接下来调用 save(value)"])).isCode)
    }

    @Test func sparseShortcutDoesNotCreateAMenuParagraph() {
        let input = [
            region("New Window", x: 24, y: 30, width: 90),
            region("Open File...", x: 24, y: 58, width: 80),
            region("म भ मै", x: 248, y: 56, width: 39),
            region("Save", x: 24, y: 86, width: 35),
            region("Export as PDF...", x: 24, y: 112, width: 125)
        ]
        #expect(TranslationTextLayout.compose(input) == "New Window\nOpen File...\tम भ मै\nSave\nExport as PDF...")
    }

    @Test func joinsSmallMixedTextAndEastAsianScripts() {
        #expect(TranslationTextLayout.compose(lines(["用 Swift 写出的应用，", "也能支持多种语言。"])) == "用 Swift 写出的应用，也能支持多种语言。")
        #expect(TranslationTextLayout.compose(lines(["日本語の文章を", "読みやすくする。"])) == "日本語の文章を読みやすくする。")
        #expect(TranslationTextLayout.compose(lines(["한국어 문장을", "번역합니다."])) == "한국어 문장을 번역합니다.")
    }

    @Test func hardAndSoftHyphens() {
        for (left, right, expected) in [
            ("A well-", "known writer.", "A well-known writer."),
            ("A new applica-", "tion is ready.", "A new application is ready."),
            ("An inter\u{ad}", "national pro\u{ad}ject.", "An international project."),
            ("A value of -", "Two units.", "A value of - Two units."),
        ] {
            #expect(TranslationTextLayout.compose(lines([left, right])) == expected)
        }
    }

    @Test func listsKeepBoundaries() {
        let input = ["1. Download", "2) Install", "• Open the file", "• Save"]
        #expect(TranslationTextLayout.compose(lines(input)) == input.joined(separator: "\n"))
    }

    @Test func sparseSpacingEvidenceDoesNotSplitProse() {
        let input = [
            region("A paragraph with wide spacing", x: 0, y: 0, width: 240, height: 11),
            region("should not be split because", x: 0, y: 23, width: 240, height: 14),
            region("one line was taller.", x: 0, y: 61, width: 160, height: 10)
        ]
        #expect(TranslationTextLayout.compose(input) == "A paragraph with wide spacing should not be split because one line was taller.")
        #expect(TranslationTextLayout.compose([input[0], input[2]]) == "A paragraph with wide spacing one line was taller.")
    }

    @Test func roomForTheFollowingWordDeterminesIntentionalBreaks() {
        let input = [
            region("Opening remarks", x: 0, y: 0, width: 100),
            region("A long line with room for", x: 0, y: 25, width: 250),
            region("many words before", x: 0, y: 50, width: 184),
            region("internationalization.", x: 0, y: 75, width: 150)
        ]
        #expect(TranslationTextLayout.compose(input) == "Opening remarks\nA long line with room for many words before internationalization.")
    }

    @Test func wrappedItemEndsAtTheFollowingMarkerEvenAfterAGap() {
        let input = [
            region("1. A wrapped item with", x: 0, y: 0, width: 210),
            region("a continuation", x: 20, y: 24, width: 105),
            region("2. Another item", x: 0, y: 68, width: 150),
            region("3. Last item", x: 0, y: 92, width: 120),
        ]
        #expect(TranslationTextLayout.compose(input) == "1. A wrapped item with a continuation\n2. Another item\n3. Last item")
    }

    @Test func narrowAlignedProseStillReadsByColumn() {
        let input = [
            region("A line of tightly set text", x: 0, y: 0, width: 180),
            region("A separate body of text", x: 230, y: 0, width: 180),
            region("continues on the next", x: 0, y: 24, width: 180),
            region("continues in the second", x: 230, y: 24, width: 180),
            region("line.", x: 0, y: 48, width: 40),
            region("column.", x: 230, y: 48, width: 70),
        ]
        #expect(TranslationTextLayout.compose(input) == "A line of tightly set text continues on the next line.\n\nA separate body of text continues in the second column.")
    }

    @Test func unrelatedLinesNeverFlowAcrossAGutter() {
        let left = region("A line reaching the edge of its own pane", x: 0, y: 0, width: 300)
        for x: CGFloat in [295, 350] {
            let right = region("and another independent label", x: x, y: 24, width: 180)
            #expect(TranslationTextLayout.compose([right, left]) == left.text + "\n" + right.text)
        }
    }

    @Test func oneColumnOfSentencesDoesNotSplitATable() {
        let rows = [
            ["ID", "Status", "Notes"],
            ["101", "Ready", "Meet at the gate,"],
            ["102", "Waiting", "wait for a call"],
            ["103", "Done", "then go."]
        ]
        let input = rows.enumerated().flatMap { row, cells in
            cells.enumerated().map { column, text in
                region(text, x: CGFloat(column * 180), y: CGFloat(row * 28), width: CGFloat(text.count * 8))
            }
        }
        #expect(TranslationTextLayout.compose(input) == rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"))
    }

    @Test func narrowPanesKeepRightAlignedContinuationsAndMidSentenceCommas() {
        let input = [
            region("Steps", x: 0, y: 0, width: 52),
            region("To begin,", x: 0, y: 25, width: 110),
            region("tap here.", x: 0, y: 50, width: 88),
            region("A line aligned right", x: 200, y: 0, width: 180),
            region("ends here.", x: 300, y: 25, width: 80)
        ]
        #expect(TranslationTextLayout.compose(input) == "Steps\nTo begin, tap here.\n\nA line aligned right ends here.")
    }

    @Test func aHangingIndentCanContinueWithinTheSameColumn() {
        let lines = [
            region("A paragraph with a hanging indent", x: 20, y: 0, width: 320),
            region("continues here.", x: 68, y: 26, width: 145)
        ]
        #expect(TranslationTextLayout.compose(lines) == "A paragraph with a hanging indent continues here.")
    }

    @Test func staggeredColumnsDoNotRequireAlignedBaselines() {
        let input = [
            region("First column wraps", x: 0, y: 0, width: 185),
            region("The right column", x: 230, y: 14, width: 185),
            region("onto another line.", x: 0, y: 28, width: 160),
            region("has its own rhythm.", x: 230, y: 42, width: 170)
        ]
        #expect(TranslationTextLayout.compose(input) == "First column wraps onto another line.\n\nThe right column has its own rhythm.")
    }

    @Test func rightAlignedMessagesAboveLeftAlignedOnesKeepChronologicalOrder() {
        let input = [
            region("The original question", x: 300, y: 0, width: 200),
            region("ends here.", x: 300, y: 25, width: 120),
            region("An answer comes", x: 0, y: 90, width: 190),
            region("afterwards.", x: 0, y: 115, width: 100)
        ]
        #expect(TranslationTextLayout.compose(input) == "The original question ends here.\n\nAn answer comes afterwards.")
    }

    @Test func threeShortMessagesAlternateWithoutAnEmptyRow() {
        let input = [
            region("Ready?", x: 270, y: 0, width: 70),
            region("Yes", x: 20, y: 30, width: 40),
            region("Let's go", x: 250, y: 60, width: 90)
        ]
        #expect(TranslationTextLayout.compose(input) == "Ready?\n\nYes\n\nLet's go")
    }

    @Test func singleBadgeStaysInSidebar() {
        let input = [
            region("Inbox", x: 0, y: 0, width: 60),
            region("12", x: 145, y: 0, width: 20),
            region("Sent", x: 0, y: 30, width: 40),
            region("Trash", x: 0, y: 60, width: 45),
            region("A message from the team", x: 200, y: 2, width: 300),
            region("continues here.", x: 200, y: 26, width: 170)
        ]
        #expect(TranslationTextLayout.compose(input) == "Inbox\t12\nSent\nTrash\n\nA message from the team continues here.")
        #expect(TranslationTextLayout.compose(Array(input.prefix(2))) == "Inbox\t12")
        let kept = TranslationTextLayout.tidy(input, keepLineBreaks: true)
        #expect(kept.text == "Inbox\t12\nSent\nTrash\nA message from the team\ncontinues here.")
    }

    private func region(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat = 20
    ) -> TranslationTextLine {
        TranslationTextLine(
            text: text,
            frame: CGRect(x: x, y: y, width: width, height: height)
        )
    }
}

@Suite("Translation text blocks")
struct TranslationTextBlockParserTests {
    @Test("Plain lines keep explicit breaks instead of becoming one dense sentence")
    func keepsPlainLineBreaks() {
        #expect(
            TranslationTextBlockParser.parse("First line\nSecond line") == [
                .paragraph("First line\nSecond line"),
            ]
        )
    }

    @Test("Bulleted and numbered lines remain semantic lists")
    func parsesLists() {
        #expect(
            TranslationTextBlockParser.parse("• Alpha\n• Beta\n\n1. One\n2. Two") == [
                .bulletList(["Alpha", "Beta"]),
                .numberedList([
                    NumberedTranslationItem(number: 1, text: "One"),
                    NumberedTranslationItem(number: 2, text: "Two"),
                ]),
            ]
        )
    }
}
