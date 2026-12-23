// Codex r3 on #1430 (#1425), as rows from a worker's probes at 51772ba6: a port bound to a
// failed land is refused since #1522 (1a: the failure applied in the attach's step; 1b: in an
// earlier step), a re-arm whose late re-entry failed the land requests the teardown (3(i)), and a
// failure the takeover waits' release takes into the flow engine is applied and torn down in the
// same step (3(ii)). 1b and 3(ii) are red on main 4b3fde4f too: pre-existing, fixed here.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
@testable import SwiftStateTurns

@Suite("Codex r3 on #1430: a failed land's later port, re-arm and release (#1425)", .serialized, .timeLimit(.minutes(2)))
struct PrologueR3RowsTests {
    /// The adapter's default config, pinned, so no environment flag reaches these rows
    /// (scripts/check-variant-test-selection.sh).
    private static var envConfig: TransportEnvConfig {
        var config = TransportEnvConfig(enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta, profilingConfig: nil)
        config.useSyncTables = true
        config.typedLeafValues = true
        return config
    }

    private static let failure = LandFailure(
        kind: .syncPlan, detail: "PR1430 R3 probe", position: LandFailurePosition(stage: .syncPhase)
    )

    @Test("a port attached in the step whose prologue failed the land is refused (#1522): A's gate closed once, B asked nothing and told nothing")
    func replacementInFailureStep() async throws {
        try await checkReplacement(failureInEarlierStep: false)
    }

    @Test("a port attached after a step failed the land is refused (#1522): A's gate closed once, B asked nothing and told nothing")
    func replacementAfterFailureStep() async throws {
        try await checkReplacement(failureInEarlierStep: true)
    }

