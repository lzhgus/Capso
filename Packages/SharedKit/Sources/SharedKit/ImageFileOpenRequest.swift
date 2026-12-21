// Packages/SharedKit/Sources/SharedKit/ImageFileOpenRequest.swift
import Foundation
import UniformTypeIdentifiers

public enum ImageFileOpenRequest {
    public static let supportedVideoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    public static let supportedVideoContentTypes: [UTType] = {
        var types: [UTType] = [.quickTimeMovie, .mpeg4Movie]
        if let m4v = UTType(filenameExtension: "m4v") {
            types.append(m4v)
        }
        return types
    }()

    public static func isSupportedVideo(_ url: URL) -> Bool {
        url.isFileURL && supportedVideoExtensions.contains(url.pathExtension.lowercased())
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
