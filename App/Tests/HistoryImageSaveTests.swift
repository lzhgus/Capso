import AnnotationKit
import AppKit
import HistoryKit
import SharedKit
import SQLite3
import SwiftUI
import Testing
@testable import Capso

@MainActor
struct HistoryImageSaveTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let suite = UUID().uuidString
    private let history: HistoryCoordinator
    private let store: HistoryStore
    private let entry: HistoryEntry
    private let image: CGImage

    init() throws {
        let settings = AppSettings(defaults: try #require(UserDefaults(suiteName: suite)))
        settings.historyEnabled = true
        settings.aiAgentsEnabled = true
        store = try HistoryStore(directory: directory)
        history = HistoryCoordinator(settings: settings, store: store)
        let canvas = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8,
                                           bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        image = try #require(canvas.makeImage())
        let data = try #require(ImageUtilities.pngData(from: image))
        entry = HistoryEntry(captureMode: .area, imageWidth: image.width, imageHeight: image.height,
                             thumbnailFileName: "thumb.jpg", fullImageFileName: "capture.png",
                             fileSize: Int64(data.count), cloudURL: "previous", agentHistoryStart: settings.agentHistoryStart)
        let folder = store.entriesDirectory.appending(path: entry.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try data.write(to: folder.appending(path: entry.fullImageFileName))
        try store.insert(entry)
    }

    private func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func lock() throws -> OpaquePointer {
        var connection: OpaquePointer?
        let path = directory.appending(path: "history.sqlite").path
        try #require(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        let reader = try #require(connection)
        try #require(sqlite3_exec(reader, "BEGIN; SELECT count(*) FROM history_entries", nil, nil, nil) == SQLITE_OK)
        return reader
    }

    private func unlock(_ reader: OpaquePointer) throws {
        try #require(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
    }

    // An external reader holds an OS file lock rather than sharing SQLite's
    // in-process descriptors. Exercise both paths with the same save.
    private func lockExternalReader() throws -> FileHandle {
        let reader = Process(), input = Pipe(), output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        reader.arguments = ["-readonly", directory.appending(path: "history.sqlite").path]
        reader.standardInput = input
        reader.standardOutput = output
        try reader.run()
        let handle = input.fileHandleForWriting
        try handle.write(contentsOf: Data("BEGIN; SELECT count(*) FROM history_entries;\n".utf8))
        let ready = try output.fileHandleForReading.read(upToCount: 2)
        try #require(ready == Data("1\n".utf8))
        return handle
    }

    @Test(arguments: [false, true])
    func saveAfterBriefRead(external: Bool) async throws {
        defer { cleanUp() }
        let edit = HistoryEdit(entryID: entry.id)
        try store.beginEditing(edit)
        let counter = CounterObject(center: CGPoint(x: 60, y: 60), number: 7)
        let mask = PixelateObject(rect: CGRect(x: 120, y: 20, width: 80, height: 160), mode: .blur)
        let rendered = try #require(AnnotationRenderer.export(
            sourceImage: image, objects: [counter, mask], includeAnnotations: true
        ))
        let reader = external ? nil : try lock()
        let handle = external ? try lockExternalReader() : nil
        defer {
            if let reader { sqlite3_close(reader) }
            try? handle?.close()
        }
        let task = history.replaceImage(for: entry, with: rendered.renderedImage, pixelScale: 1,
                                        edit: edit, snapshot: rendered.snapshot)
        try await Task.sleep(for: .milliseconds(350))
        if let reader { try unlock(reader) }
        try handle?.close()
        try #require(await task.value)
        let row = try #require(try store.fetchAll().first)
        #expect(row.hasAnnotations && row.cloudURL == nil)
        let capture = try await history.agentCapture(id: row.id)
        #expect(capture.annotations.compactMap(\.number) == [7])
        let pixels = try #require(NSBitmapImageRep(data: Data(contentsOf: capture.imageURL)))
        #expect(pixels.colorAt(x: 160, y: 100)?.usingColorSpace(.sRGB)?.redComponent == 0)
        #expect(pixels.colorAt(x: 240, y: 100)?.usingColorSpace(.sRGB)?.redComponent == 1)
    }

    @Test func queuedReplacementsCommitInOrder() async throws {
        defer { cleanUp() }
        let cropped = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: 80, height: 100)))
        let reader = try lock()
        defer { sqlite3_close(reader) }
        let first = history.replaceImage(for: entry, with: image, pixelScale: 1, cloudURL: "first")
        let second = history.replaceImage(for: entry, with: cropped, pixelScale: 1, cloudURL: "second")
        try await Task.sleep(for: .milliseconds(300))
        try unlock(reader)
        #expect(await first.value)
        #expect(await second.value)
        let latest = try #require(try store.fetchAll().first)
        #expect(latest.cloudURL == "second" && latest.imageWidth == 80)
        #expect(history.loadFullImage(for: latest)?.width == 80)
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready())
    }

    private func insertAnotherEntry() throws -> HistoryEntry {
        let other = HistoryEntry(captureMode: .area, imageWidth: image.width, imageHeight: image.height,
                                 thumbnailFileName: "thumb.jpg", fullImageFileName: "capture.png", fileSize: entry.fileSize)
        try FileManager.default.copyItem(at: store.entriesDirectory.appending(path: entry.id.uuidString),
                                         to: store.entriesDirectory.appending(path: other.id.uuidString))
        try store.insert(other)
        return other
    }

    @Test func openingTheSameOrAnotherEntryReplacesTheRegularEditor() async throws {
        defer { cleanUp() }
        let other = try insertAnotherEntry()
        var shown = [AnnotationEditorWindow]()
        history.presentEditor = { shown.append($0) }
        history.editEntry(entry)
        try await waitFor { shown.count == 1 }
        history.editEntry(entry)
        try await waitFor { shown.count == 2 }
        #expect(shown[1] !== shown[0])
        history.editEntry(other)
        try await waitFor { shown.count == 3 }
        #expect(try store.fetchAll().first { $0.id == entry.id }?.agentState == .original)
        #expect(try store.fetchAll().first { $0.id == other.id }?.agentState == .editing)
    }

    @Test func linkCommittedDuringSaveIsNotCarriedOver() async throws {
        defer { cleanUp() }
        // Start a second write but keep its link invisible until the editor
        // has already prepared its replacement from the original row.
        var connection: OpaquePointer?
        let path = directory.appending(path: "history.sqlite").path
        try #require(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let writer = try #require(connection)
        defer { sqlite3_close(writer) }
        let sql = "BEGIN IMMEDIATE; UPDATE history_entries SET cloudURL = 'late' WHERE cloudURL = 'previous'"
        try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_changes(writer) == 1)
        let cropped = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: 150, height: 100)))
        let saving = history.replaceImage(for: entry, with: cropped, pixelScale: 1)
        try await waitFor {
            let root = self.store.entriesDirectory
            return (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.contains {
                $0.hasPrefix(".save-") && FileManager.default.fileExists(atPath: root.appending(path: $0 + "/prepared.json").path)
            } == true
        }
        try #require(sqlite3_exec(writer, "COMMIT", nil, nil, nil) == SQLITE_OK)
        try #require(await saving.value)
        let saved = try #require(store.fetchAll().first)
        #expect(saved.cloudURL == nil && saved.imageWidth == 150)
        #expect(history.entries.first == saved)
    }

    @Test func editingAnotherEntryDoesNotDiscardThePendingEditor() async throws {
        defer { cleanUp() }
        let other = try insertAnotherEntry()
        var shown = [AnnotationEditorWindow]()
        history.presentEditor = { shown.append($0) }
        history.reportSaveFailure = { _ in Issue.record("Unexpected save failure") }
        history.editEntry(entry)
        try await waitFor { shown.count == 1 }
        let host = try #require(shown.first?.contentView as? NSHostingView<AnnotationEditorView>)
        let output = try #require(AnnotationRenderer.export(sourceImage: image, objects: [], includeAnnotations: true))
        let reader = try lock()
        defer { sqlite3_close(reader) }
        host.rootView.onSave(output)
        history.editEntry(other)
        try await Task.sleep(for: .milliseconds(300))
        try unlock(reader)
        #expect(await history.finishHistoryEdits().value)
        try await waitFor { shown.count == 2 }
        #expect(shown.first !== shown.last)
        #expect(try store.fetchAll().first { $0.id == entry.id }?.sourceRevision != nil)
        #expect(try store.fetchAll().first { $0.id == other.id }?.agentState == .editing)
    }

    // Drive the real editor callbacks without ordering a window on screen.
    @Test(arguments: ["busy", "delete", "reopen"])
    func editorKeepsDraftUntilCommit(_ scenario: String) async throws {
        defer { cleanUp() }
        var shown = [AnnotationEditorWindow]()
        var warnings = [AnnotationEditorWindow]()
        history.presentEditor = { shown.append($0) }
        history.reportSaveFailure = { warnings.append($0) }
        history.editEntry(entry)
        try await waitFor { shown.count == 1 }
        let editor = try #require(shown.first)
        let host = try #require(editor.contentView as? NSHostingView<AnnotationEditorView>)
        let counter = CounterObject(center: CGPoint(x: 50, y: 50), number: 3)
        editor.document.addObject(counter)
        let export = try #require(AnnotationRenderer.export(sourceImage: image, objects: [counter], includeAnnotations: true))
        let source = try #require(history.fullImageURL(for: entry))
        let before = try Data(contentsOf: source)
        let row = try #require(try store.fetchAll().first)
        let reader = try lock()
        defer { sqlite3_close(reader) }
        let start = ContinuousClock.now
        host.rootView.onSave(export)
        #expect(history.savingHistoryEdits)
        history.editEntry(entry)
        try await Task.sleep(for: .milliseconds(300))
        #expect(history.savingHistoryEdits)
        #expect(shown.count == 1)
        #expect(try Data(contentsOf: source) == before)
        #expect(try store.fetchAll().first == row)
        #expect(throws: AgentReadError.editing) {
            try store.agentCapture(id: entry.id, enabledSince: history.settings.agentHistoryStart)
        }
        if scenario == "busy" {
            let quit = await history.finishHistoryEdits().value
            #expect(!quit)
            #expect(start.duration(to: .now) >= .seconds(4))
            #expect(start.duration(to: .now) < .seconds(8))
            #expect(shown.count == 2 && shown.last === editor)
            #expect(warnings.count == 1 && warnings.first === editor)
            #expect(editor.document.objects.first as? CounterObject === counter)
            #expect(try Data(contentsOf: source) == before)
            #expect(try store.fetchAll().first == row)
            #expect(row.cloudURL == "previous")
            try unlock(reader)
            let other = try insertAnotherEntry()
            history.editEntry(other)
            try await waitFor { shown.count == 3 }
            history.editEntry(entry)
            try await waitFor { shown.count == 4 }
            #expect(shown.last === editor)
            #expect(editor.document.objects.first as? CounterObject === counter)
            host.rootView.onSave(export)
            #expect(await history.finishHistoryEdits().value)
            #expect(try await history.agentCapture(id: entry.id).annotations.first?.number == 3)
            #expect(try store.fetchAll().first { $0.id == other.id }?.agentState == .unavailable)
        } else if scenario == "delete" {
            try unlock(reader)
            history.deleteEntry(entry)
            #expect(await history.finishHistoryEdits().value)
            #expect(try !store.containsEntry(entry.id))
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(shown.count == 1 && warnings.isEmpty)
        } else {
            try unlock(reader)
            #expect(await history.finishHistoryEdits().value)
            try await waitFor { shown.count == 2 }
            let reopened = try #require(shown.last)
            #expect(reopened !== editor)
            #expect(try Data(contentsOf: source) != before)
            let edited = try #require(history.loadFullImage(for: entry))
            let next = CounterObject(center: CGPoint(x: 150, y: 50), number: 4)
            reopened.document.addObject(next)
            let second = try #require(AnnotationRenderer.export(sourceImage: edited, objects: [next], includeAnnotations: true))
            let nextHost = try #require(reopened.contentView as? NSHostingView<AnnotationEditorView>)
            nextHost.rootView.onSave(second)
            #expect(await history.finishHistoryEdits().value)
            #expect(try await history.agentCapture(id: entry.id).annotations.first?.number == 4)
            #expect(warnings.isEmpty)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.entriesDirectory.path)
            .allSatisfy { !$0.hasPrefix(".save-") })
    }
}
