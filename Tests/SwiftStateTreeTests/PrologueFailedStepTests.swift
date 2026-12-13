// A step whose prologue takes a posted failure and fails the land runs no body (#1425, the second
// track's findings on #1430): a decision made before the step (a fold, a stop's check, an attach)
// is not acted on after the land failed. Rows red first, from the second track's probes.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

private func censusFailure(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

private final class CensusTransport: LandKeeperTransport, Sendable {
    let onWitness: @Sendable () -> Void
    let onPhase: @Sendable () -> InTurnSyncResult
    /// Every call the keeper makes on this port, by name, when set.
    let calls: EventLog?

    init(
        onWitness: @escaping @Sendable () -> Void = {},
        onPhase: @escaping @Sendable () -> InTurnSyncResult = { .notRequested },
        calls: EventLog? = nil
    ) {
        self.onWitness = onWitness
        self.onPhase = onPhase
        self.calls = calls
    }

    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { calls?.append("witness"); onWitness(); return true }
    var recordsInTurnSyncFolds: Bool { calls?.append("recordsInTurnSyncFolds"); return false }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?) -> InTurnSyncOutput {
        calls?.append("syncPhase")
        return InTurnSyncOutput(onPhase())
    }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async { calls?.append("sendEvent") }
    func landDidFail(_ failure: LandFailure) async { calls?.append("landDidFail") }
    func onLandDestroyed() async { calls?.append("onLandDestroyed") }
    func waitForWriterDrainForInTurnSync() async {}
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        InStepJoinAdmission(.notAdmitted)
    }
}

@Suite("A step whose prologue failed the land runs no body (#1425)", .serialized, .timeLimit(.minutes(2)))
struct PrologueFailedStepTests {
    /// Finding 5: the sync handler posts, and the fold decided after it is not published.
    @Test("a failure the sync handler posted stops the fold")
    func syncHandlerCannotFoldAfterPostingFailure() async throws {
        let box = PrologueKeeperBox()
        let definition = Land("review-fold", using: PrologueState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                StateSync(every: .seconds(3600)) { _, _ in box.note(censusFailure("before fold")) }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: CensusTransport()) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        let core = try #require(keeper.liveTurns)
        let now = ContinuousClock.now
        await core.driveSyncDueForTesting(now: now, tickDeadline: now.advanced(by: .milliseconds(1)))
        #expect(await keeper.foldedSyncs == 0, "StateSync posted before the fold decision")
    }

    /// Finding 3 (S1): the cause posted first wins over a phase's later `.landFailed`.
    @Test("a failure posted during the phase wins over the phase's own later failure")
    func olderMailboxFailureWinsOverPhaseFailure() async throws {
        let box = PrologueKeeperBox()
        let definition = Land("review-cause", using: PrologueState.self) { Rules {} }
        let port = CensusTransport(onPhase: {
            box.note(censusFailure("posted first"))
            return .landFailed(censusFailure("phase failed second"))
        })
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        _ = await keeper.syncTurnNow(via: port, reason: .syncNow)
        #expect(keeper.failure?.detail == "posted first")
    }

    /// Finding 2: the stop's check ran before the step whose prologue failed the land.
    @Test("a tick land's stop records no shutdown tick after its step's prologue failed the land")
    func tickLandDoesNotRecordShutdownAfterPrologueFailure() async throws {
        let definition = Land("review-shutdown", using: PrologueState.self) {
            Rules {}
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let keeper = LandKeeper( // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
            definition: definition, initialState: PrologueState(), enableLiveStateHashRecording: true,
            autoStartLoops: false, landID: "review-shutdown:\(UUID().uuidString)"
        )
        await keeper.awaitInitialization()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        await keeper.setInTurnProbeForTesting { [weak keeper] label in
            if label == "shutdown-stop-gate" { keeper?.notePendingFailure(censusFailure("before shutdown step")) }
        }
        await keeper.forceShutdown()
        #expect(keeper.failure?.detail == "before shutdown step")
        let entries = await recorder.getAllFrames().flatMap(\.lifecycleEvents).map(\.kind)
        #expect(!entries.contains("shutdown"))
    }

    /// Finding 7 (S2): the settle whose own step applied the failure answers `.failed`.
    @Test("a settle whose step applied the failure answers .failed")
    func settleReportsFailureAppliedByItsOwnEntry() async throws {
        let definition = Land("review-settle", using: PrologueState.self) { Rules {} }
        let port = CensusTransport()
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let outcome = await postAndSettle(core, keeper, port)
        if case let .failed(failure) = outcome {
            #expect(failure.detail == "settle mail")
        } else {
            Issue.record("Expected the settle that applied the mail to return .failed, got \(outcome)")
        }
    }

    /// #1498: the noted failure's check, a later entry, finds a land the settle's own prologue
    /// already failed and applies nothing. The check is held until the settle answered, then
    /// let go: the port hears one failure, and the first cause stays.
    @Test("the noted failure's check after a step that applied it applies nothing (#1498)")
    func failureCheckAfterAppliedFailureIsANoOp() async throws {
        let definition = Land("review-check", using: PrologueState.self) { Rules {} }
        let calls = EventLog()
        let port = CensusTransport(calls: calls)
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: port) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        let check = TestGate()
        defer { check.open() }
        await keeper.installHolds { point in if point == .landFailureCheck { await check.arrive() } }
        let core = try #require(keeper.liveTurns)
        let outcome = await postAndSettle(core, keeper, port)
        guard case .failed = outcome else {
            Issue.record("Expected the settle to apply the failure, got \(outcome)")
            return
        }
        // The prologue's application set the land's failure itself, before the check ran.
        #expect(keeper.failure?.detail == "settle mail")
        try #require(await check.waitForArrivals(1), "the mail's step started the check")
        check.open()
        #expect(await withinHangBound { _ = await core.waitForQuiescence(.effects) }, "the check never returned")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(calls.events.filter { $0 == "landDidFail" }.count == 1, "one failure told: \(calls.events)")
        // The check carries the same failure, so this shows the land's failure unchanged, not
        // which of two causes won.
        #expect(keeper.failure?.detail == "settle mail", "the land's failure is unchanged")
    }

