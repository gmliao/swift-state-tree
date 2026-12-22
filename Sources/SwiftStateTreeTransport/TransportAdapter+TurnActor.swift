import Foundation
import SwiftStateTree
import SwiftStateTurns
import Synchronization

/// `TransportAdapter` on the turn core (#546 B1; plan
/// `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §3): a `TurnActor` on the keeper's
/// executor, as the keeper's own core is (`LiveLandTurns`).
extension TransportAdapter: TurnActor {
    package typealias M = AdapterMachine

    @concurrent package nonisolated func perform(_ effect: AdapterMachine.Effect) async -> AdapterMachine.Input? {
        switch effect {
        case let .actionSubmit(id, context): await submitActionWork(id, context)
        case let .actionAwait(id, context, sequence): await awaitActionWork(id, context, sequence)
        case .landFailureSubmit(let failure): await wakeAfterActionFailure(failure)
        case .flow(let seam, let call): .result(seam, await flowRun(seam, call, behavior: flowBehavior))
        // The debug freeze's requests (#1312 M4): reads and keeper calls only; each result is a
        // step's input, whose step re-reads the record.
        case .freezeSettle(let generation, let settleDeadline):
            .freezeSettleResult(generation: generation, await freezeSettleWork(generation: generation, settleDeadline: settleDeadline))
        case .freezeKeeperResume(let generation):
            await freezeKeeperResumeWork(generation: generation)
        case .freezeResumeSync(let generation, let runSyncNow):
            .freezeResumeSynced(generation: generation, continues: await freezeResumeSyncWork(runSyncNow: runSyncNow))
        case .freezeJoinSync(let generation):
            await freezeJoinSyncWork(generation: generation)
        // An inbound drain's dispatch (#1312 M1, plan §2.2): the hold sits between this hop and
        // the dispatch's entry check (row m2), which runs in the segment that starts the routing.
        case let .inboundDispatch(drain, sessionID, frame):
            await inboundDispatchWork(drain: drain, sessionID: sessionID, frame: frame)
        }
    }

    private nonisolated func wakeAfterActionFailure(_ failure: LandFailure) async -> AdapterMachine.Input? {
        await submitNotedFailure(failure)
        return nil
    }

    package func flush(_ outputs: consuming [AdapterMachine.Output]) {
        for output in outputs {
            #if DEBUG
            _ = adapterTraceForTesting?(.delivery(output))
            #endif
            switch output {
            case let .actionAnswer(context, outcome): flushActionAnswer(context, outcome)
            case .actionFinished: noteActionResponseFinished()
            case .lagViewNeeded(let epoch): runSyncLagTimerPass(epoch: epoch)
            case let .flipTimeoutDue(session, ticket): startFlipTimeout(sessionID: session, ticket: ticket)
            case .freezeReleased(let generation):
                // In the release's segment, as today's release reads it (TA's `runSyncNow`).
                coreSend("debugFreezeReleased", .freezeResumeStart(generation: generation, keepsEvents: debugFreezeKeepsEventsUnsent))
            case .freezeAutoResumed(let count):
                logFreezeAutoResumed(count: count)
            case .recoverEntryNotices: entryNoticeSink.recoverAfterMailboxTake()
            case .decideJoinAnswer(let identity): decideJoinAnswer(identity)
            case let .clearPlayerAfterJoinLeave(session, player): clearPlayerAfterJoinLeave(session, player)
            case let .clearPlayerAfterDisconnect(session, player): clearPlayerAfterDisconnect(session, player)
            case let .reconcileEntries(entries, mark): reconcileEntries(entries, mark: mark)
            case let .retireSessionsOfEntry(player, generation): retireSessions(of: player, entry: generation)
            #if DEBUG
            case .nestedEntryProbe:
                if let body = coreSegmentBodyForTesting {
                    coreSegmentBodyForTesting = nil
                    body(self)
                } else if nestedEntryProbeInRead { core.read { _ in noteNestedEntryProbe() } } else { noteNestedEntryProbe() }
            #endif
            }
        }
    }

