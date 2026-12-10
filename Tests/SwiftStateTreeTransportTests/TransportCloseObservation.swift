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
    /// A close reaches the transport by one of three routes, and each is waited for before the
    /// check (#419):
    /// - behind queued frames in the adapter's outbound writer (`closeSessionBehindQueuedFrames`):
    ///   `waitForOutboundIdleForTesting` returns once the writer handed it to the transport;
    /// - from an unstructured Task (`closeSessionDetached`, a supersede's fallback):
    ///   `waitForDetachedClosesForTesting` returns once that Task came back from the transport,
    ///   so the connection is closed by then. It needs `trackDetachedClosesForTesting()` on the
    ///   adapter before the close starts (the fixture does it in `make`);
    /// - directly on the transport (`closeSessionAfterQueuedFrames`): read from the transport,
    ///   synchronously. A probe frame sent to the session is counted as dropped when the
    ///   session's close marker is already queued (`framesDroppedAfterCloseMarker`) or its queue
    ///   is gone (`framesDroppedMissingSession`), and goes to the connection otherwise.
    ///
    /// `flushSessionQueues` can't stand in for the probe: the close marker's own
    /// `handleDisconnection` releases the flush waiters before the connection's `close()` ran,
    /// which is a Task of its own after the drain ended.
    ///
    /// A session that is gone for another reason (a disconnect that no close followed) isn't told
    /// from a closed one: `waitUntilClosed` is bounded, so the check after it fails then.
    func awaitPendingClose(
        for sessionID: SessionID,
        adapter: TransportAdapter,
        waitUntilClosed: () async -> Void
    ) async {
        await adapter.waitForOutboundIdleForTesting()
        await adapter.waitForDetachedClosesForTesting()
        let afterMarker = framesDroppedAfterCloseMarker
        let missing = framesDroppedMissingSession
        send(Data("close-probe".utf8), to: .session(sessionID))
        if framesDroppedAfterCloseMarker != afterMarker || framesDroppedMissingSession != missing {
            await waitUntilClosed()
        }
    }
}