    /// Finding 6: the attach binds the port (the teardown's `landDidFail` needs it) but calls it no more.
    @Test("an attach on a land its step failed calls no port")
    func attachDoesNotProbePortAfterEntryAppliedFailure() async throws {
        let definition = Land("review-attach", using: PrologueState.self) { Rules {} }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        let calls = EventLog()
        let port = CensusTransport(calls: calls)
        let core = try #require(keeper.liveTurns)
        await postAndAttach(core, keeper, port)
        #expect(keeper.failure?.detail == "attach mail")
        #expect(calls.events.isEmpty, "attach called a port after failing the land: \(calls.events)")
        // The attach still binds the port: the failure's teardown closes through it (the teardown
        // port is the attached transport), and nothing else goes out on it, no state or event frame.
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(calls.events.contains("landDidFail"), "the teardown's close reached the attached port: \(calls.events)")
        #expect(Set(calls.events).isSubset(of: ["landDidFail", "onLandDestroyed"]), "\(calls.events)")
    }

    /// Codex r2 F2 (#698's rule): the attach's entry prologue fails the land with port A
    /// attached and closes A's gate; the attach then binds B, or detaches. A, the port the
    /// failure closed, is the teardown's: it hears the failure and the destruction. B, bound to
    /// a failed land, has its gate closed in the attach's step, before anything else reaches it,
    /// and hears the end only (Codex r3 on #1430).
    @Test("the port a failure closed at an attach's prologue is told the failure and the end", arguments: [false, true])
    func attachAfterPrologueFailureTellsTheClosedPort(detach: Bool) async throws {
        let definition = Land("review-attach-old-port", using: PrologueState.self) { Rules {} }
        let oldCalls = EventLog()
        let newCalls = EventLog()
        let old = CensusTransport(calls: oldCalls)
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: old) // keeper-entry: allow the row drives the raw keeper's core, ports or hooks at a chosen point (#1425)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        await postAndAttach(core, keeper, detach ? nil : GateLoggingTransport(calls: newCalls))
        #expect(keeper.failure?.detail == "attach mail")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(oldCalls.events.filter { $0 == "landDidFail" }.count == 1, "the closed port's notices: \(oldCalls.events)")
        #expect(oldCalls.events.filter { $0 == "onLandDestroyed" }.count == 1, "the closed port's notices: \(oldCalls.events)")
        #expect(!newCalls.events.contains("landDidFail"), "the port bound after the failure took its notice: \(newCalls.events)")
        if !detach {
            #expect(newCalls.events == ["closeOutputs", "onLandDestroyed"], "the port bound after the failure: its gate closed first, then the end: \(newCalls.events)")
        }
    }
}

private func postAndSettle(_ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>, _ port: CensusTransport) -> KeeperSettleTurnOutcome {
    keeper.notePendingFailure(censusFailure("settle mail"))
    return core.settleTurn(via: port, fence: KeeperSettleFence(generation: 1, deadline: .now.advanced(by: .seconds(1))))
}

/// A port that logs every call, its gate's close included.
private final class GateLoggingTransport: LandKeeperTransport, Sendable {
    let calls: EventLog
    init(calls: EventLog) { self.calls = calls }
    func closeOutputs(for failure: LandFailure) { calls.append("closeOutputs") }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { calls.append("witness"); return true }
    var recordsInTurnSyncFolds: Bool { calls.append("recordsInTurnSyncFolds"); return false }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?) -> InTurnSyncOutput {
        calls.append("syncPhase")
        return InTurnSyncOutput(.notRequested)
    }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async { calls.append("sendEvent") }
    func landDidFail(_ failure: LandFailure) async { calls.append("landDidFail") }
    func onLandDestroyed() async { calls.append("onLandDestroyed") }
    func waitForWriterDrainForInTurnSync() async {}
    func admitJoiningSessionInStep(
        playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?,
        entryGeneration: Epoch, recordsSyncStream: Bool
    ) -> InStepJoinAdmission {
        calls.append("admit")
        return InStepJoinAdmission(.notAdmitted)
    }
}

private func postAndAttach(_ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>, _ port: (any LandKeeperTransport)?) {
    keeper.notePendingFailure(censusFailure("attach mail"))
    core.setTransport(port)
}
