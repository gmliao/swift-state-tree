// Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift

import Foundation
import SwiftStateTree

// MARK: - LandKeeperTransport Protocol Conformance

extension TransportAdapter: LandKeeperTransport, LandKeeperSettlePort {
    public func sendEventToTransport(_ event: AnyServerEvent, to target: SwiftStateTree.EventTarget) async {
        // TransportAdapter.sendEvent already accepts SwiftStateTree.EventTarget
        // and handles the conversion internally
        await self.sendEvent(event, to: target)
    }
    
    /// `true` only for this adapter's own keeper, whose executor it shares (`unownedExecutor`).
    public nonisolated func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        isAttached(to: keeper)
    }

    /// Called by a turn core in its join's step, on the shared executor: the admission, with the
    /// superseded sessions' clears returned instead of submitted (the keeper isn't called).
    public nonisolated func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            let clears = SyncStreamClearSink(recordsSyncStream: recordsSyncStream)
            let admission = adapter.admitJoiningSessionIsolated(playerID: playerID, clientID: clientID, sessionID: sessionID, joinSequence: joinSequence, entryGeneration: entryGeneration, clears: clears)
            return InStepJoinAdmission(admission, syncStreamDrafts: clears.drafts)
        }
    }

    /// Called by a turn core in the step that removes a kicked entry, on the shared executor
    /// (#1097 step 6): the old session's retirement, with its clear returned instead of
    /// submitted (the keeper isn't called).
    public nonisolated func retireSessionInStep(playerID: PlayerID, sessionID: SessionID, entryGeneration: Epoch, joiningSessionID: SessionID, recordsSyncStream: Bool) -> InStepSessionRetirement {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            let clears = SyncStreamClearSink(recordsSyncStream: recordsSyncStream)
            adapter.retireSessionIsolated(playerID: playerID, sessionID: sessionID, entryGeneration: entryGeneration, joiningSessionID: joiningSessionID, clears: clears)
            return InStepSessionRetirement(syncStreamDrafts: clears.drafts)
        }
    }

    /// Called by the keeper in its join, in the segment of the CanJoin decision.
    public nonisolated func refusesStaleJoin(playerID: PlayerID, sessionID: SessionID) -> Bool {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            return adapter.refusesStaleJoinIsolated(playerID: playerID, sessionID: sessionID)
        }
    }

    /// Called by the keeper inside the turn that applied the join inputs.
    public nonisolated func noteJoinInputsConsumed(_ results: [JoinInputResult]) {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            return adapter.noteJoinInputsConsumedIsolated(results)
        }
    }

    /// Read by the keeper inside its turn.
    public nonisolated var hasJoinsAwaitingSync: Bool {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            return adapter.hasJoinsAwaitingSyncIsolated()
        }
    }

    /// Returns once the writer holds no sync cycle element (and, in tests, once the forced
    /// back-pressure is off).
    /// True while this adapter profiles (`profilerCounters`); fixed for the adapter's life.
    public nonisolated var recordsInTurnSyncFolds: Bool { profilerCounters != nil }

    public nonisolated func noteInTurnSyncFold(_ fold: InTurnSyncFold) {
        profilerCounters?.recordSyncFold(fold)
    }

    public nonisolated func noteInTurnJoinSyncTick() {
        profilerCounters?.incrementSyncJoinTicks()
    }

    /// Returns on a cancel too: a core abandons the retry that waits here when a port attach
    /// rebinds (K2-2 commit 3c; the land's end once the core is ended, commit 4) and cancels
    /// its worker, and the writer's wait honours that. So does the test override's loop, which
    /// also ends once the writer is finished.
    public func waitForWriterDrainForInTurnSync() async {
        await outboundWriter.waitForSyncCycleDrain()
        while !Task.isCancelled, !outboundWriter.isFinished, writerBackPressureForcedForTesting() {
            try? await safeTaskSleep(for: .milliseconds(1))
        }
    }

    /// Called by the keeper inside its turn. `assumeIsolated` checks that this runs on the shared
    /// executor (it traps otherwise) and enters the adapter's isolation without a hop.
    public nonisolated func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            return adapter.runSyncPhaseInTurnIsolated(state: state, events: events, includeSync: includeSync, recording: recording)
        }
    }
    
    /// Called by the keeper inside its settle turn (#546 L2d-1), on the shared executor.
    /// `assumeIsolated` traps off that executor.
    package nonisolated func runSettlePhaseInTurn<S: StateNodeProtocol>(
        state: S,
        settle: InTurnSettle,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        assumeIsolated { adapter in
            // In the keeper's step (#1069): a retire stepped here is deferred out of it.
            adapter.keeperStepDepth += 1
            defer { adapter.keeperStepDepth -= 1 }
            return adapter.runSettlePhaseInTurnIsolated(state: state, settle: settle, recording: recording)
        }
    }

    /// The land failed (#535): the output gate closes, in the failing segment.
    public nonisolated func closeOutputs(for failure: LandFailure) {
        outputGate.close(failure)
    }

    /// The land failed (#535): returns once its sessions are closed with 4016. The keeper's
    /// destroy follows, then `onLandDestroyed`.
    ///
    /// With a host (`landFailureHook`), the host stops the instance: it detaches it, its router
    /// runs each session's leave (no OnLeave, the land has failed) and closes it with 4016, and
    /// the hook returns once that is done. The stop's destroy joins this land's teardown. Built
    /// directly, without a hook, the adapter closes every session it holds.
    public func landDidFail(_ failure: LandFailure) async {
        if let landFailureHook, await landFailureHook() { return }
        await closeSessionsForLandFailure(failure)
    }

    /// Called by the keeper after its destroy handlers ran (no more sync cycles). Stops the
    /// outbound writer, waits (bounded) for queued frames to reach the transport, then runs the
    /// land-destroyed callback. Frames issued after this are dropped and counted.
    public func onLandDestroyed() async {
        endSessionTicketsForTeardown()
        stopSyncLagTimer()
        await outboundWriter.finish(timeout: Self.outboundTeardownTimeout)
        await onLandDestroyedCallback?()
        // A transport of this land only (not a shared one, whose delegate is the router) holds
        // this adapter as its delegate while the adapter holds it: a reference cycle. This
        // instance releases it, only if it is still the delegate (#346). Any `Transport`.
        await transport.releaseDelegate(ifIdenticalTo: self)
    }
}

/// Row c (#1269): the keeper installs this adapter's entry notice sink when it binds the adapter.
extension TransportAdapter: KeeperEntryNoticeSinkOwner {}

// MARK: - The keeper's attachment (#1522 §3.4)

extension TransportAdapter: KeeperAttachedPort {
    /// Called by the keeper's attach step, on the shared executor: the attachment this adapter
    /// presents with each sync request from now on.
    package nonisolated func keeperAttached(_ attachment: KeeperAttachment) {
        assumeIsolated { $0.keeperAttachment = attachment }
    }
}
