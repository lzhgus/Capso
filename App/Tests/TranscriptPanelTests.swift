import AppKit
import EditorKit
import XCTest
@testable import Capso

@MainActor
final class TranscriptPanelTests: XCTestCase {
    private func makeEditor(breaks: [Int]? = [2, 3], source: URL = URL(fileURLWithPath: "fixture.mov")) throws -> EditorCoordinator {
        let transcript = try XCTUnwrap(Transcript(
            locale: "en-US", trackIDs: [0], texts: ["A", "🚲", "test", "after", "the", "pause."],
            times: [0, 0.3, 0.35, 0.8, 1, 1.8, 3, 3.6, 3.7, 4, 4.1, 4.7],
            detector: breaks == nil ? nil : 1, breakWords: breaks, breakTimes: breaks == [] ? [] : [1, 1, 2, 3]
        ))
        let project = RecordingProject(
            sourceVideoURL: source, videoDuration: 5, videoSize: .zero,
            recordingAreaSize: .zero, audioTracks: [.init(id: 0, label: "Audio")], transcript: transcript,
            captions: [.init(startTime: 1, endTime: 2, text: "test")]
        )
        return EditorCoordinator(project: project, outputFormat: .mp4)
    }

    private func reader(_ editor: EditorCoordinator, selection: TranscriptSelection) throws -> TranscriptTextView {
        let text = TranscriptTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 360))
        text.configure(editor: editor, selection: selection)
        text.refresh(transcript: try XCTUnwrap(editor.project.transcript), cuts: editor.project.trimRegions)
        return text
    }

    func testRangesAndCopyFollowWordsAndSkipDeletedContent() throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        let selection = TranscriptSelection()
        let text = try reader(editor, selection: selection)
        let content = try XCTUnwrap(text.document)
        XCTAssertEqual(content.spans.count, 4)
        XCTAssertTrue(content.spans[2].isGap)
        XCTAssertEqual(content.index(at: 2), 2)
        XCTAssertEqual(content.index(at: 3), 3)
        XCTAssertEqual(content.index(atCharacter: content.wordRanges[2].location), 1)
        XCTAssertEqual((content.string as NSString).substring(with: content.wordRanges[1]), "🚲")
        text.select(2)
        XCTAssertEqual(editor.currentTime, 2)
        text.toggleCut()
        XCTAssertEqual(editor.project.trimRegions.map(\.duration), [1])
        XCTAssertTrue(text.canRestore)
        text.toggleCut()
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
        text.select(2)
        text.select(1, extending: true)
        XCTAssertEqual(selection.range, 1...2)
        text.toggleCut()
        XCTAssertEqual(editor.project.trimRegions.map(\.duration), [2])
        XCTAssertEqual(text.document?.retainedText(in: 0...3), "A 🚲 after the pause.")
        XCTAssertTrue(text.canRestore)
        XCTAssertEqual(selection.auditionCut(in: editor.project.trimRegions, at: 0)?.startTime, 1)
        text.select(0)
        text.select(3, extending: true)
        text.toggleCut()
        XCTAssertNotNil(selection.message)
        editor.undo()
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
    }

    func testGapAfterImmediateUndoAndFragmentedTimelineCuts() throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        let text = try reader(editor, selection: TranscriptSelection())
        try editor.applyTranscriptEdits([.setText(2, "changed")])
        text.refresh(transcript: try XCTUnwrap(editor.project.transcript), cuts: [])
        editor.undo()
        text.select(2)
        text.toggleCut()
        XCTAssertTrue(text.canRestore)
        XCTAssertEqual(editor.project.trimRegions.map(\.duration), [1])
        text.toggleCut()
        try editor.applyTranscriptEdits([.cut([.init(start: 2, end: 2.3), .init(start: 2.7, end: 3)])])
        XCTAssertTrue(text.canRestore)
        text.toggleCut()
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
    }

    func testNoBreaksAndLegacyDocumentsRemainReadable() throws {
        for breaks: [Int]? in [nil, []] {
            let editor = try makeEditor(breaks: breaks)
            defer { editor.closeEditor() }
            let selection = TranscriptSelection()
            let text = try reader(editor, selection: selection)
            let doc = try XCTUnwrap(text.document)
            XCTAssertFalse(doc.canCut)
            text.select(0, word: 2)
            XCTAssertNil(selection.range)
            XCTAssertEqual(selection.word, 2)
            text.select(doc.spans.count - 1, extending: true)
            XCTAssertNil(selection.range)
            XCTAssertEqual(doc.wordRanges.count, 6)
            XCTAssertTrue(doc.string.contains("pause."))
            XCTAssertEqual(doc.transcript.detector == nil, breaks == nil)
        }
    }

    func testDeleteAndUndoRespectFirstResponderAndMarkedText() throws {
        let editor = try makeEditor()
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close(); editor.closeEditor() }
        let selection = TranscriptSelection()
        let text = try reader(editor, selection: selection)
        window.contentView?.addSubview(text)
        XCTAssertTrue(window.makeFirstResponder(text))
        func key(_ string: String, _ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: string, charactersIgnoringModifiers: string,
                isARepeat: false, keyCode: code))
        }
        let delete = try key("\u{7F}", 51)
        text.select(1)
        XCTAssertTrue(window.performKeyEquivalent(with: delete))
        let cut = try XCTUnwrap(editor.project.trimRegions.first)
        editor.selectedCutRegionID = cut.id
        text.select(3)
        XCTAssertTrue(window.performKeyEquivalent(with: delete))
        XCTAssertEqual(editor.project.trimRegions.count, 2)
        XCTAssertTrue(try window.performKeyEquivalent(with: key("z", 6, flags: .command)))
        XCTAssertEqual(editor.project.trimRegions, [cut])
        text.refresh(transcript: try XCTUnwrap(editor.project.transcript), cuts: [cut])
        text.select(1)
        text.editWord()
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(field.isEditable)
        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                            replacementRange: field.selectedRange())
        let control = try XCTUnwrap(text.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertFalse(text.control(control, textView: field, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(selection.editing)
        field.unmarkText()
        field.deleteBackward(nil)
        XCTAssertEqual(editor.project.trimRegions, [cut])
        field.selectAll(nil)
        field.insertText("change", replacementRange: field.selectedRange())
        XCTAssertTrue(text.control(control, textView: field, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(editor.project.captions.first?.text, "change")
        XCTAssertTrue(editor.project.transcript?.hasCorrections == true)
        editor.undo()
        XCTAssertEqual(editor.project.captions.first?.text, "test")
        XCTAssertFalse(editor.project.transcript?.hasCorrections == true)
        window.makeFirstResponder(nil)
        XCTAssertTrue(window.performKeyEquivalent(with: delete))
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
    }

    func testAccessiblePassagesAndKeyboardSelection() throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        let selection = TranscriptSelection()
        let text = try reader(editor, selection: selection)
        let children = try XCTUnwrap(text.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(children.count, 4)
        let element = children[1]
        XCTAssertTrue(element.accessibilityPerformPress())
        XCTAssertTrue(element.accessibilityLabel()?.contains("test") == true)
        XCTAssertTrue(element.accessibilityLabel()?.contains("0:01") == true)
        text.toggleCut()
        XCTAssertTrue(element.accessibilityLabel()?.contains(String(localized: "Deleted")) == true)
        text.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124
        )))
        XCTAssertEqual(selection.range, 1...2)
    }

    func testAuditionUsesSelectedSeamOrNearestCut() {
        let selection = TranscriptSelection()
        let cuts = [TrimRegion(startTime: 4, endTime: 8), TrimRegion(startTime: 10, endTime: 11),
                    TrimRegion(startTime: 0, endTime: 1)]
        selection.select(1)
        selection.seam = 10
        XCTAssertEqual(selection.auditionCut(in: cuts, at: 5), cuts[1])
        selection.select(nil)
        XCTAssertEqual(selection.auditionCut(in: cuts, at: 5), cuts[0])
        XCTAssertEqual(selection.auditionCut(in: cuts, at: 8.5), cuts[0])
        XCTAssertEqual(selection.auditionCut(in: cuts, at: 9.9), cuts[1])
        XCTAssertNil(selection.auditionCut(in: [], at: 0))
    }

    func testOutsideClickCommitsBeforeDispatchAndReleasesDelete() throws {
        final class Target: NSView {
            var action: (() -> Void)?
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
            override func mouseDown(with event: NSEvent) { action?() }
        }
        let editor = try makeEditor()
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close(); editor.closeEditor() }
        let selection = TranscriptSelection()
        let text = try reader(editor, selection: selection)
        let target = Target(frame: NSRect(x: 400, y: 100, width: 60, height: 40))
        window.contentView?.addSubview(text)
        window.contentView?.addSubview(target)
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        editor.addCut(at: 3)
        text.select(1)
        text.editWord()
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("updated", replacementRange: field.selectedRange())
        var dispatched = false
        target.action = {
            dispatched = true
            XCTAssertFalse(selection.editing)
            XCTAssertEqual(editor.project.captions.first?.text, "updated")
            XCTAssertEqual(editor.project.transcript?.texts[2], "updated")
        }
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: target.convert(NSPoint(x: 10, y: 10), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertTrue((field.delegate as? NSTextField)?.superview === text)
        window.sendEvent(click)
        XCTAssertFalse(selection.editing)
        XCTAssertTrue(dispatched)
        let delete = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{7F}",
            charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51))
        XCTAssertTrue(window.performKeyEquivalent(with: delete))
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = descendant(type, in: child) { return match }
        }
        return nil
    }

    private func openTranscript(in window: RecordingEditorWindow) async throws -> TranscriptTextView {
        window.showCentered()
        for _ in 0..<100 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(window.isKeyWindow)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let tabs = try XCTUnwrap(descendant(NSSegmentedControl.self, in: content))
        tabs.selectedSegment = 1
        XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(10))
            if let text = descendant(TranscriptTextView.self, in: content), text.document != nil { return text }
        }
        return try XCTUnwrap(descendant(TranscriptTextView.self, in: content))
    }

    private func click(_ point: NSPoint, in window: NSWindow, count: Int = 1) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
        }
    }

    private func key(_ code: UInt16, characters: String, in window: NSWindow) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
    }

    func testSpaceTogglesPlaybackFromSelectedTranscript() async throws {
        let source = try await DualAudioFixture.make(durationSeconds: 5)
        defer { try? FileManager.default.removeItem(at: source) }
        for (characters, withCut) in [("", false), (" ", true)] {
            let editor = try makeEditor(source: source)
            if withCut { editor.addCut(at: 3) }
            let window = RecordingEditorWindow(coordinator: editor)
            defer { window.close(); editor.closeEditor() }
            let text = try await openTranscript(in: window)
            let rect = text.bounds(of: try XCTUnwrap(text.document).wordRanges[2])
            try click(text.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: window)
            XCTAssertTrue(window.firstResponder === text)
            XCTAssertEqual(editor.currentTime, 1)
            try key(49, characters: characters, in: window)
            for _ in 0..<200 where editor.pendingPlay != nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(editor.isPlaying, characters.debugDescription)
            try key(49, characters: characters, in: window)
            XCTAssertFalse(editor.isPlaying)
            XCTAssertNil(editor.pendingPlay)
        }
    }

    func testDeleteImmediatelyAfterClickingCutFromWordCorrection() async throws {
        let editor = try makeEditor()
        editor.addCut(at: 3)
        editor.selectedCutRegionID = nil
        let cut = try XCTUnwrap(editor.project.trimRegions.first)
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close(); editor.closeEditor() }
        let text = try await openTranscript(in: window)
        let rect = text.bounds(of: try XCTUnwrap(text.document).wordRanges[0])
        try click(text.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: window, count: 2)
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(field.isEditable)
        field.insertText("updated", replacementRange: field.selectedRange())
        // In the default 960 × 676 window the cut lane spans x = 16...663.
        let laneY: CGFloat = 194
        try click(NSPoint(x: 469, y: laneY), in: window) // center of the 3–4 s cut
        XCTAssertEqual(editor.selectedCutRegionID, cut.id)
        try key(51, characters: "\u{7F}", in: window)
        XCTAssertEqual(editor.project.transcript?.texts[0], "updated")
        XCTAssertTrue(editor.project.trimRegions.isEmpty)

        let empty = NSPoint(x: 160, y: laneY)
        try click(empty, in: window)
        try click(empty, in: window, count: 2)
        XCTAssertEqual(editor.project.trimRegions.count, 1)
        XCTAssertEqual(try XCTUnwrap(editor.project.trimRegions.first).startTime, 1.11, accuracy: 0.02)
    }

    func testSwitchingTabsCommitsCaptionTyping() async throws {
        let editor = try makeEditor()
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close(); editor.closeEditor() }
        window.orderFront(nil)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let control = try XCTUnwrap(descendant(NSSegmentedControl.self, in: content))
        let id = try XCTUnwrap(editor.project.captions.first?.id)
        editor.beginEditTransaction(for: .captionText(id))
        editor.updateCaptionText(id: id, text: "typing")
        editor.updateCaptionText(id: id, text: "typed")
        control.selectedSegment = 1
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        for _ in 0..<100 where editor.history.hasOpenTransaction {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(editor.history.hasOpenTransaction)
        XCTAssertEqual(editor.project.captions.first?.text, "typed")
        editor.undo()
        XCTAssertEqual(editor.project.captions.first?.text, "test")
    }

    func testClosingWindowCommitsActiveCorrection() throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        let window = RecordingEditorWindow(coordinator: editor)
        let text = try reader(editor, selection: TranscriptSelection())
        window.contentView?.addSubview(text)
        text.select(1)
        text.editWord()
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("corrected", replacementRange: field.selectedRange())
        window.close()
        XCTAssertEqual(editor.project.transcript?.texts[2], "corrected")
        XCTAssertEqual(editor.project.captions.first?.text, "corrected")
    }

    @available(macOS 26, *)
    func testRecognitionResetsCorrectionsOnlyOnSuccess() async throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        editor.captionLanguages = CaptionLanguages(supported: [Locale(identifier: "en_US")],
                                                    preferences: ["en"], engine: .transcriber)
        let initial = try XCTUnwrap(editor.project.transcript)
        try editor.applyTranscriptEdits([.setText(2, "new")])
        editor.transcriptGenerator = { _, _, _, _, _ in throw SpeechCaptionError.noSpeech }
        await editor.generateTranscript()
        XCTAssertTrue(editor.statusIsTranscript)
        XCTAssertTrue(editor.project.transcript?.hasCorrections == true)
        editor.transcriptGenerator = { _, _, _, _, _ in initial }
        await editor.generateTranscript()
        XCTAssertEqual(editor.project.transcript, initial)
        XCTAssertEqual(editor.project.captions.first?.text, "new")
        editor.undo()
        XCTAssertTrue(editor.project.transcript?.hasCorrections == true)
    }

    func testMouseDragShiftClickAndContextMenuUseWholeUnits() throws {
        let editor = try makeEditor()
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close(); editor.closeEditor() }
        let selection = TranscriptSelection()
        let text = try reader(editor, selection: selection)
        window.contentView?.addSubview(text)
        let doc = try XCTUnwrap(text.document)
        func event(_ type: NSEvent.EventType, _ range: NSRange, flags: NSEvent.ModifierFlags = [],
                   clicks: Int = 1) throws -> NSEvent {
            let rect = text.bounds(of: range)
            let location = text.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        }
        text.mouseDown(with: try event(.leftMouseDown, doc.wordRanges[2]))
        XCTAssertEqual(selection.range, 1...1)
        XCTAssertEqual(editor.currentTime, 1)
        text.mouseDragged(with: try event(.leftMouseDragged, doc.spans[2].characters))
        XCTAssertEqual(selection.range, 1...2)
        text.mouseDown(with: try event(.leftMouseDown, doc.wordRanges[5], flags: .shift))
        XCTAssertEqual(selection.range, 1...3)
        let menu = try XCTUnwrap(text.menu(for: event(.rightMouseDown, doc.spans[2].characters)))
        XCTAssertEqual(menu.items.map(\.isEnabled), [true, false, true])
        text.toggleCut()
        let restore = try XCTUnwrap(text.menu(for: event(.rightMouseDown, doc.wordRanges[2])))
        XCTAssertEqual(restore.items.first?.title, String(localized: "Restore"))
        XCTAssertEqual(restore.items.last?.isEnabled, false)
        text.mouseDown(with: try event(.leftMouseDown, doc.wordRanges[1], clicks: 2))
        XCTAssertTrue(selection.editing)
        XCTAssertEqual(selection.word, 1)
        text.finishEditing(commit: false)
        XCTAssertFalse(selection.editing)
    }

    @available(macOS 26, *)
    func testDownloadCancellationAndRetryKeepExistingText() async throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        let original = editor.project
        let locale = Locale(identifier: "en_US")
        editor.captionLanguages = CaptionLanguages(supported: [locale], preferences: ["en"], engine: .transcriber)
        let progress = Progress(totalUnitCount: 10)
        editor.transcriptGenerator = { _, _, _, _, report in
            await report(.downloading(locale, progress))
            try await Task.sleep(for: .seconds(10))
            throw SpeechCaptionError.downloadFailed
        }
        let task = Task { await editor.generateTranscript() }
        for _ in 0..<100 {
            if case .downloading = editor.captionPhase { break }
            await Task.yield()
        }
        XCTAssertTrue(editor.recognizingTranscript)
        if case .downloading(_, let shown) = editor.captionPhase {
            XCTAssertTrue(shown === progress)
        } else {
            XCTFail("Missing language download progress")
        }
        editor.cancelCaptionGeneration()
        await task.value
        XCTAssertTrue(editor.transcriptCancelled)
        XCTAssertEqual(editor.project, original)
        editor.transcriptGenerator = { _, _, _, _, _ in throw SpeechCaptionError.offline(locale, managed: false) }
        await editor.generateTranscript()
        XCTAssertFalse(editor.transcriptCancelled)
        XCTAssertTrue(editor.statusIsTranscript)
        XCTAssertEqual(editor.project, original)
    }
}

