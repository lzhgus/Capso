import AppKit
import Foundation
import OCRKit
import SharedKit
import TranslationKit
import XCTest
@testable import Capso

@MainActor
final class TranslationResultUXTests: XCTestCase {
    func testOCRCopyCountUsesLocalizedPluralForms() throws {
        for (code, count, expected) in [
            ("en", 1, "Copied 1 character"), ("en", 2, "Copied 2 characters"),
            ("zh-Hans", 12, "已复制 12 个字符"), ("ja", 1, "1文字をコピーしました"),
            ("ru", 1, "Скопирован 1 символ"), ("ru", 2, "Скопировано 2 символа"),
            ("ru", 5, "Скопировано 5 символов"), ("ru", 21, "Скопирован 21 символ")
        ] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: code, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            XCTAssertEqual(OCRCoordinator.copiedCharacters(count, bundle: bundle, locale: Locale(identifier: code)), expected)
        }
    }

    func testTranslationAndOCRMessagesArePresentInEveryLanguage() throws {
        let keys = [
            "Translation Settings…", "Original (click to edit)", "Translates automatically after edits",
            "Second Language", "Used when the original is already in the target language.",
            "TRANSLATION", "No text detected", "OCR: %@", "OCR failed: %@", "Translation: %@",
            "No selected text found", "Allow Accessibility to translate selected text", "No text to translate",
            "Source is already %@. Change target via the language pill above.",
            "Translation returned no results. Try changing the target language.",
            "Translation provider API key is missing.", "Translation provider endpoint is invalid.",
            "Translation provider returned an unreadable response.", "Translation provider returned too much data.",
            "Translation provider returned HTTP %@.", "Translation provider returned HTTP %@: %@",
            "Online translation is disabled in Offline Mode.", "Example Window", "8-character random text"
        ]
        for language in InterfaceLanguage.options {
            let url = try XCTUnwrap(Bundle.main.resourceURL)
                .appendingPathComponent("\(language.code).lproj/Localizable.strings")
            let strings = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
            for key in keys {
                let value = try XCTUnwrap(strings[key], "\(language.code): \(key)")
                XCTAssertFalse(value.isEmpty)
                XCTAssertEqual(value.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count)
            }
            if language.code == "zh-Hans" {
                XCTAssertEqual(strings["TRANSLATION"], "翻译")
                XCTAssertEqual(strings["No text detected"], "未检测到文字")
            }
        }
    }

    func testCancelledProviderRequestDoesNotProduceVisibleFailure() {
        XCTAssertNil(TranslationResultView.visibleFailureMessage(for: CancellationError()))
        XCTAssertNil(TranslationResultView.visibleFailureMessage(for: URLError(.cancelled)))
    }

    func testNonCancellationErrorProducesVisibleFailure() {
        let error = URLError(.notConnectedToInternet)

        XCTAssertEqual(
            TranslationResultView.visibleFailureMessage(for: error),
            error.localizedDescription
        )
    }

    func testShortTranslationUsesCompactCardHeight() {
        XCTAssertLessThan(TranslationResultWindow.preferredHeight(for: "Hello"), 400)
    }

    func testLongTranslationCapsAtScrollableCardHeight() {
        let longText = String(repeating: "A sentence that needs translation. ", count: 100)

        XCTAssertEqual(TranslationResultWindow.preferredHeight(for: longText), 520)
    }

    func testExpandedEditorGrowsCardAndBoundsLongText() {
        let compact = TranslationResultWindow.preferredHeight(for: "Hello")
        let expanded = TranslationResultWindow.preferredHeight(for: "Hello", original: "你好")
        XCTAssertGreaterThan(expanded, compact)
        XCTAssertGreaterThan(TranslationResultWindow.preferredHeight(
            for: "Hello", original: String(repeating: "长文字", count: 200)
        ), expanded)
        let visible = NSRect(x: -1440, y: 20, width: 1440, height: 400)
        let frame = NSRect(x: -120, y: -50, width: 420, height: 520)
        XCTAssertTrue(visible.contains(TranslationResultWindow.clamped(frame, to: visible)))
    }

    func testProviderMenuLoadsOnlyOnOpenAndDoesNotChangeTheDefault() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        var reads = 0
        let providers = TranslationProviders(settings: settings, policy: NetworkPolicy(isOffline: false)) { provider in
            reads += 1
            return provider == .deepL ? "fake-key" : nil
        }
        var selection: TranslationProviderKind?
        let button = TranslationProviderButton(
            providers: providers, pick: { selection = $0 }, openSettings: {}, tracking: { _ in }
        )
        button.current = .apple
        XCTAssertEqual(button.title, String(localized: "Apple Translation"))
        try attachButton(button, name: "Apple")
        XCTAssertEqual(reads, 0)

        let menu = try XCTUnwrap(button.menu)
        for expected in [TranslationProviderKind.apple, .deepL, .apple] {
            let before = reads
            checkProviderMenu(button, providers: [.apple, .deepL], current: expected)
            XCTAssertGreaterThan(reads, before)
            let after = reads
            let next: TranslationProviderKind = expected == .apple ? .deepL : .apple
            let index = try XCTUnwrap(menu.items.firstIndex { ($0.representedObject as? String) == next.rawValue })
            menu.performActionForItem(at: index)
            XCTAssertEqual(selection, next)
            XCTAssertEqual(button.title, NSLocalizedString(next.displayName, comment: ""))
            XCTAssertEqual(reads, after)
        }
        try attachButton(button, name: "DeepL")
        XCTAssertEqual(settings.translationProvider, .apple)
    }

    func testProviderMenuKeepsAppleVisibleWhenOfflineOrWithoutKeys() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for offline in [true, false] {
            let providers = TranslationProviders(
                settings: AppSettings(defaults: defaults), policy: NetworkPolicy(isOffline: offline)
            ) { _ in
                XCTAssertFalse(offline, "Offline menus must not consult the keychain")
                return nil
            }
            var openedSettings = false
            let button = TranslationProviderButton(
                providers: providers, pick: { _ in }, openSettings: { openedSettings = true }, tracking: { _ in }
            )
            checkProviderMenu(button, providers: [.apple], current: .apple)
            checkProviderMenu(button, providers: [.apple], current: .apple)
            let menu = try XCTUnwrap(button.menu)
            menu.performActionForItem(at: menu.numberOfItems - 1)
            XCTAssertTrue(openedSettings)
        }
    }

    private func checkProviderMenu(
        _ button: TranslationProviderButton, providers: [TranslationProviderKind], current: TranslationProviderKind
    ) {
        NotificationCenter.default.post(name: NSPopUpButton.willPopUpNotification, object: button)
        let title = NSLocalizedString(current.displayName, comment: "")
        XCTAssertEqual(button.title, title)
        XCTAssertEqual(button.itemArray.first?.title, title)
        XCTAssertNil(button.itemArray.first?.representedObject)
        // AppKit reserves item zero for the pull-down title during tracking.
        let visible = button.itemArray.dropFirst().filter { !$0.isHidden }
        XCTAssertEqual(visible.compactMap { $0.representedObject as? String }, providers.map(\.rawValue))
        XCTAssertEqual(visible.filter { $0.state == .on }.map(\.title), [title])
        XCTAssertEqual(visible.dropLast(2).map(\.title), providers.map { NSLocalizedString($0.displayName, comment: "") })
        XCTAssertTrue(visible.dropLast().last?.isSeparatorItem == true)
        XCTAssertEqual(visible.last?.title, String(localized: "Translation Settings…"))
        if let menu = button.menu { button.menuDidClose(menu) }
    }

    private func attachButton(_ button: TranslationProviderButton, name: String) throws {
        button.sizeToFit()
        let bounds = button.bounds.insetBy(dx: -8, dy: -8)
        let host = NSView(frame: NSRect(origin: .zero, size: bounds.size))
        host.appearance = NSAppearance(named: .aqua)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.white.cgColor
        host.addSubview(button)
        defer { button.removeFromSuperview() }
        button.setFrameOrigin(NSPoint(x: 8, y: 8))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "TranslationProvider-\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCopyUsesSelectionOnlyWhenOriginalHasOne() {
        let editor = OriginalTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 80))
        editor.string = "🌍你好"
        editor.setSelectedRange(NSRange(location: 2, length: 2))
        XCTAssertEqual(TranslationResultWindow.copyContent(responder: editor, translation: "Hello"), "你好")
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertEqual(TranslationResultWindow.copyContent(responder: editor, translation: "Hello"), "Hello")
        XCTAssertEqual(TranslationResultWindow.copyContent(responder: nil, translation: "Hello"), "Hello")
    }

    func testOriginalEditorReportsCompositionAndCommit() {
        let editor = OriginalTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 80))
        var changes: [(String, Bool)] = []
        editor.onChange = { changes.append(($0, $1)) }
        let current = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: current)
        XCTAssertEqual(changes.last?.1, true)
        editor.insertText("你", replacementRange: current)
        XCTAssertEqual(changes.last?.0, "你")
        XCTAssertEqual(changes.last?.1, false)
    }

    func testEditingSuspendsDismissUntilEditingEnds() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var closed = false
        window.onClose = { closed = true }
        window.translationDidComplete()
        window.setInteracting(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(closed)
        window.setInteracting(false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(closed)
    }

    func testRecognizingFeedbackAppearsBeforeTranslationResult() {
        let window = makeWindow(autoDismissDelay: 1)
        defer { window.close() }

        window.showRecognizing()

        XCTAssertTrue(window.isVisible)
        XCTAssertNotNil(window.contentView)
        XCTAssertLessThan(window.frame.height, 400)
    }

    func testAutoDismissWaitsUntilTranslationCompletes() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var didRequestClose = false
        window.onClose = { didRequestClose = true }
        window.showRecognizing()

        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(didRequestClose)

        window.translationDidComplete()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(didRequestClose)
    }

    func testPinCancelsPendingAutoDismiss() {
        let window = makeWindow(autoDismissDelay: 0.05)
        defer { window.close() }
        var didRequestClose = false
        window.onClose = { didRequestClose = true }
        window.translationDidComplete()

        window.setPinned(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(didRequestClose)
    }

    func testStartingNewTranslationInvalidatesPreviousRequest() {
        var generation = TranslationRequestGeneration()
        let first = generation.begin()
        let second = generation.begin()

        XCTAssertFalse(generation.isCurrent(first))
        XCTAssertTrue(generation.isCurrent(second))

        generation.invalidate()

        XCTAssertFalse(generation.isCurrent(second))
    }

    func testResultResizePreservesDraggedCardTopEdge() {
        let lastProgrammaticFrame = NSRect(x: 100, y: 100, width: 420, height: 160)
        let draggedFrame = NSRect(x: 300, y: 400, width: 420, height: 160)
        let preferredFrame = NSRect(x: 120, y: 80, width: 420, height: 360)

        let resized = TranslationResultWindow.frameAfterResize(
            currentFrame: draggedFrame,
            lastProgrammaticFrame: lastProgrammaticFrame,
            preferredFrame: preferredFrame
        )

        XCTAssertEqual(resized.minX, draggedFrame.minX)
        XCTAssertEqual(resized.maxY, draggedFrame.maxY)
        XCTAssertEqual(resized.size, preferredFrame.size)
    }

    func testResultResizeUsesPreferredFrameWhenCardWasNotDragged() {
        let currentFrame = NSRect(x: 100, y: 100, width: 420, height: 160)
        let preferredFrame = NSRect(x: 120, y: 80, width: 420, height: 360)

        XCTAssertEqual(
            TranslationResultWindow.frameAfterResize(
                currentFrame: currentFrame,
                lastProgrammaticFrame: currentFrame,
                preferredFrame: preferredFrame
            ),
            preferredFrame
        )
    }

    private func makeWindow(autoDismissDelay: TimeInterval) -> TranslationResultWindow {
        let suiteName = "TranslationResultUXTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        settings.translationAutoDismiss = .afterDelay
        settings.translationAutoDismissDelay = autoDismissDelay

        return TranslationResultWindow(
            settings: settings,
            anchor: nil,
            anchorScreen: NSScreen.main
        )
    }
}
