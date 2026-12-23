// Packages/SharedKit/Sources/SharedKit/ImageFileOpenRequest.swift
import Foundation
import os
import UniformTypeIdentifiers

public enum ImageFileOpenRequest {
    public static let supportedVideoContentTypes: [UTType] = {
        var types: [UTType] = [.quickTimeMovie, .mpeg4Movie]
        if let m4v = UTType(filenameExtension: "m4v") {
            types.append(m4v)
        }
        return types
    }()

    private static let fastSupportedVideoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    private static let videoExtensionCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
    private static let packedVideoExtensionCache = OSAllocatedUnfairLock<[UInt64: Bool]>(initialState: [:])

    private static let packedMOV = ImageFileReader.packStaticASCII("mov")
    private static let packedMP4 = ImageFileReader.packStaticASCII("mp4")
    private static let packedM4V = ImageFileReader.packStaticASCII("m4v")

    @inline(__always)
    private static func isFastSupportedVideoPacked(_ packed: UInt64) -> Bool {
        packed == packedMOV || packed == packedMP4 || packed == packedM4V
    }

    private static func isSupportedVideoPacked(_ packed: UInt64, fallbackURL url: URL) -> Bool {
        if packed == 0 { return false }
        if isFastSupportedVideoPacked(packed) { return true }
        if let cached = packedVideoExtensionCache.withLock({ $0[packed] }) {
            return cached
        }
        let supported = isSupportedVideoExtension(url.pathExtension.lowercased())
        packedVideoExtensionCache.withLock { cache in
            if cache.count < 512 {
                cache[packed] = supported
            }
        }
        return supported
    }

    public static func isSupportedVideo(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let packed = ImageFileReader.packedASCIIExtension(of: url) {
            return isSupportedVideoPacked(packed, fallbackURL: url)
        }
        let rawExt = url.pathExtension
        guard !rawExt.isEmpty else { return false }
        return isSupportedVideoExtension(rawExt.lowercased())
    }

    public static func partition(
        urls: [URL]
    ) -> (imageFiles: [URL], videoFiles: [URL], remainder: [URL]) {
        var imageFiles: [URL] = []
        var videoFiles: [URL] = []
        var remainder: [URL] = []
        imageFiles.reserveCapacity(urls.count / 2)
        for url in urls {
            guard url.isFileURL else {
                remainder.append(url)
                continue
            }
            if let packed = ImageFileReader.packedASCIIExtension(of: url) {
                if packed == 0 {
                    remainder.append(url)
                } else if ImageFileReader.isSupportedPacked(packed, fallbackURL: url) {
                    imageFiles.append(url)
                } else if isSupportedVideoPacked(packed, fallbackURL: url) {
                    videoFiles.append(url)
                } else {
                    remainder.append(url)
                }
            } else {
                let rawExt = url.pathExtension
                guard !rawExt.isEmpty else {
                    remainder.append(url)
                    continue
                }
                let ext = rawExt.lowercased()
                if ImageFileReader.isSupportedExtension(ext) {
                    imageFiles.append(url)
                } else if isSupportedVideoExtension(ext) {
                    videoFiles.append(url)
                } else {
                    remainder.append(url)
                }
            }
        }
        return (imageFiles, videoFiles, remainder)
    }

    static func isSupportedVideoExtension(_ lowercasedExt: String) -> Bool {
        if fastSupportedVideoExtensions.contains(lowercasedExt) {
            return true
        }
        if let cached = videoExtensionCache.withLock({ $0[lowercasedExt] }) {
            return cached
        }
        let supported: Bool
        if let type = UTType(filenameExtension: lowercasedExt) {
            supported = supportedVideoContentTypes.contains { type.conforms(to: $0) }
        } else {
            supported = false
        }
        videoExtensionCache.withLock { cache in
            if cache.count < 512 {
                cache[lowercasedExt] = supported
            }
        }
        return supported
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
