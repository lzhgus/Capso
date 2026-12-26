import Observation

/// Retain the user's preference across startup failures so the listener can be retried.
@MainActor @Observable
public final class AgentRuntime {
    public private(set) var enabled = false
    public private(set) var failure: (any Error)?
    @ObservationIgnored private var listener: AgentListener?
    private let start: () throws -> AgentListener

    public init(start: @escaping () throws -> AgentListener) {
        self.start = start
    }

    public func update(enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled {
            retry()
        } else {
            listener?.stop()
            listener = nil
            failure = nil
        }
    }

    public func retry() {
        guard enabled, listener == nil else { return }
        do {
            listener = try start()
            failure = nil
        } catch {
            failure = error
        }
    }
}
