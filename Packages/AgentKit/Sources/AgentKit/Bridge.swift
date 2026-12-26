import Darwin
import Foundation

/// One serial request stream per stdio client. Only the handshake is retained.
/// Reconnect before the next request, never retry an ambiguous write or read.
public final class AgentBridge {
    private let enabled: () -> Bool
    private let connect: () throws -> LineChannel
    private var channel: LineChannel?
    private var handshake: Data?
    private var initialized: Data?

    public convenience init(endpoint: AgentEndpoint, enabled: @escaping () -> Bool = { true },
                            launch: @escaping () -> Void) {
        self.init(endpoint: endpoint, enabled: enabled, launch: launch, verify: { _ = try PeerIdentity.verify($0) })
    }

    init(endpoint: AgentEndpoint, enabled: @escaping () -> Bool = { true },
         launch: @escaping () -> Void, verify: @escaping (Int32) throws -> Void) {
        self.enabled = enabled
        connect = {
            var launched = false
            for _ in 0..<100 {
                guard enabled() else { throw AgentFailure.disabled }
                if let stream = try? endpoint.connect() {
                    try verify(stream.fd)
                    return stream
                }
                if !launched {
                    launched = true
                    launch()
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            throw AgentFailure.disconnected
        }
    }

    private func open(replaying: Bool) throws -> LineChannel {
        if let channel, channel.connected { return channel }
        let stream = try connect()
        if replaying, let handshake {
            try stream.send(handshake)
            guard let reply = try stream.next(),
                  try JSONDecoder().decode(JSON.self, from: reply)["result"] != nil else {
                throw AgentFailure.disconnected
            }
            if let initialized { try stream.send(initialized) }
        }
        channel = stream
        return stream
    }

    func forward(_ line: Data) throws -> Data? {
        let message = try? JSONDecoder().decode(JSON.self, from: line)
        let method = message?["method"]?.string
        let notification = message?["id"] == nil && method != nil && message?["jsonrpc"] == "2.0"
        do {
            guard enabled() else { throw AgentFailure.disabled }
            let stream = try open(replaying: method != "initialize")
            try stream.send(line)
            if notification {
                if method == "notifications/initialized" { initialized = line }
                return nil
            }
            guard let reply = try stream.next(limit: 256 * 1024 * 1024) else { throw AgentFailure.disconnected }
            if method == "initialize", try JSONDecoder().decode(JSON.self, from: reply)["result"] != nil {
                handshake = line
                initialized = nil
            }
            return reply
        } catch {
            channel = nil
            guard !notification else { return nil }
            let failure: AgentFailure = enabled() ? .disconnected : .disabled
            return try JSON.error(message?["id"] ?? .null, -32000, failure.message).data()
        }
    }

    public func run() throws {
        signal(SIGPIPE, SIG_IGN)
        let input = LineChannel(STDIN_FILENO, ownsDescriptor: false)
        let output = LineChannel(STDOUT_FILENO, ownsDescriptor: false)
        while let line = try input.next() {
            if let response = try forward(line) { try output.send(response) }
        }
    }
}
