// Tests/SwiftStateTreeTransportTests/TransportCloseObservation.swift
//
// A "the connection was not closed" check passes vacuously when the close is still on its way.
// `awaitPendingClose` makes such a check after a pending close has run.

import Foundation
import Testing
@testable import SwiftStateTreeTransport
import SwiftStateTree

extension WebSocketTransport {
    /// If a close is pending for `sessionID`, waits (through `waitUntilClosed`, the test
    /// connection's own close signal) until it ran, so that a following "not closed" check can't
    /// pass before it.
    ///
    /// Whether a close is pending is read from the transport, synchronously: a probe frame sent to
    /// the session is counted as dropped when the session's close marker is already queued
    /// (`framesDroppedAfterCloseMarker`) or its queue is gone (`framesDroppedMissingSession`), and
    /// goes to the connection otherwise. `flushSessionQueues` can't stand in: the close marker's
    /// `handleDisconnection` releases the flush waiters before the connection's `close()` ran,
    /// which is a Task of its own after the drain ended.
    ///
    /// A session that is gone for another reason (a disconnect that no close followed) isn't told
    /// from a closed one: `waitUntilClosed` is bounded, so the check after it fails then.
    func awaitPendingClose(
        for sessionID: SessionID,
        waitUntilClosed: () async -> Void
    ) async {
        let afterMarker = framesDroppedAfterCloseMarker
        let missing = framesDroppedMissingSession
        send(Data("close-probe".utf8), to: .session(sessionID))
        if framesDroppedAfterCloseMarker != afterMarker || framesDroppedMissingSession != missing {
            await waitUntilClosed()
        }
    }
}
