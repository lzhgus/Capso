import AppKit
import CapsoTestSupport
import Foundation
import Testing
@testable import SharedKit

@Suite("RecordingClipboard")
struct RecordingClipboardTests {
    @Test("copies a readable recording as a file URL")
    func copiesReadableRecording() throws {
        try withTemporaryDirectory(prefix: "capso-recording") { dir in
            let fileURL = dir.url(named: "recording.mp4")
            try Data([0x00, 0x01]).write(to: fileURL)
            let pasteboard = makeTestPasteboard(prefix: "RecordingClipboardTests")

            #expect(RecordingClipboard.copy(fileURL: fileURL, pasteboard: pasteboard))

            let copiedURLs = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
            #expect(copiedURLs == [fileURL])
        }
    }

    @Test("does not replace the clipboard for a missing recording")
    func rejectsMissingRecording() throws {
        try withTemporaryDirectory(prefix: "capso-recording-missing") { dir in
            let pasteboard = makeTestPasteboard(prefix: "RecordingClipboardTests")
            pasteboard.setString("keep me", forType: .string)
            let missingURL = dir.url(named: "missing.gif")

            #expect(!RecordingClipboard.copy(fileURL: missingURL, pasteboard: pasteboard))
            #expect(pasteboard.string(forType: .string) == "keep me")
        }
    }

    @Test("removes superseded managed exports after copying")
    func removesSupersededExports() throws {
        try withTemporaryDirectory(prefix: "RecordingClipboardTests") { dir in
            let currentURL = dir.url(named: "current.mp4")
            let staleURL = dir.url(named: "stale.gif")
            try Data([0x00]).write(to: currentURL)
            try Data([0x01]).write(to: staleURL)

            #expect(RecordingClipboard.copy(
                fileURL: currentURL,
                cleaningDirectory: dir.url,
                pasteboard: makeTestPasteboard(prefix: "RecordingClipboardTests")
            ))
            #expect(FileManager.default.fileExists(atPath: currentURL.path))
            #expect(!FileManager.default.fileExists(atPath: staleURL.path))
        }
    }

    @Test("does not leave a completed export after a failed pasteboard write")
    func removesCompletedExportWhenPasteboardWriteFails() throws {
        try withTemporaryDirectory(prefix: "RecordingClipboardTests.failedWrite") { dir in
            let fileURL = dir.url(named: "completed.mp4")
            try Data([0x00]).write(to: fileURL)

            #expect(!RecordingClipboard.copy(
                fileURL: fileURL,
                cleaningDirectory: dir.url,
                pasteboard: makeTestPasteboard(prefix: "RecordingClipboardTests"),
                write: { pasteboard, _ in
                    pasteboard.setString("keep me", forType: .string)
                    return false
                }
            ))
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
    }
}

@Suite("RecordingClipboardState")
struct RecordingClipboardStateTests {
    @Test("tracks copied file URL")
    func tracksCopiedFileURL() {
        let empty = RecordingClipboardState()
        #expect(empty.copiedFileURL == nil)

        let url = URL(fileURLWithPath: "/tmp/capso_clipboard.mp4")
        let copied = RecordingClipboardState(copiedFileURL: url)
        #expect(copied.copiedFileURL == url)
    }
}
