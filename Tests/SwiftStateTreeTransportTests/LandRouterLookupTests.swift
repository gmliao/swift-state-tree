// Tests/SwiftStateTreeTransportTests/LandRouterLookupTests.swift
//
// The land a join that names an instance goes to (#1215, R12): a draining stored instance and a
// creation in flight are the manager's single-flight's to answer, not a bare map read. Each race is
// forced with a gate held at the await where it happens.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct RouterLookupState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [String] = []
}

/// Records each frame, for the join's error codes.
private actor LookupConnection: WebSocketConnection {
    private(set) var frames: [Data] = []
    private var frameWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        frames.append(data)
        let ready = frameWaiters.filter { $0.count <= frames.count }
        frameWaiters.removeAll { $0.count <= frames.count }
        for waiter in ready { waiter.continuation.resume() }
    }

    /// Returns once `count` frames were sent: the transport's drain task sends them after the
    /// join returned.
    func waitForFrames(_ count: Int) async {
        if frames.count >= count { return }
        await withCheckedContinuation { frameWaiters.append((count, $0)) }
    }
    func close() async throws {}
    func close(with close: SessionClose) async throws {}

    var errorCodes: [String] {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
            .compactMap { if case .error(let payload) = $0.payload { return payload.code } else { return nil } }
    }
}

/// The land every instance is built from. `afterFinalizeGate`, when given, holds AfterFinalize:
/// the instance is draining and still stored.
private func lookupLand(afterFinalizeGate: TestGate? = nil) -> LandDefinition<RouterLookupState> {
    Land("router-lookup", using: RouterLookupState.self) {
        Rules {
            CanJoin { _, session, _ in
                .allow
            }
            OnJoin { state, ctx in
                state.players.append(ctx.playerID.rawValue)
            }
        }
        Lifetime {
            AfterFinalize { _, _ in
                if let afterFinalizeGate { await afterFinalizeGate.arrive() }
            }
        }
    }
}

/// A router over its own transport and manager.
private struct LookupHarness {
    let transport: WebSocketTransport
    let router: LandRouter<RouterLookupState>
    let manager: LandManager<RouterLookupState>
    let landID = LandID(landType: "router-lookup", instanceId: "one")

    static func make(allowAutoCreateOnJoin: Bool) throws -> LookupHarness {
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, _ in lookupLand() },
            initialStateFactory: { _, _ in RouterLookupState() }
        )
        let manager = LandManager<RouterLookupState>(
            landFactory: { _ in lookupLand() },
            initialStateFactory: { _ in RouterLookupState() },
            transport: transport
        )
        let router = LandRouter<RouterLookupState>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: allowAutoCreateOnJoin
        )
        return LookupHarness(transport: transport, router: router, manager: manager)
    }

    func create(_ definition: LandDefinition<RouterLookupState>) async throws -> LandContainer<RouterLookupState> {
        try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RouterLookupState(), metadata: [:])
    }

    func connect(_ session: SessionID) async -> LookupConnection {
        await transport.setDelegate(router)
        let connection = LookupConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        return connection
    }

    /// A join that names the instance, as a task.
    func join(_ session: SessionID, player: String) throws -> Task<Void, Never> {
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-\(player)", landType: "router-lookup", landInstanceId: landID.instanceId,
            playerID: player, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        let router = self.router
        return Task { await router.onMessage(frame, from: session) }
    }
}

/// A gate that is open from the start: it only counts arrivals.
private func signal() -> TestGate {
    let gate = TestGate()
    gate.open()
    return gate
}

@Suite("LandRouter: the land a join names (#1215)", .joinBudgetOff, .timeLimit(.minutes(2)))
struct LandRouterLookupTests {
    /// #1580: `getSessions(for:)` answered in the bound-session map's iteration order, which
    /// follows the process's hash seed. It answers in session-ID order. Run the row in separate
    /// processes: one process has one seed.
    @Test("getSessions(for:) answers the land's sessions in session-ID order (#1580)")
    func getSessionsIsSorted() async throws {
        let h = try LookupHarness.make(allowAutoCreateOnJoin: true)
        _ = try await h.create(lookupLand())
        for n in [5, 3, 1, 4, 2] {
            let session = SessionID("s\(n)")
            _ = await h.connect(session)
            try await h.join(session, player: "p\(n)").value
            await h.router.waitForNoPendingFlipForTesting()
        }
        let sessions = await h.router.getSessions(for: h.landID).map(\.rawValue)
        #expect(sessions == ["s1", "s2", "s3", "s4", "s5"], "sessions \(sessions)")
    }

