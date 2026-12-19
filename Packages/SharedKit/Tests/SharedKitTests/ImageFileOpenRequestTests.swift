import Foundation
import Testing
@testable import SharedKit

@Suite("ImageFileOpenRequest")
struct ImageFileOpenRequestTests {
    @Test("partition splits image files from other URLs")
    func partitionSplitsImageFilesFromOtherURLs() throws {
        let photo = URL(fileURLWithPath: "/tmp/photo.png")
        let automation = try #require(URL(string: "capso://grab/area"))
        let notes = URL(fileURLWithPath: "/tmp/notes.txt")

        let result = ImageFileOpenRequest.partition(urls: [photo, automation, notes])

        #expect(result.imageFiles == [photo])
        #expect(result.remainder == [automation, notes])
    }

    @Test("partition of empty list is empty")
    func partitionOfEmptyListIsEmpty() {
        let result = ImageFileOpenRequest.partition(urls: [])
        #expect(result.imageFiles.isEmpty)
        #expect(result.remainder.isEmpty)
    }

    @Test("partitionPDFs splits PDF files from other URLs")
    func partitionPDFsSplitsPDFFiles() throws {
        let deck = URL(fileURLWithPath: "/tmp/slides.PDF")
        let automation = try #require(URL(string: "capso://grab/area"))
        let notes = URL(fileURLWithPath: "/tmp/notes.txt")

        let result = ImageFileOpenRequest.partitionPDFs(urls: [deck, automation, notes])

        #expect(result.pdfFiles == [deck])
        #expect(result.remainder == [automation, notes])
    }

    @Test("partitionProjects splits project packages from images, PDFs and automation URLs")
    func partitionProjectsSplitsProjects() throws {
        let demo = URL(fileURLWithPath: "/tmp/Demo.capso", isDirectory: true)
        let upper = URL(fileURLWithPath: "/tmp/OLD.CAPSO")
        let photo = URL(fileURLWithPath: "/tmp/photo.png")
        let deck = URL(fileURLWithPath: "/tmp/slides.pdf")
        let automation = try #require(URL(string: "capso://grab/area.capso"))

        let result = ImageFileOpenRequest.partitionProjects(urls: [photo, demo, automation, upper, deck])

        #expect(result.projectFiles == [demo, upper])
        #expect(result.remainder == [photo, automation, deck])
    }
}

@Suite("ImageFileOpenBuffer")
struct ImageFileOpenBufferTests {
    @Test("buffer holds URLs until the coordinator is ready")
    func bufferHoldsURLsUntilCoordinatorReady() {
        var buffer = ImageFileOpenBuffer()
        let urls = [URL(fileURLWithPath: "/tmp/a.png")]
        buffer.enqueue(urls)

        #expect(buffer.takeIfReady(coordinatorIsReady: false) == nil)
        #expect(buffer.takeIfReady(coordinatorIsReady: true) == urls)
        #expect(buffer.takeIfReady(coordinatorIsReady: true) == nil)
    }

    @Test("buffer appends a second batch instead of dropping it")
    func bufferAppendsSecondBatch() {
        var buffer = ImageFileOpenBuffer()
        let first = [URL(fileURLWithPath: "/tmp/a.png")]
        let second = [URL(fileURLWithPath: "/tmp/b.png")]
        buffer.enqueue(first)
        buffer.enqueue(second)

        #expect(buffer.takeIfReady(coordinatorIsReady: true) == first + second)
    }
}
