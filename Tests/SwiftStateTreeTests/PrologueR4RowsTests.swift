// Codex r4 on #1430 (#1425), as rows from mac-mini-2's probes at caadbba4: the step-end check on a
// land whose drain cause is set (a recorded shutdown), on an ended core, and a failure a flow's
// deadline takes into the engine on an idle keeper. Each traps at the step end's assert, or leaves
// the land failed with no teardown, without its fix.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport

private func r4Failure(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

/// The core, for a flow callback that posts to it.
private final class CoreReference: Sendable {
    private let stored = Mutex<LiveLandTurns?>(nil)
    var core: LiveLandTurns? { stored.withLock { $0 } }
    func set(_ core: LiveLandTurns) { stored.withLock { $0 = core } }
}

@Suite("Codex r4 on #1430: the step-end check on a set drain cause, an ended core and a deadline's take (#1425)", .serialized, .timeLimit(.minutes(2)))
struct PrologueR4RowsTests {
    /// A failure noted while a stop's shutdown turn waits on its record handoff: in production,
    /// `TransportAdapter`'s `closeAndNoteOutsideTurn` on a pending action response that fails to
    /// encode in that window. The stop's drain cause is already set, so `failLand` keeps it: the
    /// land ends as the stop's, the note stays unapplied, and the stop's own path requests the
    /// drain. A step between them (here a join sync request) is no failed land.
    @Test("a failure noted during a recorded shutdown's handoff: the stop ends the land, and no step traps")
    func recordedShutdownWithANotedFailure() async throws {
        let definition = Land("r4-recorded-shutdown", using: PrologueState.self) {
            Rules {}
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let keeper = LandKeeper( // keeper-entry: allow the row holds the recorded shutdown between keeper steps (#1425)
            definition: definition, initialState: PrologueState(), enableLiveStateHashRecording: true,
            autoStartLoops: false, landID: "r4-recorded-shutdown:\(UUID().uuidString)"
        )
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let handoff = WatermarkGate()
        defer { handoff.release() }
        await keeper.installHolds { point in
            if point == .turnRecord { await handoff.enterAndWait() }
        }
        let shutdown = Task { await keeper.forceShutdown() }
        guard await handoff.waitUntilEntered("the shutdown's record handoff") else { return }
        #expect(keeper.destructionCause == .forceShutdown)
        await Self.noteAndStep(core, keeper, r4Failure("noted during the shutdown's record handoff"))
        // After the step, before the stop goes on: the note is unapplied, and the land is the stop's.
        #expect(await Self.noted(core)?.detail == "noted during the shutdown's record handoff")
        #expect(keeper.failure == nil)
        handoff.release()
        await shutdown.value
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(keeper.destructionCause == .forceShutdown, "\(String(describing: keeper.destructionCause))")
        #expect(keeper.failure == nil, "the stop's cause stays the land's")
        #expect(await Self.drainRequested(core), "the stop's own path requested the drain")
    }

    /// Test hook only: a core ended by `.endCoreForTesting` asks no teardown, whatever is posted.
    @Test("a failure posted after the core ended: a later step doesn't trap")
    func endedCoreWithAPostedFailure() async throws {
        let definition = Land("r4-ended-core", using: PrologueState.self) { Rules {} }
        let keeper = LandKeeper( // keeper-entry: allow the row ends the core directly (#1425)
            definition: definition, initialState: PrologueState(), autoStartLoops: false
        )
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        _ = try await core.callNoted(.endCoreForTesting, cancellation: .ignoresCancel)
        await Self.postAndStep(core, r4Failure("posted after the core ended"))
        #expect(keeper.failure == nil)
        #expect(keeper.destructionCause == nil)
    }

    /// A flow's deadline whose onFailure posts the land's failure (test flows only: no production
    /// flow has a deadline, and no production onFailure posts). The engine takes the mail into its
    /// latch; the deadline's entry ends its step, which applies the failure and requests the
    /// teardown in that entry, with no later input.
    @Test("a failure a flow's deadline takes into the engine: its entry requests the teardown")
    func deadlineTakeRequestsTheTeardown() async throws {
        let definition = Land("r4-flow-deadline", using: PrologueState.self) { Rules {} }
        let reference = CoreReference()
        let parked = AsyncStream<Void>.makeStream()
        let failure = r4Failure("posted by the deadline's onFailure")
        let flow = FlowDefinition<KeeperModel>(
            name: "post-on-deadline",
            links: [.gate("wait", maxRuns: 1) { _, _, _, _ in
                parked.continuation.yield()
                return .wait(.drainEnded, timeout: .seconds(3600))
            }],
            hasCaller: true,
            onDrain: { _, _ in .failed(CancellationError()) },
            onSuperseded: { _, _ in .failed(CancellationError()) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in
                if case .deadline(link: 0)? = error as? FlowError {
                    _ = reference.core?.post(.landFailure(failure))
                }
                return .failed(error)
            }
        )
        let keeper = LandKeeper( // keeper-entry: allow the row installs a called test flow (#1425)
            flowTesting: definition, initialState: PrologueState(), flowDefinitions: [flow]
        )
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        reference.set(core)
        let call = Task {
            _ = try? await core.callNoted(.flowForTesting(.beginCalled(definition: 0, value: 0)), cancellation: .cancelsCall)
        }
        defer { call.cancel() }
        let reached = await withinHangBound { for await _ in parked.stream { return } }
        try #require(reached, "the flow never reached its gate")
        let end = await Self.expireTheDeadline(core)
        let state = try #require(end, "the flow armed no deadline")
        #expect(state.latched != nil, "the engine latched the posted failure")
        #expect(state.failure?.detail == failure.detail, "the entry applied it")
        #expect(state.drainRequested, "the teardown is requested in the deadline's entry")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        await call.value
    }

    /// The withdrawn-wait route (Review on #1430): a called flow's caller cancels while the flow
    /// waits, and its onCancelled posts the land's failure (test flows only). The engine takes
    /// the mail into its latch inside the wait end's entry; that entry ends its step, so the
    /// failure is applied and torn down with no later input (none comes: the keeper is idle).
    @Test("a failure a withdrawn flow wait's onCancelled posts: its entry requests the teardown")
    func withdrawnWaitTakeRequestsTheTeardown() async throws {
        let definition = Land("r4-flow-withdrawn", using: PrologueState.self) { Rules {} }
        let reference = CoreReference()
        let parked = AsyncStream<Void>.makeStream()
        let failure = r4Failure("posted by the withdrawn wait's onCancelled")
        let flow = FlowDefinition<KeeperModel>(
            name: "post-on-withdraw",
            links: [.gate("wait", maxRuns: 1) { _, _, _, _ in
                parked.continuation.yield()
                return .wait(.drainEnded, timeout: nil)
            }],
            hasCaller: true,
            onDrain: { _, _ in .failed(CancellationError()) },
            onSuperseded: { _, _ in .failed(CancellationError()) },
            onCancelled: { _, _ in
                _ = reference.core?.post(.landFailure(failure))
                return .failed(CancellationError())
            },
            onFailure: { _, _, error in .failed(error) }
        )
        let keeper = LandKeeper( // keeper-entry: allow the row installs a called test flow (#1425)
            flowTesting: definition, initialState: PrologueState(), flowDefinitions: [flow]
        )
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        reference.set(core)
        let call = Task {
            _ = try? await core.callNoted(.flowForTesting(.beginCalled(definition: 0, value: 0)), cancellation: .cancelsCall)
        }
        let reached = await withinHangBound { for await _ in parked.stream { return } }
        try #require(reached, "the flow never reached its gate")
        // The caller's cancellation, entered in this isolated call, and read at its end before any
        // later step (a later mail step would tear it down too, and hide the entry's miss).
        let end = await Self.withdrawTheCaller(core)
        let state = try #require(end, "no flow instance with a caller")
        #expect(state.latched != nil, "the engine latched the posted failure")
        #expect(state.failure?.detail == failure.detail, "the entry applied it")
        #expect(state.drainRequested, "the teardown is requested in the withdrawal's entry")
        await call.value
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
    }

    /// The read comes after the synchronous segment the call ran. A fixture that also queued
    /// `.landFailureSubmitted` could have its own step request the teardown first and hide the
    /// entry's miss; these fixtures post only `.landFailure` (Review on #1430).
    /// Cancels the one flow caller's call in this isolated call (the core withdraws its wait and
    /// steps the wait end) and reads the entry's end before any other input steps.
    private static func withdrawTheCaller(_ owner: isolated LiveLandTurns) -> (failure: LandFailure?, latched: String?, drainRequested: Bool)? {
        let core = owner.core
        guard let caller = core.read({ $0.flows.records.values.compactMap(\.caller).first }) else { return nil }
        owner.callerCancelled(caller)
        return core.read { model in
            (owner.store.withSide { $0.failure }, model.flows.landFailure, model.drainRequested)
        }
    }

    /// The shared predicate's truth table (Codex r5 on #1430): it decides both the step end's
    /// assert and whether an entry ends its step, so one table pins both call sites. Row 3 is
    /// the applied failure (`setFailed` sets the drain flag too), which a check of the drain flag
    /// alone would hide.
    @Test("failedWithoutTeardown's truth table", arguments: [
        (1, true, true, true, true, true, false),
        (2, false, true, false, true, false, false),
        (3, false, true, true, false, false, true),
        (4, false, false, false, true, false, true),
        (5, false, false, false, false, true, true),
        (6, false, false, false, false, false, false),
    ])
    func failedWithoutTeardownTable(_ row: (Int, Bool, Bool, Bool, Bool, Bool, Bool)) {
        let (number, drainRequested, draining, failed, noted, latched, expected) = row
        let failure = r4Failure("truth table row \(number)")
        let result = KeeperModel.failedWithoutTeardown(
            drainRequested: drainRequested, draining: draining,
            failure: failed ? failure : nil, noted: noted ? failure : nil, latched: latched ? "latched" : nil
        )
        #expect(result == expected, "row \(number)")
    }

    private static func noteAndStep(_ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>, _ failure: LandFailure) {
        keeper.notePendingFailure(failure)
        core.sendNoted(.requestJoinSyncTurn)
    }

    private static func postAndStep(_ core: isolated LiveLandTurns, _ failure: LandFailure) {
        _ = core.post(.landFailure(failure))
        core.sendNoted(.requestJoinSyncTurn)
    }

    private static func noted(_ core: isolated LiveLandTurns) -> LandFailure? {
        core.keeperBehavior.flowReads?.notedFailure.failure
    }

    private static func drainRequested(_ core: isolated LiveLandTurns) -> Bool {
        core.core.read { $0.drainRequested }
    }

    /// The read comes after the synchronous segment the call ran. A fixture that also queued
    /// `.landFailureSubmitted` could have its own step request the teardown first and hide the
    /// entry's miss; these fixtures post only `.landFailure` (Review on #1430).
    /// Fires the armed deadline in this isolated call and reads the entry's end before any other
    /// input steps.
    private static func expireTheDeadline(_ owner: isolated LiveLandTurns) -> (failure: LandFailure?, latched: String?, drainRequested: Bool)? {
        let core = owner.core
        guard let deadline = core.sleeperTarget else { return nil }
        let sleeper = core.sleeper
        _ = owner.timerWoke(deadline, generation: core.sleeperGeneration, incarnation: core.incarnation)
        sleeper?.cancel()
        return core.read { model in
            (owner.store.withSide { $0.failure }, model.flows.landFailure, model.drainRequested)
        }
    }
}