    @Test("with auto-create on, a join to a draining instance waits for its destruction and joins the fresh one")
    func joinToDrainingInstanceGetsTheFreshOne() async throws {
        let h = try LookupHarness.make(allowAutoCreateOnJoin: true)
        let afterFinalizeGate = TestGate()
        let old = try await h.create(lookupLand(afterFinalizeGate: afterFinalizeGate))
        // The old instance is empty: its destruction starts, held in AfterFinalize.
        let destruction = Task { await old.keeper.forceShutdown() }
        #expect(await afterFinalizeGate.waitForArrivals(1))
        #expect(old.keeper.isDraining)

        let reachedWait = signal()
        await h.manager.installHolds(HoldRegistry.at(.drainWait) { await reachedWait.arrive() })
        let session = SessionID("s-late")
        let connection = await h.connect(session)
        let join = try h.join(session, player: "late")
        #expect(await reachedWait.waitForArrivals(1), "the join's lookup reached the creation's wait for the old instance's drain")

        afterFinalizeGate.open()
        await destruction.value
        await join.value

        #expect(await connection.errorCodes.isEmpty)
        #expect(await h.router.getBoundLandID(for: session) == h.landID)
        let fresh = try #require(await h.manager.getLand(landID: h.landID))
        #expect(ObjectIdentifier(fresh.keeper) != ObjectIdentifier(old.keeper))
        #expect(await fresh.keeper.currentState().players == ["late"])
    }

    @Test("with auto-create off, a join while the instance's creation is in flight waits for it and joins it")
    func joinDuringCreationWaitsForIt() async throws {
        let h = try LookupHarness.make(allowAutoCreateOnJoin: false)
        let creationGate = TestGate()
        await h.manager.installHolds(HoldRegistry.at(.creation) { await creationGate.arrive() })
        let creation = Task { try await h.create(lookupLand()) }
        #expect(await creationGate.waitForArrivals(1), "the creation is held before it builds the land")

        let joinedFlight = signal()
        await h.manager.onCreationJoinedForTesting { Task { await joinedFlight.arrive() } }
        let session = SessionID("s-early")
        let connection = await h.connect(session)
        let join = try h.join(session, player: "early")
        #expect(await joinedFlight.waitForArrivals(1), "the join's lookup waits on the creation in flight")

        creationGate.open()
        let container = try await creation.value
        await join.value

        #expect(await connection.errorCodes.isEmpty)
        #expect(await h.router.getBoundLandID(for: session) == h.landID)
        #expect(await container.keeper.currentState().players == ["early"])
    }

    @Test("with auto-create off, a join to a draining instance with no creation in flight is refused as shutting down")
    func joinToDrainingInstanceWithoutCreateIsRefused() async throws {
        let h = try LookupHarness.make(allowAutoCreateOnJoin: false)
        let afterFinalizeGate = TestGate()
        let old = try await h.create(lookupLand(afterFinalizeGate: afterFinalizeGate))
        let destruction = Task { await old.keeper.forceShutdown() }
        #expect(await afterFinalizeGate.waitForArrivals(1))

        let session = SessionID("s-late")
        let connection = await h.connect(session)
        await (try h.join(session, player: "late")).value

        #expect(await h.router.getBoundLandID(for: session) == nil)
        #expect(await withinHangBound { await connection.waitForFrames(1) }, "the refusal was sent")
        // The keeper's shutting-down refusal, retryable; not "not found".
        #expect(await connection.errorCodes == [ErrorCode.joinDenied.rawValue])
        afterFinalizeGate.open()
        await destruction.value
    }
}
