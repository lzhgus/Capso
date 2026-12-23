import Foundation
import os

/// Zero-overhead `OSSignposter` wrapper for profiling cold-start, capture,
/// export, and frame-render intervals in Instruments (Time Profiler / Points
/// of Interest).
///
/// When no Instruments / OSLog tracing session is active, `OSSignposter.isEnabled`
/// evaluates to `false` via a fast atomic load in `libsystem_trace`, short-circuiting
/// signpost ID generation and interval recording with zero heap allocations.
public enum PerformanceSignpost {
    public static let subsystem = "com.awesomemacapps.capso"

    public enum Category: String, CaseIterable, Sendable {
        case coldStart = "ColdStart"
        case capture = "Capture"
        case export = "Export"
        case frameRender = "FrameRender"

        @inline(__always)
        public var signposter: OSSignposter {
            switch self {
            case .coldStart: PerformanceSignpost.coldStart
            case .capture: PerformanceSignpost.capture
            case .export: PerformanceSignpost.export
            case .frameRender: PerformanceSignpost.frameRender
            }
        }
    }

    public static let coldStart = OSSignposter(
        subsystem: subsystem,
        category: Category.coldStart.rawValue
    )
    public static let capture = OSSignposter(
        subsystem: subsystem,
        category: Category.capture.rawValue
    )
    public static let export = OSSignposter(
        subsystem: subsystem,
        category: Category.export.rawValue
    )
    public static let frameRender = OSSignposter(
        subsystem: subsystem,
        category: Category.frameRender.rawValue
    )

    /// Opaque handle returned by ``beginInterval(_:name:)`` and consumed by
    /// ``endInterval(_:name:_:)``. Carries `nil` when tracing is disabled.
    public struct IntervalHandle: @unchecked Sendable {
        fileprivate let state: OSSignpostIntervalState?

        @inline(__always)
        public var isActive: Bool { state != nil }

        fileprivate init(state: OSSignpostIntervalState?) {
            self.state = state
        }
    }

    @inline(__always)
    public static func isEnabled(for category: Category) -> Bool {
        category.signposter.isEnabled
    }

    /// Begins a signpost interval with a static name.
    /// Returns an inactive handle without generating a signpost ID when tracing is disabled.
    @inline(__always)
    public static func beginInterval(
        _ category: Category,
        name: StaticString
    ) -> IntervalHandle {
        let signposter = category.signposter
        guard signposter.isEnabled else {
            return IntervalHandle(state: nil)
        }
        let id = signposter.makeSignpostID()
        return IntervalHandle(state: signposter.beginInterval(name, id: id))
    }

    /// Ends a previously started signpost interval. No-op when `handle` is inactive.
    @inline(__always)
    public static func endInterval(
        _ category: Category,
        name: StaticString,
        _ handle: IntervalHandle
    ) {
        guard let state = handle.state else { return }
        category.signposter.endInterval(name, state)
    }

    /// Measures a synchronous closure inside a signpost interval.
    @inline(__always)
    public static func withInterval<T, E: Error>(
        _ category: Category,
        name: StaticString,
        body: () throws(E) -> T
    ) throws(E) -> T {
        let signposter = category.signposter
        guard signposter.isEnabled else {
            return try body()
        }
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return try body()
    }

    /// Measures an async closure inside a signpost interval while inheriting the caller's actor isolation.
    @inline(__always)
    public static func withAsyncInterval<T, E: Error>(
        _ category: Category,
        name: StaticString,
        isolation: isolated (any Actor)? = #isolation,
        body: () async throws(E) -> T
    ) async throws(E) -> T {
        let signposter = category.signposter
        guard signposter.isEnabled else {
            return try await body()
        }
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return try await body()
    }

    /// Emits a point-in-time signpost event. No-op when tracing is disabled.
    @inline(__always)
    public static func emitEvent(
        _ category: Category,
        name: StaticString
    ) {
        let signposter = category.signposter
        guard signposter.isEnabled else { return }
        signposter.emitEvent(name, id: signposter.makeSignpostID())
    }
}