    private func checkReplacement(
        failureInEarlierStep: Bool, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let keeper = LandKeeper( // keeper-entry: allow post and attach on the same isolated executor
            definition: Land("r3-replace", using: PrologueState.self) { Rules {} },
            initialState: PrologueState(), autoStartLoops: false
        )
        let aDestroyed = EventLog(), bDestroyed = EventLog()
        let a = TransportAdapter(
            keeper: keeper, transport: WebSocketTransport(), landID: "r3-replace",
            onLandDestroyed: { aDestroyed.append("A destroyed") }, transportEnvConfig: Self.envConfig
        )
        let b = TransportAdapter(
            keeper: keeper, transport: WebSocketTransport(), landID: "r3-replace",
            onLandDestroyed: { bDestroyed.append("B destroyed") }, transportEnvConfig: Self.envConfig
        )
        _ = await keeper.attachTransport(a)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        try await Self.attach(b, to: core, keeper: keeper, failureInEarlierStep: failureInEarlierStep)
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "The land did not drain")
        #expect(a.outputGate.isClosed, "A's gate closed by the failure", sourceLocation: sourceLocation)
        #expect(!b.outputGate.isClosed, "B was asked nothing", sourceLocation: sourceLocation)
        #expect(aDestroyed.events == ["A destroyed"], "A hears the end once", sourceLocation: sourceLocation)
        #expect(bDestroyed.events.isEmpty, "B hears nothing", sourceLocation: sourceLocation)
    }

    private static func attach(
        _ b: TransportAdapter, to core: isolated LiveLandTurns, keeper: LandKeeper<PrologueState>,
        failureInEarlierStep: Bool
    ) throws {
        keeper.notePendingFailure(failure)
        if failureInEarlierStep { core.sendNoted(.requestJoinSyncTurn) }
        try #require((keeper.failure != nil) == failureInEarlierStep)
        core.setTransport(b)
        try #require(keeper.failure?.detail == failure.detail)
        try #require(core.store.withSide { ($0.attachedTransport as? TransportAdapter) !== b }, "B was refused")
    }

    @Test("a re-arm whose late re-entry failed the land: the step requests the teardown")
    func rearmLateReentryRequestsDrain() async throws {
        let definition = Land("r3-rearm", using: PrologueState.self) {
            Rules {
                CanJoin { _, session, _ in
                    if session.playerID == "waiting" { throw JoinError.roomIsFull }
                    return .allow
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                DestroyWhenEmpty(after: .seconds(3600)) { _, _ in }
            }
        }
        let keeper = LandKeeper( // keeper-entry: allow drive the empty-room firing and its rearm
            definition: definition, initialState: PrologueState(), autoStartLoops: false
        )
        let player = PlayerID("first")
        let client = ClientID("first-client")
        try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(playerID: player, clientID: client, sessionID: SessionID("first-session")) // keeper-entry: allow establish the player whose departure arms the timer
        }
        try await keeper.leave(playerID: player, clientID: client) // keeper-entry: allow arm the empty-room timer
        await keeper.stepTickOnce() // keeper-entry: allow apply the leave
        let core = try #require(keeper.liveTurns)
        try #require(await core.destroyTimerArmedForTesting())
        let join = Self.startJoin(keeper)
        await join.waitForIntake()
        try #require(await keeper.testPort.settle(within: testHangBound) == .settled)
        let snapshot = try await Self.fireAndStepRearm(core, keeper: keeper)
        try #require(snapshot.failure?.kind == .keeperReentry, "\(snapshot)")
        #expect(snapshot.drainRequested, "\(snapshot)")
        // The re-arm's intent reached the step's end on a land its body failed: dropped (#1446).
        #expect(!snapshot.destroyKeyLive, "an arm on a failed land started the key: \(snapshot)")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "The land did not drain")
    }

    @Test("a failure the takeover waits' release takes into the engine: the step applies it and requests the teardown")
    func endOfStepFlowReleaseRequestsDrain() async throws {
        let definition = Land("r3-release", using: PrologueState.self) {
            Rules {}
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let keeper = LandKeeper( // keeper-entry: allow drive the exact step that takes failure in flowRelease
            definition: definition, initialState: PrologueState(), autoStartLoops: false
        )
        let join = Self.startJoin(keeper)
        await join.waitForIntake()
        try #require(await keeper.testPort.settle(within: testHangBound) == .settled)
        let core = try #require(keeper.liveTurns)
        let snapshot = try await Self.stepFlowRelease(core, keeper: keeper)
        try #require(snapshot.flowFailure?.contains(Self.failure.detail) == true, "\(snapshot)")
        #expect(snapshot.failure?.detail == Self.failure.detail, "the keeper applies the failure the engine latched: \(snapshot)")
        #expect(snapshot.drainRequested, "\(snapshot)")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "The land did not drain")
    }

    private static func startJoin(_ keeper: LandKeeper<PrologueState>) -> KeeperJoinHandle {
        keeper.makeJoin(
            session: PlayerSession(playerID: "waiting", isVerified: true),
            clientID: ClientID("waiting-client"), sessionID: SessionID("waiting-session"),
            services: LandServices(), admitThroughTransport: false
        )
    }

    private static func fireAndStepRearm(
        _ core: isolated LiveLandTurns, keeper: LandKeeper<PrologueState>
    ) throws -> StepEnd {
        try #require(core.core.read { $0.hasJoinInFlight })
        #expect(core.store.withSide { $0.destroyTimerArmedOnCore }, "the key wasn't armed at the fire's send")
        core.sendNoted(.destroyTimerFired)
        try #require(core.store.withSide { $0.destroyFiringIgnored })
        return observeStep(core, keeper, .tickDue()) { label in
            // The re-arm's body stages the arm (#1446: the key starts at the step's end).
            if label == "destroy-timer-arm-staged" {
                keeper.assumeIsolated { _ = $0.currentState() } // lint-allow: turns-isolated: deliberately reenter during the re-arm's body
            }
        }
    }

    private static func stepFlowRelease(
        _ core: isolated LiveLandTurns, keeper: LandKeeper<PrologueState>
    ) throws -> StepEnd {
        try #require(core.core.read { !$0.flows.records.isEmpty })
        return observeStep(core, keeper, .requestJoinSyncTurn) { label in
            if label == "end-of-step-flow-release" { keeper.notePendingFailure(failure) }
        }
    }

    /// Steps `input` with `probe` installed and reads the step's end before any later step.
    private static func observeStep(
        _ core: isolated LiveLandTurns, _ keeper: LandKeeper<PrologueState>, _ input: KeeperInput,
        probe: @escaping @Sendable (String) -> Void
    ) -> StepEnd {
        core.setInTurnProbeForTesting(probe)
        // An entry of the step's own, whose end hands off what it owed: a mailed join's reply.
        core.beginEntry()
        core.core.step(input, caller: nil)
        core.setInTurnProbeForTesting(nil)
        let end = StepEnd(
            failure: keeper.failure, flowFailure: core.core.read { $0.flows.landFailure },
            drainRequested: core.core.read { $0.drainRequested },
            destroyKeyLive: core.core.read { $0.destroyTimerDeadline != nil }
        )
        core.runSegment()
        core.endEntryIfOpen()
        // The teardown runs on the next control step, after the tested step's state was read.
        core.sendNoted(.requestJoinSyncTurn)
        return end
    }

    private struct StepEnd: CustomStringConvertible {
        let failure: LandFailure?
        let flowFailure: String?
        let drainRequested: Bool
        let destroyKeyLive: Bool

        var description: String {
            "keeperFailure=\(failure?.description ?? "nil"), flowFailure=\(flowFailure ?? "nil"), drainRequested=\(drainRequested), destroyKeyLive=\(destroyKeyLive)"
        }
    }
}
