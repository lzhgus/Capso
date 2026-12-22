// Packages/SharedKit/Sources/SharedKit/ImageFileOpenRequest.swift
import Foundation
import UniformTypeIdentifiers

public enum ImageFileOpenRequest {
    public static let supportedVideoContentTypes: [UTType] = {
        var types: [UTType] = [.quickTimeMovie, .mpeg4Movie]
        if let m4v = UTType(filenameExtension: "m4v") {
            types.append(m4v)
        }
        return types
    }()

    public static func isSupportedVideo(_ url: URL) -> Bool {
        guard url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension.lowercased()) else {
            return false
        }
        return supportedVideoContentTypes.contains { type.conforms(to: $0) }
    }

    public static func partition(
        urls: [URL]
    ) -> (imageFiles: [URL], videoFiles: [URL], remainder: [URL]) {
        var imageFiles: [URL] = []
        var videoFiles: [URL] = []
        var remainder: [URL] = []
        for url in urls {
            if ImageFileReader.isSupported(url) {
                imageFiles.append(url)
            } else if isSupportedVideo(url) {
                videoFiles.append(url)
            } else {
                remainder.append(url)
            }
        }
        return (imageFiles, videoFiles, remainder)
    }

    public static func partitionProjects(urls: [URL]) -> (projectFiles: [URL], remainder: [URL]) {
        var projectFiles: [URL] = []
        var remainder: [URL] = []
        for url in urls {
            if url.isFileURL && url.pathExtension.lowercased() == "capso" {
                projectFiles.append(url)
            } else {
                remainder.append(url)
            }
        }
        return (projectFiles, remainder)
    }
}

public struct ImageFileOpenBuffer: Sendable {
    private var pendingURLs: [URL]?

    public init() {}

    public mutating func enqueue(_ urls: [URL]) {
        if let existing = pendingURLs {
            pendingURLs = existing + urls
        } else {
            pendingURLs = urls
        }
    }

    public mutating func takeIfReady(coordinatorIsReady: Bool) -> [URL]? {
        guard coordinatorIsReady, let urls = pendingURLs else { return nil }
        pendingURLs = nil
        return urls
    }
}

public struct VideoFileOpenBuffer: Sendable {
    private var pendingBatches: [[URL]] = []

    public init() {}

    public mutating func enqueue(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingBatches.append(urls)
    }

    public mutating func takeBatchesIfReady(coordinatorIsReady: Bool) -> [[URL]]? {
        guard coordinatorIsReady, !pendingBatches.isEmpty else { return nil }
        let batches = pendingBatches
        pendingBatches.removeAll()
        return batches
    }
}
