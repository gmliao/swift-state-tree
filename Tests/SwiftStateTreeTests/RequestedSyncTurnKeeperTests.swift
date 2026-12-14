// Tests/SwiftStateTreeTests/RequestedSyncTurnKeeperTests.swift
//
// The keeper's requested sync turns (#546 L2a), against a fake in-turn transport: a committed
// phase that reports events still queued (`keepsEvents`) gets one sync-only turn right after
// its turn on a land without periodic sync, and none on a land with periodic sync. The
// adapter's in-turn phase reads its event queue synchronously, so no adapter test reaches this
// rule. It preserves the off adapter's post-cycle follow-up, whose tests went with that adapter
// in #546 L2c.

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct RequestedSyncTurnKeeperState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

private func requestedSyncTurnKeeperLand(periodic: Bool) -> LandDefinition<RequestedSyncTurnKeeperState> {
    if periodic {
        return Land("requested-sync-turn-keeper", using: RequestedSyncTurnKeeperState.self) {
            Lifetime {
                StateSync(every: .seconds(3600)) { _, _ in }
            }
        }
    }
    return Land("requested-sync-turn-keeper", using: RequestedSyncTurnKeeperState.self) {
        Rules {}
    }
}

/// In-turn transport whose first `keptPhases` committed phases report events still queued.
private final class KeptEventsReportingTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var keptLeft: Int
    private var phases = 0

    init(keptPhases: Int) { keptLeft = keptPhases }

    /// Sync phases the keeper ran.
    var phaseCount: Int { lock.withLock { phases } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        guard includeSync else { return InTurnSyncOutput(.notRequested) }
        let kept: Bool = lock.withLock {
            phases += 1
            guard keptLeft > 0 else { return false }
            keptLeft -= 1
            return true
        }
        return InTurnSyncOutput(.committed(clearDirtyFlags: true), syncStream: [], keepsEvents: kept)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

@Suite("The keeper's requested sync turns (#546 L2a)", .timeLimit(.minutes(2)))
struct RequestedSyncTurnKeeperTests {
    @Test("A commit that keeps events gets one sync-only turn after it, without periodic sync only", arguments: [false, true])
    func keptEventsRequestOneTurn(periodic: Bool) async throws {
        let transport = KeptEventsReportingTransport(keptPhases: 1)
        let keeper = LandKeeper<RequestedSyncTurnKeeperState>(
            definition: requestedSyncTurnKeeperLand(periodic: periodic),
            initialState: RequestedSyncTurnKeeperState(),
            // A sync loop that doesn't start isn't periodic sync; hourly, it never fires here.
            autoStartLoops: periodic
        )
        await keeper.setTransport(transport)
        #expect(await keeper.hasPeriodicSync == periodic)

        #expect(await keeper.syncTurnNow(attachment: keeper.attachmentForTesting, reason: .syncNow) == .committed(clearDirtyFlags: true))
        #expect(await keeperWaitWithinBound { await keeper.waitForRequestedSyncTurnsForTesting() }, "the requested turns never retired")
        let kept = await keeper.requestedSyncTurnsForTesting[.keptEvents, default: 0]
        if periodic {
            // The next periodic phase delivers them: no request.
            #expect(kept == 0)
            #expect(transport.phaseCount == 1)
        } else {
            // One more phase, which keeps nothing: no further request.
            #expect(kept == 1)
            #expect(transport.phaseCount == 2)
        }
        #expect(await !keeper.hasRequestedSyncWorkForTesting)
    }

    @Test("A request with no attachment, or a retired one, runs nothing (#1522 §5.1)")
    func requestWithoutACurrentAttachmentIsSkipped() async throws {
        let bound = KeptEventsReportingTransport(keptPhases: 0)
        let other = KeptEventsReportingTransport(keptPhases: 0)
        let keeper = LandKeeper<RequestedSyncTurnKeeperState>(
            definition: requestedSyncTurnKeeperLand(periodic: false),
            initialState: RequestedSyncTurnKeeperState(),
            autoStartLoops: false
        )
        await keeper.setTransport(bound)
        #expect(await keeper.syncTurnNow(attachment: nil, reason: .syncNow) == .skipped)
        #expect(other.phaseCount == 0)
        let attachment = await keeper.attachmentForTesting
        #expect(await keeper.syncTurnNow(attachment: attachment, reason: .syncNow) == .committed(clearDirtyFlags: true))
        #expect(bound.phaseCount == 1)
        // A detach retires the attachment: a request presenting it runs nothing.
        await keeper.detachTransport()
        #expect(await keeper.syncTurnNow(attachment: attachment, reason: .syncNow) == .skipped)
        #expect(bound.phaseCount == 1)
    }
}

/// `withinHangBound` for this target, which doesn't depend on the test support module: true
/// when `wait` returned on its own, false when the bound passed first (it cancels `wait`, which
/// returns on cancellation).
private func keeperWaitWithinBound(_ wait: @escaping @Sendable () async -> Void) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            await wait()
            return true
        }
        group.addTask {
            try? await safeTaskSleep(for: .seconds(60))
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}
