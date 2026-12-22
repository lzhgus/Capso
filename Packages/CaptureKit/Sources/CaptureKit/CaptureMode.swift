// Packages/CaptureKit/Sources/CaptureKit/CaptureMode.swift
import Foundation
import CoreGraphics
import SharedKit

public enum CaptureMode: String, Sendable {
    case area
    case fullscreen
    case window
    case scrolling
    case subtitles
}

public struct CaptureResult: Sendable {
    public let image: CGImage
    public let mode: CaptureMode
    public let captureRect: CGRect
    public let windowName: String?
    public let appName: String?
    public let appBundleIdentifier: String?
    public let timestamp: Date
    /// The display where this capture originated.
    public let displayID: CGDirectDisplayID
    /// Pixels per point of `image`, written to saved files as DPI.
    public let pixelScale: CGFloat

    /// - Parameter pixelScale: Defaults to the scale of `displayID`, which is
    ///   what a screen capture of that display uses.
    public init(
        image: CGImage,
        mode: CaptureMode,
        captureRect: CGRect,
        windowName: String? = nil,
        appName: String? = nil,
        appBundleIdentifier: String? = nil,
        timestamp: Date = Date(),
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        pixelScale: CGFloat? = nil
    ) {
        self.image = image
        self.mode = mode
        self.captureRect = captureRect
        self.windowName = windowName
        self.appName = appName
        self.appBundleIdentifier = appBundleIdentifier
        self.timestamp = timestamp
        self.displayID = displayID
        self.pixelScale = ImagePixelScale.normalized(pixelScale ?? ImagePixelScale.ofDisplay(displayID))
    }
}
