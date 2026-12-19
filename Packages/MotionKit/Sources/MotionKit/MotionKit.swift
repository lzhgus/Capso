// Packages/MotionKit/Sources/MotionKit/MotionKit.swift

import EditorKit
import Foundation

/// Namespace for MotionKit (offline deterministic WKWebView HTML motion engine
/// and built-in motion templates).
public enum MotionKitInfo: Sendable {
    public static let moduleName = "MotionKit"
    public static var resourceBundle: Bundle { .module }
}
