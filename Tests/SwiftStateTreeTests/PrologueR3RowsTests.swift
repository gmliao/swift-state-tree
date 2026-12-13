// Codex r3 on #1430 (#1425), as rows from mac-mini-2's probes at 51772ba6: a port bound to a
// failed land gets its gate closed (1a: the failure applied in the attach's step; 1b: in an
// earlier step), a re-arm whose late re-entry failed the land requests the teardown (3(i)), and a
// failure the takeover waits' release takes into the flow engine is applied and torn down in the
// same step (3(ii)). 1b and 3(ii) are red on main 4b3fde4f too: pre-existing, fixed here.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
@testable import SwiftStateTurns

@Suite("Codex r3 on #1430: a failed land's later port, re-arm and release (#1425)", .serialized, .timeLimit(.minutes(1)))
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

    @Test("a port attached in the step whose prologue failed the land: its gate closed, no frame before its end")
    func replacementInFailureStep() async throws {
        try await checkReplacement(failureInEarlierStep: false)
    }

    @Test("a port attached after a step failed the land: its gate closed, no frame before its end")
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
        let transport = WebSocketTransport()
        let destroyed = EventLog()
        let a = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "r3-replace", transportEnvConfig: Self.envConfig)
        let b = TransportAdapter(
            keeper: keeper, transport: transport, landID: "r3-replace",
            onLandDestroyed: { destroyed.append("B destroyed") }, transportEnvConfig: Self.envConfig
        )
        let hold = TestGate()
        defer { hold.open() }
        await keeper.installHolds(HoldRegistry.at(.landFailedTeardown) { await hold.arrive() })
        await keeper.setTransport(a)
        await keeper.awaitInitialization()
        let connection = RecordingConnection()
        let session = SessionID("replacement-recipient")
        try #require(await transport.handleConnection(sessionID: session, connection: connection) == .accepted)

        let core = try #require(keeper.liveTurns)
        try await Self.attach(b, to: core, keeper: keeper, failureInEarlierStep: failureInEarlierStep)
        try #require(await hold.waitForArrivals(1), "Teardown never reached its hold")
        try #require(a.outputGate.isClosed)
        try #require(destroyed.events.isEmpty)
        #expect(b.outputGate.isClosed, "B must receive closeOutputs", sourceLocation: sourceLocation)

        let event = AnyServerEvent(SILogged(entry: "probe", length: 5))
        let eventFrame = try JSONEncoder().encode(TransportMessage.event(event: .fromServer(event: event)))
        let otherFrame = Data("probe frame".utf8)
        await b.enqueueOutbound(eventFrame, kind: .text, toSessions: [session])
        await b.enqueueOutbound(otherFrame, kind: .binary, toSessions: [session])
        await b.waitForOutboundIdleForTesting()
        await transport.flushSessionQueues()
        let delivered = await connection.frames
        try #require(destroyed.events.isEmpty)
        #expect(!delivered.contains(eventFrame), "B sent the server event before destruction", sourceLocation: sourceLocation)
        #expect(!delivered.contains(otherFrame), "B sent the other frame before destruction", sourceLocation: sourceLocation)

        hold.open()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "The land did not drain")
        #expect(destroyed.events == ["B destroyed"])
        await transport.closeSession(session)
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
        try #require(core.store.withSide { $0.attachedTransport as? TransportAdapter === b })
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
        let ticket = try #require(await core.destroyTicketForTesting())
        let join = Self.startJoin(keeper)
        await join.waitForIntake()
        try #require(await keeper.testPort.settle(within: testHangBound) == .settled)
        let snapshot = try await Self.fireAndStepRearm(core, keeper: keeper, ticket: ticket)
        try #require(snapshot.failure?.kind == .keeperReentry, "\(snapshot)")
        #expect(snapshot.drainRequested, "\(snapshot)")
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
        _ core: isolated LiveLandTurns, keeper: LandKeeper<PrologueState>, ticket: DestroyTicket
    ) throws -> StepEnd {
        try #require(core.core.read { $0.hasJoinInFlight })
        core.sendNoted(.destroyTimerFired(ticket))
        try #require(core.store.withSide { $0.destroyFiringIgnored })
        return observeStep(core, keeper, .tickDue(fold: nil, foldStart: nil)) { label in
            if label == "destroy-timer-installed" {
                keeper.assumeIsolated { _ = $0.currentState() } // lint-allow: turns-isolated: deliberately reenter during the rearm flush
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
        core.core.step(input, caller: nil)
        core.setInTurnProbeForTesting(nil)
        let end = StepEnd(
            failure: keeper.failure, flowFailure: core.core.read { $0.flows.landFailure },
            drainRequested: core.core.read { $0.drainRequested }
        )
        // The teardown runs on the next control step, after the tested step's state was read.
        core.sendNoted(.requestJoinSyncTurn)
        return end
    }

    private struct StepEnd: CustomStringConvertible {
        let failure: LandFailure?
        let flowFailure: String?
        let drainRequested: Bool

        var description: String {
            "keeperFailure=\(failure?.description ?? "nil"), flowFailure=\(flowFailure ?? "nil"), drainRequested=\(drainRequested)"
        }
    }
}
