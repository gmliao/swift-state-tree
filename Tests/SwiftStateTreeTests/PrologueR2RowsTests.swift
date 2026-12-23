// Codex r2's findings on #1430 (#1425 M1), as rows from a worker's probes at 21b975f5: the
// empty room's re-arm after the step's teardown request (F3), a sync due on a failed land (F4),
// and a resume's kick wait on a land its step failed (F5). F2 and F6 are in
// PrologueFailedStepTests and PrologueHelperRowsTests.

import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport

private func r2Failure(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

private final class R2Port: LandKeeperTransport {
    let calls = EventLog()

    func closeOutputs(for failure: LandFailure) { calls.append("closeOutputs") }
    func landDidFail(_ failure: LandFailure) async { calls.append("landDidFail") }
    func onLandDestroyed() async { calls.append("onLandDestroyed") }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func waitForWriterDrainForInTurnSync() async {}

    func admitJoiningSessionInStep(
        playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?,
        entryGeneration: Epoch, recordsSyncStream: Bool
    ) -> InStepJoinAdmission {
        InStepJoinAdmission(.notAdmitted)
    }

    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(.notRequested)
    }
}

@Suite("Codex r2 on #1430: steps after the prologue failed the land (#1425)", .timeLimit(.minutes(2)))
struct PrologueR2RowsTests {
    @Test("a failure posted while a step prunes the join rows: the step requests the teardown")
    func rearmFailureRequestsDrain() async throws {
        let definition = Land("r2-rearm", using: PrologueState.self) {
            Rules {
                CanJoin { _, session, _ in
                    if session.playerID == "refused" { throw JoinError.roomIsFull }
                    return .allow
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                DestroyWhenEmpty(after: .seconds(3600)) { _, _ in }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false) // keeper-entry: allow drive and read the exact step that prunes the join
        await keeper.awaitInitialization()
        let (player, client, originalSession) = (PlayerID("p0"), ClientID("c0"), SessionID("s0"))
        try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(playerID: player, clientID: client, sessionID: originalSession) // keeper-entry: allow arm the timer by leaving this player
        }
        try await keeper.leave(playerID: player, clientID: client) // keeper-entry: allow arm the empty-room timer
        await keeper.stepTickOnce() // keeper-entry: allow apply the leave before starting the refused join
        let core = try #require(keeper.liveTurns)
        try #require(await core.destroyTimerArmedForTesting())
        let session = SessionID("refused-session")
        keeper.testPort.attach(KeeperHarnessSeams(joinReplied: { [weak keeper] replied in
            if replied == session { keeper?.notePendingFailure(r2Failure("during join pruning")) }
        }))
        let join = keeper.makeJoin(
            session: PlayerSession(playerID: "refused", isVerified: true), clientID: ClientID("refused-client"),
            sessionID: session, services: LandServices(), admitThroughTransport: false
        )
        await join.waitForIntake()
        try #require(await keeper.testPort.settle(within: testHangBound) == .settled)
        let snapshot = try await fireAndReadPruningStep(core, keeper)
        try #require(snapshot.failure == "during join pruning")
        #expect(snapshot.drainRequested, "The step that took the failure did not request teardown")
    }

    @Test("a sync due on a land its entry failed runs no StateSync and folds nothing")
    func failedSyncDueSkipsHandlerAndFold() async throws {
        let handler = EventLog()
        let definition = Land("r2-sync-due", using: PrologueState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                StateSync(every: .seconds(3600)) { _, _ in handler.append("StateSync") }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false, transport: R2Port()) // keeper-entry: allow post and sync submission in one isolated call
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let folds = await postAndSyncDue(core, keeper)
        try #require(keeper.failure?.detail == "before syncDue")
        #expect(handler.events.count == 0)
        #expect(folds == 0)
    }

    @Test("a resume whose kick step failed the land leaves no kick wait and ends the kick's work")
    func resumeDoesNotLeakKickWait() async throws {
        let handler = EventLog()
        let definition = Land("r2-resume", using: PrologueState.self) {
            Rules { HandleServerInput(SIProgress.self) { _, _, _ in handler.append("server input") } }
        }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), autoStartLoops: false) // keeper-entry: allow inspect the live resume's kick wait
        await keeper.awaitInitialization()
        try #require(await keeper.debugFreeze(generation: 1, timeout: .seconds(10))) // keeper-entry: allow hold a declared server input until resume
        let submitted = await keeper.submitServerInput(SIProgress(tag: "held")) // keeper-entry: allow hold a declared server input until resume
        guard case let .accepted(sequence) = submitted else {
            Issue.record("Frozen input was refused: \(submitted)")
            return
        }
        let core = try #require(keeper.liveTurns)
        let hasKickWait = try await resumeAndReadKickWait(core, keeper, sequence: sequence)
        try #require(keeper.failure?.detail == "before resume kick registration")
        #expect(handler.events.isEmpty)
        #expect(!hasKickWait, "Resume installed a kick wait for the dropped sequence \(sequence)")
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }
}

private func fireAndReadPruningStep(
    _ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>
) throws -> (failure: String?, drainRequested: Bool) {
    try #require(core.core.read { $0.hasJoinInFlight })
    #expect(core.store.withSide { $0.destroyTimerArmedOnCore }, "the key wasn't armed at the fire's send")
    core.sendNoted(.destroyTimerFired)
    try #require(core.store.withSide { $0.destroyFiringIgnored })
    // Step only the tick so no queued input can request teardown before the snapshot. Inside an
    // entry of its own, whose end hands off what the step owed: a mailed join's reply.
    core.beginEntry()
    defer { core.endEntryIfOpen() }
    core.core.step(.tickDue(), caller: nil)
    let result = (keeper.failure?.detail, core.core.read { $0.drainRequested })
    core.runSegment()
    return result
}

private func postAndSyncDue(_ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>) -> Int {
    let now = ContinuousClock.now
    keeper.notePendingFailure(r2Failure("before syncDue"))
    core.sendNoted(.syncDue(now: TurnInstant(now), tickDeadline: TurnInstant(now)))
    return core.core.read { $0.foldedSyncs }
}

private func resumeAndReadKickWait(
    _ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>, sequence: Int64
) throws -> Bool {
    try #require(core.core.read { $0.serverInputsHeldWhileFrozen.map(\.sequence) } == [sequence])
    try #require(core.core.read { $0.debugInFlightWork } == 0)
    core.setInTurnProbeForTesting { [weak keeper] label in
        if label == "resume-kick-registration" {
            keeper?.notePendingFailure(r2Failure("before resume kick registration"))
        }
    }
    defer { core.setInTurnProbeForTesting(nil) }
    core.debugResume(generation: 1)
    try #require(core.core.read { $0.pendingItems.allSatisfy { $0.sequence != sequence } })
    return core.store.withSide { side in
        if case .serverInputKick? = side.coreInputReplies.waits[sequence] { return true }
        return false
    }
}
