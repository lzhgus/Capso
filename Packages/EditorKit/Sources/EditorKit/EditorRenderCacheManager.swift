// Packages/EditorKit/Sources/EditorKit/EditorRenderCacheManager.swift

import Dispatch
import Foundation

/// Coordinates memory-pressure shrinking and last-session teardown across EditorKit's
/// process-level raster caches (`FrameCompositor`, `DeviceFrameRenderer`, `SubtitleRenderer`).
public final class EditorRenderCacheManager: Sendable {
    public static let shared = EditorRenderCacheManager()

    private let memoryPressureSource: DispatchSourceMemoryPressure

    private init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler {
            let events = source.data
            if events.contains(.critical) {
                Self.shrinkAllRenderCaches(aggressive: true)
            } else if events.contains(.warning) {
                Self.shrinkAllRenderCaches(aggressive: false)
            }
        }
        source.resume()
        self.memoryPressureSource = source
    }

    /// Ensures the process-wide memory pressure listener is installed.
    public func installIfNeeded() {
        _ = self
    }

    /// Aggressively evicts all cached bitmaps across EditorKit's shared render caches.
    public func trimAllCaches() {
        Self.shrinkAllRenderCaches(aggressive: true)
    }

    /// Shrinks EditorKit's shared bitmap caches.
    ///
    /// - Parameter aggressive: When `true` (last editor session closed or critical memory pressure),
    ///   evicts all cached bitmaps. When `false` (memory warning), trims caches to 25% of their budget.
    public static func shrinkAllRenderCaches(aggressive: Bool) {
        if aggressive {
            FrameCompositor.shrinkRenderCaches(toFraction: 0)
            DeviceFrameRenderer.shared.shrinkCache(toCostBytes: 0)
            SubtitleRenderer.shared.shrinkCache(toCostBytes: 0)
        } else {
            FrameCompositor.shrinkRenderCaches(toFraction: 0.25)
            DeviceFrameRenderer.shared.shrinkCache(toCostBytes: DeviceFrameRenderer.defaultMaxCacheCostBytes / 4)
            SubtitleRenderer.shared.shrinkCache(toCostBytes: SubtitleRenderer.defaultMaxCacheCostBytes / 4)
        }
    }
}
