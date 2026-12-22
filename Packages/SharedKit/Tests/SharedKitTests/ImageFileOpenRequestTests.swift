import Foundation
import Testing
@testable import SharedKit

@Suite("ImageFileOpenRequest")
struct ImageFileOpenRequestTests {
    @Test("partition splits image and video files from other URLs")
    func partitionSplitsImageAndVideoFilesFromOtherURLs() throws {
        let photo = URL(fileURLWithPath: "/tmp/photo.png")
        let clip = URL(fileURLWithPath: "/tmp/clip.MP4")
        let quicktime = URL(fileURLWithPath: "/tmp/demo.mov")
        let quicktimeAlt = URL(fileURLWithPath: "/tmp/legacy.qt")
        let m4v = URL(fileURLWithPath: "/tmp/demo.m4v")
        let remoteVideo = try #require(URL(string: "https://example.com/clip.mp4"))
        let automation = try #require(URL(string: "capso://grab/area"))
        let notes = URL(fileURLWithPath: "/tmp/notes.txt")

        let result = ImageFileOpenRequest.partition(
            urls: [photo, clip, quicktime, quicktimeAlt, m4v, remoteVideo, automation, notes]
        )

        #expect(result.imageFiles == [photo])
        #expect(result.videoFiles == [clip, quicktime, quicktimeAlt, m4v])
        #expect(result.remainder == [remoteVideo, automation, notes])
    }

    @Test("partition of empty list is empty")
    func partitionOfEmptyListIsEmpty() {
        let result = ImageFileOpenRequest.partition(urls: [])
        #expect(result.imageFiles.isEmpty)
        #expect(result.videoFiles.isEmpty)
        #expect(result.remainder.isEmpty)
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

@Suite("VideoFileOpenBuffer")
struct VideoFileOpenBufferTests {
    @Test("buffer preserves separate video request batches until ready")
    func preservesSeparateVideoBatches() {
        var buffer = VideoFileOpenBuffer()
        let first = [URL(fileURLWithPath: "/tmp/a.mov")]
        let second = [URL(fileURLWithPath: "/tmp/b.mp4")]
        buffer.enqueue([])
        buffer.enqueue(first)
        buffer.enqueue(second)

        #expect(buffer.takeBatchesIfReady(coordinatorIsReady: false) == nil)
        #expect(buffer.takeBatchesIfReady(coordinatorIsReady: true) == [first, second])
        #expect(buffer.takeBatchesIfReady(coordinatorIsReady: true) == nil)
    }
}