    /// An inbound drain's dispatch of one popped frame: the test holds around it, the routing,
    /// then the result that steps the drain's next pop.
    @concurrent nonisolated func inboundDispatchWork(drain: UInt64, sessionID: SessionID, frame: Data) async -> AdapterMachine.Input {
        await flowBehavior.holds.at(.inboundDrainDispatch)
        await dispatchDrainedInbound(frame, from: sessionID, drain: drain)
        await flowBehavior.holds.at(.inboundDrainDispatched)
        return .inboundDispatched(drain: drain)
    }

    /// Whether a background sync (a flow) is live.
    var hasLiveBackgroundSyncs: Bool { lagRead("hasLiveBackgroundSyncs") { $0.hasBackgroundWork } ?? false }

    /// Whether the lag timer's sync request of `epoch` is live, or ended with its worker still
    /// out (one in flight per epoch). A refused read answers true, so nothing is requested.
    func lagSyncLive(epoch: UInt64) -> Bool {
        lagRead("lagSyncLive") { $0.lagSyncLive(epoch: epoch) } ?? true
    }

    /// Tests: the membership lanes' places (each session lane's owner and queue, and
    /// `.membership`'s), as the begin's step wrote them.
    func membershipLanesForTesting() -> MembershipLanesSnapshot {
        core.read { MembershipLanesSnapshot(sessions: $0.sessionLanes, land: $0.landLane) }
    }

    /// Tests (debug builds): calls `observe` at the end of each of the core's segments, on the
    /// adapter, with how many callers are parked on a barrier and how many deadlines are live,
    /// so a test sees a gate's park as an event, and whether it armed a deadline (#1291).
    /// Observe-only. Returns whether it was installed: the core calls the hook in debug builds
    /// only, so a release build returns false and a test checks what depends on it only then.
    @discardableResult
    func observeParksForTesting(_ observe: @escaping @Sendable (_ parked: Int, _ liveDeadlines: Int) -> Void) -> Bool {
        #if DEBUG
        // Weak: the hook is stored on the core it reads.
        core.hooks.onBeforeCloseCheckForTesting = { [weak core] in
            guard let core else { return }
            observe(core.barrierWaitersForTesting, core.liveDeadlinesForTesting)
        }
        return true
        #else
        return false
        #endif
    }

    /// Tests: how many callers wait on `key` now.
    func waiterCountForTesting(_ key: AdapterMachine.BarrierKey) -> Int {
        guard case .count(let count) = query(.waiterCountForTesting(key)) else { return -1 }
        return count
    }

    func beginBackgroundSyncForTesting(lagEpoch: UInt64) {
        send(.lagSync(epoch: lagEpoch))
    }

    /// Tests: returns once no background sync is live, or when the caller's task is cancelled.
    func waitForBackgroundIdleForTesting() async {
        _ = try? await sendAndWait(.awaitIdle, cancellation: .cancelsCall)
    }
}

#if DEBUG
/// The adapter's nested-output count (`TransportAdapter.nestedOutputCountForTesting`, #1625 PR C).
///
/// The rule: a nested entry into the adapter's core (a keeper step's port call) emits no output.
/// Its outputs would be delivered only after the keeper's borrow, behind the domain's backlog,
/// so a post-check command emitted there runs late (B3-1c Q7). An apply that must act after its
/// check emits a `FlowOwed` command or returns its result to the caller (o1) instead.
package final class NestedOutputCount: Sendable {
    private let state = Mutex<(count: Int, sanctioned: Int, sanctioning: Bool)>((0, 0, false))

    package init() {}

    /// Nested entries that emitted an output, unsanctioned.
    package var count: Int { state.withLock { $0.count } }
    /// The same, under a test seam's sanction (`sanction(_:)`).
    package var sanctioned: Int { state.withLock { $0.sanctioned } }

    func note() {
        let unsanctioned: Bool = state.withLock {
            if $0.sanctioning { $0.sanctioned += 1; return false }
            $0.count += 1
            return true
        }
        if unsanctioned {
            assertionFailure("#1625 PR C: a nested entry into the adapter's core emitted an output; it is delivered only after the keeper's borrow, late under backlog (B3-1c Q7). Emit a FlowOwed command or return the result (o1) instead.")
        }
    }

    /// Runs `body` with nested outputs sanctioned: a test seam that builds one on purpose.
    func sanction(_ body: () -> Void) {
        state.withLock { $0.sanctioning = true }
        defer { state.withLock { $0.sanctioning = false } }
        body()
    }
}
#endif
