// Tests/SwiftStateTreeTestSupport/ClientEventLog.swift

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// A fake WebSocket connection that records what its client received as one list, in order: an error
/// with its message, another transport message by its kind, a state frame, each close with its code.
/// For rows that compare the whole of it, closes among the frames (#1775).
package actor ClientEventLog: WebSocketConnection {
    package private(set) var events: [String] = []
    /// Arrives once per close; open, so a close never waits on it.
    private let closes: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()

    package init() {}

    package func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data) else {
            events.append("state")
            return
        }
        if case .error(let error) = message.payload {
            events.append("\(error.code): \(error.message)")
        } else {
            events.append("\(message.kind)")
        }
    }

    package func close() async throws { await noteClose(1000) }
    package func close(with close: SessionClose) async throws { await noteClose(close.code) }

    private func noteClose(_ code: UInt16) async {
        events.append("close \(code)")
        await closes.arrive()
    }

    /// Whether the connection was closed; false after the gate's hang bound.
    package func waitUntilClosed() async -> Bool { await closes.waitForArrivals(1) }
}