extension TranscriptPanelTests {
    func testChapterControlsAndUndoRespectCapability() throws {
        let editor = try makeEditor()
        let window = RecordingEditorWindow(coordinator: editor)
        defer { window.close(); editor.closeEditor() }
        let selection = TranscriptSelection()
        let text = try reader(editor, selection: selection)
        window.contentView?.addSubview(text)
        let initial = editor.project
        func refresh() throws -> TranscriptDocument {
            text.refresh(transcript: try XCTUnwrap(editor.project.transcript), cuts: editor.project.trimRegions)
            return try XCTUnwrap(text.document)
        }
        func event(_ range: NSRange, _ type: NSEvent.EventType) throws -> NSEvent {
            let rect = text.bounds(of: range)
            let point = text.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func enterTitle(_ value: String, cancel: Bool = false) throws {
            let heading = try XCTUnwrap(refresh().chapterActions.first { $0.title != nil })
            text.mouseDown(with: try event(heading.characters, .leftMouseDown))
            let field = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(field.isEditable)
            let control = try XCTUnwrap(text.subviews.compactMap { $0 as? NSTextField }.first)
            field.selectAll(nil)
            field.insertText(value, replacementRange: field.selectedRange())
            XCTAssertLessThanOrEqual(field.string.utf16.count, 120)
            func titleColor() -> NSColor? {
                text.textStorage?.attribute(.foregroundColor, at: heading.characters.location + 1,
                                            effectiveRange: nil) as? NSColor
            }
            XCTAssertEqual(titleColor(), .clear)
            let command = cancel ? #selector(NSResponder.cancelOperation(_:)) : #selector(NSResponder.insertNewline(_:))
            XCTAssertTrue(text.control(control, textView: field, doCommandBy: command))
            XCTAssertEqual(titleColor(), .labelColor)
        }
        let original = try refresh()
        let title = String(localized: "Start Chapter Here")
        XCTAssertTrue(original.chapterActions.isEmpty)
        XCTAssertNil(try text.menu(for: event(original.wordRanges[2], .rightMouseDown))?.item(withTitle: title))
        editor.addChapter(at: 0)
        editor.suggestChapters()
        XCTAssertEqual(editor.project, initial)

        editor.chaptersEnabled = true
        let add = try XCTUnwrap(refresh().chapterActions.first)
        XCTAssertNil(add.title)
        let controls = try XCTUnwrap(text.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(controls.count, original.spans.count + 1)
        XCTAssertEqual(controls[3].accessibilityLabel(), title)
        text.mouseDown(with: try event(add.characters, .leftMouseDown))
        XCTAssertEqual(editor.project.chapters.map(\.sourceTime), [3])
        let automatic = editor.project
        XCTAssertEqual(try refresh().chapterActions.first?.title, "after the pause.")
        editor.undo()
        XCTAssertEqual(editor.project, initial)
        editor.redo()
        try enterTitle(String(repeating: "🙂", count: 61), cancel: true)
        try enterTitle("Not saved", cancel: true)
        XCTAssertEqual(editor.project, automatic)
        try enterTitle("Handwritten title")
        let named = editor.project
        XCTAssertEqual(named.chapters.first?.title, "Handwritten title")
        editor.undo()
        XCTAssertEqual(editor.project, automatic)
        editor.redo()
        try enterTitle("")
        XCTAssertEqual(editor.project, initial)
        editor.undo()
        XCTAssertEqual(editor.project, named)
        editor.chaptersEnabled = false
        XCTAssertEqual(try refresh().string, original.string)
        XCTAssertEqual(editor.currentManifest().project, named)
        let worker = CompositionWorker(project: named, visibleCaptions: [], telemetry: nil,
                                       quality: "", codec: "", destination: named.sourceVideoURL, background: false)
        XCTAssertTrue(worker.project.chapters.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(worker), as: UTF8.self).contains("Handwritten title"))

        editor.chaptersEnabled = true
        let menu = try XCTUnwrap(text.menu(for: event(refresh().wordRanges[2], .rightMouseDown)))
        let index = menu.indexOfItem(withTitle: title)
        guard index >= 0 else { return XCTFail("Missing chapter action") }
        menu.performActionForItem(at: index)
        XCTAssertEqual(editor.project.chapters.map(\.sourceTime), [0, 3])
        editor.undo()
        XCTAssertEqual(editor.project, named)
        editor.suggestChapters()
        XCTAssertEqual(editor.project.chapters.map(\.sourceTime), [0, 3])
        editor.undo()
        XCTAssertEqual(editor.project, named)
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
        let stale = try XCTUnwrap(Transcript(locale: "en", trackIDs: [], texts: ["Old"], times: [0, 1]))
        text.refresh(transcript: stale, cuts: [])
        XCTAssertTrue(try XCTUnwrap(text.document).chapterActions.isEmpty)
    }

    func testChapterHeadingsTrackCutsAndWordEdits() throws {
        let editor = try makeEditor()
        defer { editor.closeEditor() }
        editor.chaptersEnabled = true
        editor.addChapter(at: 0)
        let text = try reader(editor, selection: TranscriptSelection())
        func compare() throws {
            text.refresh(transcript: try XCTUnwrap(editor.project.transcript), cuts: editor.project.trimRegions)
            let document = try XCTUnwrap(text.document)
            XCTAssertEqual(document.chapterActions.compactMap(\.title), editor.project.shareTranscript()?.chapters.map(\.title))
            XCTAssertEqual(document.spans.count, 4)
        }
        try compare()
        text.select(0)
        text.select(1, extending: true)
        text.toggleCut()
        try compare()
        XCTAssertEqual(text.document?.chapterActions.first?.title, "after the pause.")
        try editor.applyTranscriptEdits([.setText(3, "Following")])
        try compare()
        XCTAssertEqual(text.document?.chapterActions.first?.title, "Following the pause.")
    }
}
