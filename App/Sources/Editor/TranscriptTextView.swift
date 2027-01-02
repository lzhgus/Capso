import AppKit
import EditorKit

/// A single read-only text system for the entire recording. A field editor
/// exists only while correcting a word or editing a chapter title.
final class TranscriptTextView: NSTextView, NSTextFieldDelegate {
    private weak var editor: EditorCoordinator?
    private var selection = TranscriptSelection()
    private(set) var document: TranscriptDocument?
    private var sourceCuts: [TrimRegion] = []
    private var cuts: [TrimRegion] = []
    private(set) var current: Int?
    private var hovered: Int?
    private var playing = false
    private var following = true
    private var tracking: NSTrackingArea?
    private var correction: (index: Int, field: NSTextField)?
    private var elements: [PassageElement]?
    private var chapterEdit: (action: TranscriptDocument.ChapterAction, field: NSTextField)?
    private struct ChapterInput: Equatable {
        let chapters: [TranscriptChapter]
        let speeds: [RecordingEffectSegment]
        let audioTracks: [AudioTrackMix]
    }
    private var chapterInput: ChapterInput?

    func configure(editor: EditorCoordinator, selection: TranscriptSelection) {
        self.editor = editor
        self.selection = selection
        selection.reader = self
        isEditable = false
        isSelectable = true
        isRichText = false
        NotificationCenter.default.addObserver(self, selector: #selector(nativeSelectionChanged),
            name: NSTextView.didChangeSelectionNotification, object: self)
        drawsBackground = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainerInset = NSSize(width: 11, height: 14)
        textContainer?.widthTracksTextView = true
        layoutManager?.allowsNonContiguousLayout = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        setAccessibilityLabel(String(localized: "Transcript"))
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSScrollView.willStartLiveScrollNotification, object: nil)
        if let enclosingScrollView {
            NotificationCenter.default.addObserver(self, selector: #selector(stopFollowing),
                name: NSScrollView.willStartLiveScrollNotification, object: enclosingScrollView)
        }
    }

    @objc private func stopFollowing() { following = false }

    override func scrollWheel(with event: NSEvent) {
        following = false
        super.scrollWheel(with: event)
    }

    func refresh(transcript: Transcript, cuts: [TrimRegion]) {
        guard let editor else { return }
        // A stale update can arrive while undo replaces or removes the transcript.
        let project = editor.chaptersEnabled && editor.project.transcript == transcript ? editor.project : nil
        let input = project.map {
            ChapterInput(chapters: $0.chapters, speeds: $0.effectSegments.speedSegments, audioTracks: $0.audioTracks)
        }
        let rebuild = document?.transcript != transcript || input != chapterInput ||
            (input?.chapters.isEmpty == false && sourceCuts != cuts)
        guard rebuild || sourceCuts != cuts else { return }
        if rebuild {
            finishEditing(commit: false)
            chapterInput = input
            if let old = document?.transcript,
               old.times != transcript.times || old.breakWords != transcript.breakWords || old.breakTimes != transcript.breakTimes {
                selection.select(nil)
                hovered = nil
                current = nil
            }
            document = TranscriptDocument(transcript, duration: editor.duration, chapterProject: project)
            elements = nil
        }
        sourceCuts = cuts
        self.cuts = TrimRegion.merging(cuts, with: [], duration: editor.duration)
        document?.updateCuts(self.cuts)
        guard let document, let storage = textStorage else { return }
        storage.beginEditing()
        if !rebuild {
            storage.enumerateAttribute(.strikethroughStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if value != nil { storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range) }
            }
        }
        if rebuild {
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = 22
            style.maximumLineHeight = 22
            style.paragraphSpacing = 12
            style.headIndent = 36
            style.lineBreakMode = .byWordWrapping
            style.tabStops = [NSTextTab(textAlignment: .left, location: 36)]
            storage.setAttributedString(NSAttributedString(string: document.string, attributes: [
                .font: NSFont.systemFont(ofSize: 13), .baselineOffset: 3, .paragraphStyle: style, .foregroundColor: NSColor.labelColor
            ]))
            if !document.chapterActions.isEmpty {
                let heading = style.mutableCopy() as! NSMutableParagraphStyle
                heading.lineBreakMode = .byTruncatingTail
                for action in document.chapterActions {
                    if action.title == nil {
                        storage.addAttributes([.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                                               .baselineOffset: 4, .foregroundColor: NSColor.linkColor],
                                              range: action.characters)
                    } else {
                        storage.addAttributes([.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                               .paragraphStyle: heading], range: action.characters)
                    }
                }
            }
            for range in document.timestamps {
                storage.addAttributes([.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
                                       .foregroundColor: NSColor.secondaryLabelColor], range: range)
            }
            for range in document.dividers {
                storage.addAttributes([.foregroundColor: NSColor.secondaryLabelColor,
                                       .font: NSFont.systemFont(ofSize: 10)], range: range)
            }
            for span in document.spans where span.isGap {
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 11), .baselineOffset: 4,
                                       .foregroundColor: NSColor.secondaryLabelColor], range: span.characters)
            }
        }
        let all = NSRange(location: 0, length: storage.length)
        storage.removeAttribute(.strikethroughStyle, range: all)
        for (i, span) in document.spans.enumerated() {
            if span.isGap && document.deleted[i] {
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.characters)
            }
        }
        for i in document.removed.indices where document.removed[i] {
            storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                   .foregroundColor: NSColor.secondaryLabelColor], range: document.wordRanges[i])
        }
        storage.endEditing()
        needsDisplay = true
    }

    func track(time: Double, playing: Bool) {
        let started = playing && !self.playing
        if started { following = true }
        self.playing = playing
        let next = document?.index(at: time)
        guard started || next != current else { return }
        current = next
        needsDisplay = true
        if playing, following, let next, let span = document?.spans[next] {
            scrollRangeToVisible(span.characters)
        }
    }

    func bounds(of range: NSRange) -> NSRect {
        guard let layoutManager, let textContainer else { return .zero }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let document, let layoutManager, let textContainer,
              let first = document.index(atCharacter: characterIndexForInsertion(at: dirtyRect.origin)),
              let last = document.index(atCharacter: characterIndexForInsertion(at: .init(x: dirtyRect.maxX, y: dirtyRect.maxY)))
        else { super.draw(dirtyRect); return }
        for i in max(0, first - 1)...min(document.spans.count - 1, max(first, last) + 1) {
            let span = document.spans[i]
            let selected = selection.range?.contains(i) == true
            guard selected || hovered == i || current == i || span.isGap else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: span.characters, actualCharacterRange: nil)
            if span.isGap {
                let rect = bounds(of: span.characters).insetBy(dx: 0, dy: 2)
                let isActive = selected || current == i
                let color = isActive ? NSColor.controlAccentColor : NSColor.labelColor
                color.withAlphaComponent(selected ? 0.35 : hovered == i || isActive ? 0.18 : 0.09).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()
                continue
            }
            let origin = textContainerOrigin
            let accent = NSColor.controlAccentColor
            let fill = selected ? accent.withAlphaComponent(0.32) : current == i ? accent.withAlphaComponent(0.15)
                : NSColor.labelColor.withAlphaComponent(hovered == i ? 0.14 : 0.08)
            fill.setFill()
            layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                                   in: textContainer) { rect, _ in
                let box = rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1, dy: 0)
                NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            }
        }
        if !document.chapterActions.isEmpty {
            let area = dirtyRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
            let glyphs = layoutManager.glyphRange(forBoundingRect: area, in: textContainer)
            let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            for action in document.chapterActions where NSIntersectionRange(visible, action.characters).length > 0 {
                drawChapter(action)
            }
        }
        super.draw(dirtyRect)
    }

    private func chapterBounds(_ action: TranscriptDocument.ChapterAction) -> NSRect {
        let rect = bounds(of: action.characters)
        if action.title == nil { return rect.insetBy(dx: 0, dy: 2) }
        return NSRect(x: 10, y: rect.minY - 2, width: bounds.width - 20, height: 26)
    }

    private func drawChapter(_ action: TranscriptDocument.ChapterAction) {
        let box = chapterBounds(action)
        if action.title == nil {
            NSColor.linkColor.setStroke()
            NSBezierPath(roundedRect: box, xRadius: 9, yRadius: 9).stroke()
        } else {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            let palette = NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor])
            NSImage(systemSymbolName: "bookmark.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(palette)?
                .draw(in: NSRect(x: box.minX + 7, y: box.midY - 6, width: 10, height: 12))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func hit(_ event: NSEvent) -> (index: Int, word: Int?)? {
        let point = convert(event.locationInWindow, from: nil)
        guard let document, let layoutManager, let textContainer else { return nil }
        let location = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let offset = layoutManager.characterIndex(for: location, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        guard let index = document.index(atCharacter: offset) else { return nil }
        let span = document.spans[index]
        if offset < span.characters.location,
           document.chapterActions.contains(where: { NSLocationInRange(offset, $0.characters) }) { return nil }
        let box = bounds(of: span.characters)
        guard point.y >= box.minY, point.y <= box.maxY else { return nil }
        let word = span.words.first { NSLocationInRange(offset, document.wordRanges[$0]) }
        return (index, word)
    }

    override func mouseMoved(with event: NSEvent) {
        let index = document?.canCut == true ? hit(event)?.index : nil
        if index != hovered { hovered = index; needsDisplay = true }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard editor?.isExporting == false else { return }
        window?.makeFirstResponder(self)
        if let actions = document?.chapterActions, !actions.isEmpty {
            let point = convert(event.locationInWindow, from: nil)
            let offset = characterIndexForInsertion(at: point)
            if let action = actions.first(where: {
                $0.characters.location <= offset && offset <= NSMaxRange($0.characters) && chapterBounds($0).contains(point)
            }) {
                activateChapter(action)
                return
            }
        }
        guard let target = hit(event) else { return }
        select(target.index, extending: event.modifierFlags.contains(.shift), word: target.word)
        if event.clickCount == 2, target.word != nil { editWord() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard selection.anchor != nil, correction == nil, chapterEdit == nil else { return }
        autoscroll(with: event)
        if let target = hit(event), selection.head != target.index {
            select(target.index, extending: true, word: target.word)
        }
    }

    func select(_ index: Int, extending: Bool = false, word: Int? = nil) {
        guard let document, document.spans.indices.contains(index), let editor, !editor.isExporting else { return }
        let span = document.spans[index]
        // A readable paragraph without detected boundaries is not an edit unit.
        selection.select(document.canCut ? index : nil, extending: extending && document.canCut)
        selection.word = word ?? span.words.first
        if document.deleted[index] {
            selection.seam = cuts.first { $0.endTime > span.time.start && $0.startTime < span.time.end }?.startTime
        }
        setSelectedRange(NSRange(location: span.characters.location, length: 0))
        if !extending { editor.seek(to: span.time.start) }
        needsDisplay = true
    }

    var canRestore: Bool {
        guard var document, document.canCut, let range = selection.range,
              document.spans.indices.contains(range.upperBound) else { return false }
        // Undo can update the toolbar before the representable refreshes its text.
        if let editor, editor.project.trimRegions != sourceCuts {
            document.updateCuts(TrimRegion.merging(editor.project.trimRegions, with: [], duration: editor.duration))
        }
        return document.deleted[range].allSatisfy { $0 }
    }

    @objc func toggleCut() {
        guard let editor, !editor.isExporting, let transcript = editor.project.transcript else { return }
        // Undo may have replaced the text before SwiftUI updates the reader.
        refresh(transcript: transcript, cuts: editor.project.trimRegions)
        guard let document, document.canCut, let range = selection.range,
              document.spans.indices.contains(range.upperBound) else {
            NSSound.beep()
            return
        }
        let times = document.transcript.selectedRanges(IndexSet(integersIn: range), duration: editor.duration)
        do {
            let changes = try editor.applyTranscriptEdits([canRestore ? .restore(times) : .cut(times)])
            selection.seam = changes.cut.first?.start
            selection.message = nil
            refresh(transcript: document.transcript, cuts: editor.project.trimRegions)
            if let head = selection.head { announce(head) }
        } catch {
            selection.message = String(localized: "Keep at least part of the recording.")
        }
    }

    override func keyDown(with event: NSEvent) {
        let extended = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 49 where event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty:
            // A focused text view consumes Space before the playback button's shortcut.
            if !event.isARepeat, let editor, !editor.isExporting { editor.togglePlayback() }
        case 51, 117: toggleCut()
        case 36, 76: editWord()
        case 123...126:
            guard let document, !document.spans.isEmpty else { return }
            let delta = event.keyCode == 123 || event.keyCode == 126 ? -1 : 1
            let next = min(document.spans.count - 1, max(0, selection.head.map { $0 + delta } ?? current ?? 0))
            select(next, extending: extended)
            scrollRangeToVisible(document.spans[next].characters)
            announce(next)
        case 53:
            selection.select(nil)
            needsDisplay = true
        default: super.keyDown(with: event)
        }
    }

    /// Find and Select All can create a native selection without a mouse event.
    @objc private func nativeSelectionChanged() {
        let range = selectedRange()
        guard range.length > 0, let document, document.canCut, let first = document.index(atCharacter: range.location),
              let last = document.index(atCharacter: NSMaxRange(range) - 1) else { return }
        if document.chapterActions.contains(where: { NSIntersectionRange(range, $0.characters) == range }) {
            selection.select(nil)
            return
        }
        selection.select(first)
        selection.select(last, extending: true)
        selection.word = document.spans[first].words.first { NSLocationInRange(range.location, document.wordRanges[$0]) }
        needsDisplay = true
    }

    override func copy(_ sender: Any?) {
        guard let range = selection.range, let document else { return }
        let text = document.retainedText(in: range)
        guard !text.isEmpty else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let document, let target = hit(event), editor?.isExporting == false else { return nil }
        window?.makeFirstResponder(self)
        if selection.range?.contains(target.index) != true { select(target.index, word: target.word) }
        else { selection.word = target.word ?? document.spans[target.index].words.first }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, _ key: String, enabled: Bool) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.keyEquivalentModifierMask = key == "c" ? .command : []
            item.isEnabled = enabled
        }
        add(canRestore ? String(localized: "Restore") : String(localized: "Delete"),
            #selector(toggleCut), "\u{8}", enabled: document.canCut)
        add(String(localized: "Correct Word…"), #selector(editWord), "\r", enabled: selection.word != nil)
        add(String(localized: "Copy"), #selector(copy(_:)), "c",
            enabled: selection.range.map { !document.retainedText(in: $0).isEmpty } ?? false)
        let span = document.spans[target.index]
        if let editor, editor.chaptersEnabled, !span.isGap {
            let available = editor.project.chapters.count < 100 &&
                !editor.project.chapters.contains { $0.sourceTime == span.rowTime }
            menu.addItem(.separator())
            add(String(localized: "Start Chapter Here"), #selector(startChapter(_:)), "", enabled: available)
            menu.items.last?.representedObject = span.rowTime
        }
        return menu
    }

    @objc private func startChapter(_ item: NSMenuItem) {
        if let time = item.representedObject as? Double { editor?.addChapter(at: time) }
    }

    fileprivate func activateChapter(_ action: TranscriptDocument.ChapterAction) {
        guard let editor, editor.chaptersEnabled, !editor.isExporting else { return }
        finishEditing()
        selection.select(nil)
        guard let title = action.title else {
            editor.addChapter(at: action.time)
            return
        }
        scrollRangeToVisible(action.characters)
        let box = chapterBounds(action)
        let field = NSTextField(string: title)
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        field.lineBreakMode = .byClipping
        field.setAccessibilityLabel(String(localized: "Chapter"))
        field.frame = NSRect(x: box.minX + 36, y: box.midY - 11, width: box.width - 42, height: 22)
        field.delegate = self
        // The field background is translucent in dark appearance.
        textStorage?.addAttribute(.foregroundColor, value: NSColor.clear, range: action.characters)
        chapterEdit = (action, field)
        addSubview(field)
        field.selectText(nil)
    }

    @objc func editWord() {
        guard let document, let index = selection.word, document.wordRanges.indices.contains(index), editor?.isExporting == false else { return }
        finishEditing()
        let range = document.wordRanges[index]
        scrollRangeToVisible(range)
        let original = bounds(of: range)
        let width = min(max(48, original.width + 18), bounds.width - 62)
        if range.length > 0 {
            // Reserve horizontal space for the field without changing any UTF-16 offsets.
            textStorage?.addAttribute(.kern, value: max(0, width - original.width),
                                      range: NSRange(location: NSMaxRange(range) - 1, length: 1))
        }
        let rect = bounds(of: range)
        let field = NSTextField(string: document.transcript.texts[index])
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byClipping
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.setAccessibilityLabel(String(localized: "Correct Word…"))
        field.frame = NSRect(x: min(rect.minX - 1, bounds.width - width - 12), y: rect.minY,
                             width: width, height: 22)
        field.delegate = self
        addSubview(field)
        correction = (index, field)
        selection.editing = true
        field.selectText(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(cancelOperation(_:)): finishEditing(commit: false)
        case #selector(insertNewline(_:)): finishEditing()
        default: return false
        }
        window?.makeFirstResponder(self)
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = chapterEdit?.field, notification.object as? NSTextField === field,
              let input = field.currentEditor() as? NSTextView, !input.hasMarkedText() else { return }
        let limited = TranscriptChapter.limitedTitle(input.string)
        guard limited != input.string else { return }
        let position = min(input.selectedRange().location, limited.utf16.count)
        input.string = limited
        input.setSelectedRange(NSRange(location: position, length: 0))
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        finishEditing()
    }

    func finishEditing(commit: Bool = true) {
        if let (action, field) = chapterEdit {
            chapterEdit = nil
            textStorage?.addAttribute(.foregroundColor, value: NSColor.labelColor, range: action.characters)
            let value = (field.currentEditor()?.string ?? field.stringValue)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            field.delegate = nil
            field.removeFromSuperview()
            if commit, value != action.title, editor?.project.chapters == chapterInput?.chapters {
                editor?.renameChapter(at: action.time, to: value)
            }
            return
        }
        guard let (index, field) = correction else { return }
        correction = nil
        if let document, document.wordRanges.indices.contains(index) {
            textStorage?.removeAttribute(.kern, range: document.wordRanges[index])
        }
        let value = (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        field.delegate = nil
        field.removeFromSuperview()
        selection.editing = false
        guard commit, let editor, !editor.isExporting, let transcript = editor.project.transcript,
              transcript == document?.transcript, !value.isEmpty, value != transcript.texts[index] else { return }
        do {
            try editor.applyTranscriptEdits([.setText(index, value)])
        } catch {
            NSSound.beep()
        }
    }

    // VoiceOver asks for these on demand. No per-word views or accessibility
    // objects are allocated while opening or scrolling a long transcript.
    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func accessibilityChildren() -> [Any]? {
        guard let document else { return [] }
        if elements == nil {
            var children = document.spans.indices.map {
                PassageElement(view: self, index: $0, characters: document.spans[$0].characters)
            }
            if !document.chapterActions.isEmpty {
                children += document.chapterActions.enumerated().map { index, action in
                    PassageElement(view: self, index: index, characters: action.characters, chapter: action)
                }
                children.sort { $0.characters.location < $1.characters.location }
            }
            elements = children
        }
        return (elements ?? []) + subviews
    }

    fileprivate func label(_ index: Int) -> String {
        guard let document, document.spans.indices.contains(index) else { return "" }
        let span = document.spans[index]
        let text = (document.string as NSString).substring(with: span.characters)
        let status = document.deleted[index] ? String(localized: "Deleted") : String(localized: "Kept")
        return [TranscriptDocument.clock(span.time.start), text, status].joined(separator: ", ")
    }

    private func announce(_ index: Int) {
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: label(index), .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

private final class PassageElement: NSAccessibilityElement {
    weak var view: TranscriptTextView?
    let index: Int
    let chapter: TranscriptDocument.ChapterAction?
    let characters: NSRange

    init(view: TranscriptTextView, index: Int, characters: NSRange,
         chapter: TranscriptDocument.ChapterAction? = nil) {
        self.view = view
        self.index = index
        self.characters = characters
        self.chapter = chapter
        super.init()
        setAccessibilityParent(view)
        setAccessibilityRole(.button)
    }

    override func accessibilityLabel() -> String? {
        if let chapter { return chapter.title ?? String(localized: "Start Chapter Here") }
        return MainActor.assumeIsolated { [weak view, index] in view?.label(index) }
    }

    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { [weak view, characters] in
            guard let view, NSMaxRange(characters) <= (view.textStorage?.length ?? 0),
                  let window = view.window else { return .zero }
            return window.convertToScreen(view.convert(view.bounds(of: characters), to: nil))
        }
    }

    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated { [weak view, index, chapter, characters] in
            guard let view, let document = view.document else { return false }
            view.window?.makeFirstResponder(view)
            if let chapter {
                guard document.chapterActions.indices.contains(index),
                      document.chapterActions[index] == chapter else { return false }
                view.activateChapter(chapter)
            } else {
                guard document.spans.indices.contains(index), document.spans[index].characters == characters else { return false }
                view.select(index)
            }
            view.scrollRangeToVisible(characters)
            return true
        }
    }
}
