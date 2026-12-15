// Tests/SwiftStateTreeTransportTests/TransportStopOrderTests.swift
//
// #1580: the transport's stop closed its sessions, then delivered their disconnects, one after
// another in the session map's iteration order, which follows the process's hash seed. Each
// process closed and left the same sessions in a different order. The stop walks them by
// session ID now. Run the row in separate processes: one process has one seed.

import Foundation
import Testing
@testable import SwiftStateTreeTransport
import SwiftStateTree

/// Records, in one list, the order the stop closes connections and delivers disconnects.
private actor StopOrderLog: TransportDelegate {
    private(set) var closes: [String] = []
    private(set) var leaves: [String] = []

    func closed(_ session: String) { closes.append(session) }
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {}
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async { leaves.append(sessionID.rawValue) }
    func onMessage(_ message: Data, from sessionID: SessionID) async {}
}

private actor StopOrderConnection: WebSocketConnection {
    let session: String
    let log: StopOrderLog
    init(session: String, log: StopOrderLog) { self.session = session; self.log = log }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws { await log.closed(session) }
    func close(with close: SessionClose) async throws { await log.closed(session) }
}

@Suite("The transport's stop walks its sessions by session ID (#1580)", .timeLimit(.minutes(2)))
struct TransportStopOrderTests {
    @Test("the stop closes, then disconnects, its sessions in session-ID order")
    func stopClosesAndLeavesInSessionOrder() async throws {
        let transport = WebSocketTransport()
        let log = StopOrderLog()
        await transport.setDelegate(log)
        for n in [5, 3, 1, 4, 2] {
            let session = "s\(n)"
            let connection = StopOrderConnection(session: session, log: log)
            #expect(await transport.handleConnection(sessionID: SessionID(session), connection: connection, authInfo: nil) == .accepted)
        }

        await transport.stop(closingWith: .goingAway)

        let expected = ["s1", "s2", "s3", "s4", "s5"]
        #expect(await log.closes == expected)
        #expect(await log.leaves == expected)
    }
}
