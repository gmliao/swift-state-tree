// Tests/SwiftStateTreeTransportTests/LandReleaseTests.swift
//
// A land that LandManager destroys must be released: its keeper, its adapter, and the state,
// transport and recorder they hold (#346). The keeper and its adapter form a reference cycle
// (`keeper.setTransport(adapter)`, `adapter.keeper`), and a land's own transport another one
// (its delegate is the adapter); each instance breaks its links at the end of its own teardown.
// Every destroy path is created through the hosting path (`getOrCreateLand`), destroyed through
// the manager's own teardown, and checked with weak references.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct LandReleaseTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@Payload
struct LandReleaseSetAction: ActionPayload {
    typealias Response = LandReleaseAck
    let value: Int
}

@Payload
struct LandReleaseAck: ResponsePayload {
    let ok: Bool
}

private func releaseTestLand(_ landID: LandID, destroyWhenEmpty: Bool = false) -> LandDefinition<LandReleaseTestState> {
    Land(landID.landType, using: LandReleaseTestState.self) {
        Rules {
            HandleAction(LandReleaseSetAction.self) { state, action, _ in
                state.value = action.value
                return LandReleaseAck(ok: true)
            }
        }
        if destroyWhenEmpty {
            Lifetime {
                DestroyWhenEmpty(after: .milliseconds(10)) { _, _ in }
            }
        }
    }
}

@PlainData
struct LandReleaseInitOutput: ResolverOutput {
    let value: Int
}

/// One gate per land ID. The suite runs in parallel and a `TestGate` lets every later arrival
/// through once opened, so a gate shared across tests would let one test's `open()` release
/// another's resolver: each test opens only its own land's gate. Land IDs come only from
/// `freshLandID(_:)`, never a literal.
enum LandReleaseGates {
    private static let keys = KeyedGates<String, TestGate> { TestGate() }

    /// A land ID of `landType` no other test or case has, with its gate registered.
    static func freshLandID(_ landType: String) -> LandID {
        LandID(keys.fresh { LandID(landType: landType, instanceId: "room-\($0)").stringValue })
    }

    static func gate(_ landID: String, sourceLocation: SourceLocation = #_sourceLocation) -> TestGate {
        keys.gate(landID, sourceLocation: sourceLocation)
    }
}

/// Never returns, and ignores cancellation, until its land's gate opens: the land's
/// initialization times out and fails.
@PlainData
struct LandReleaseStuckResolver: Resolver {
    typealias Dependencies = NoServices
    let landID: String

    typealias Output = LandReleaseInitOutput
    func resolve(_ deps: NoServices) async throws -> LandReleaseInitOutput {
        await LandReleaseGates.gate(landID).arrive()
        return LandReleaseInitOutput(value: 0)
    }
}

private func failingInitLand(_ landID: LandID) -> LandDefinition<LandReleaseTestState> {
    Land(landID.landType, using: LandReleaseTestState.self) {
        Rules {}
        Lifetime {
            OnInitialize().prepare { _, ctx in LandReleaseStuckResolver(landID: ctx.landID) } apply: { _, _, _ in }
        }
    }
}

@Payload
struct LandReleaseHeldAction: ActionPayload {
    typealias Response = LandReleaseAck
    let value: Int
}

@PlainData
struct LandReleaseHeldOutput: ResolverOutput {
    let value: Int
}

/// Holds the action at its land's gate (`LandReleaseGates`, keyed by land ID) until the test
/// opens it; ignores cancellation, like a resolver blocked in a call that doesn't check it.
@PlainData
struct LandReleaseHeldResolver: Resolver {
    typealias Dependencies = NoServices
    let value: Int
    let landID: String

    typealias Output = LandReleaseHeldOutput
    func resolve(_ deps: NoServices) async throws -> LandReleaseHeldOutput {
        await LandReleaseGates.gate(landID).arrive()
        return LandReleaseHeldOutput(value: value)
    }
}

/// A tickless land whose action has resolvers: an action job (#349) on a tickless land.
private func ticklessJobLand(_ landID: LandID) -> LandDefinition<LandReleaseTestState> {
    Land(landID.landType, using: LandReleaseTestState.self) {
        Rules {
            HandleAction(LandReleaseHeldAction.self).prepare { _, action, ctx in LandReleaseHeldResolver(value: action.value, landID: ctx.landID) } apply: {
                state, action, _, _ in
                state.value = action.value
                return LandReleaseAck(ok: true)
            }
        }
    }
}

/// Weak references to one land instance's parts.
private struct WeakLand {
    weak var keeper: LandKeeper<LandReleaseTestState>?
    weak var adapter: TransportAdapter?
    weak var transport: WebSocketTransport?

    var released: Bool { keeper == nil && adapter == nil && transport == nil }
    var description: String {
        func state(_ alive: Bool) -> String { alive ? "alive" : "released" }
        return "keeper \(state(keeper != nil)), adapter \(state(adapter != nil)), transport \(state(transport != nil))"
    }

    init(_ container: LandContainer<LandReleaseTestState>, ownsTransport: Bool) {
        keeper = container.keeper
        adapter = container.transportAdapter
        if ownsTransport { transport = container.transport }
    }

    init(keeper: LandKeeper<LandReleaseTestState>?) {
        self.keeper = keeper
    }
}

/// Waits for the weak references to clear, polling with the shared hang bound (`pollUntil`).
/// That is a release check, not an interleaving: the destruction's last tasks may hold the
/// instance for a few turns after it has left the manager, and nothing else signals the
/// moment it is freed. The bound only stops a leak from hanging the run.
private func waitUntilReleased(_ land: WeakLand) async -> Bool {
    // wall-clock: no event reports a weak reference clearing; hang-bounded poll (testHangBound)
    await pollUntil { land.released }
}

/// The empty-room path: one player joins and leaves, and the land's timer destroys it.
private func emptyAndDestroy(_ keeper: LandKeeper<LandReleaseTestState>, clock: HeldTurnClock, player: String = "p1") async throws {
    _ = try await keeper.join(playerID: PlayerID(player), clientID: ClientID("c-\(player)"), sessionID: SessionID("s-\(player)"))
    try await keeper.leave(playerID: PlayerID(player), clientID: ClientID("c-\(player)"))
    clock.advance(to: try #require(await keeper.destroyDeadlineForTesting()))
    await keeper.waitUntilDrainStartedForTesting()
    await keeper.waitUntilDrained()
}

/// The instance a hold saw, weakly.
private final class BuiltLandBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storedKeeper: LandKeeper<LandReleaseTestState>?
    private weak var storedAdapter: TransportAdapter?
    private var set = false

    func set(keeper: LandKeeper<LandReleaseTestState>, adapter: TransportAdapter?) {
        lock.withLock { storedKeeper = keeper; storedAdapter = adapter; set = adapter != nil }
    }

    var keeper: LandKeeper<LandReleaseTestState>? { lock.withLock { storedKeeper } }
    var adapter: TransportAdapter? { lock.withLock { storedAdapter } }
    var wasSet: Bool { lock.withLock { set } }
}

/// A delegate of a shared transport (the router's role in hosting).
private actor SharedTransportDelegate: TransportDelegate {
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {}
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async {}
    func onMessage(_ message: Data, from sessionID: SessionID) async {}
}

@Suite("A destroyed land is released (#346)", .timeLimit(.minutes(2)))
struct LandReleaseTests {
    private func makeManager(
        transport: WebSocketTransport? = nil,
        landFactory: @escaping @Sendable (LandID) -> LandDefinition<LandReleaseTestState> = { releaseTestLand($0) },
        keeperModeResolver: (@Sendable (LandID, [String: String]) -> LandKeeperModeConfig?)? = nil
    ) -> LandManager<LandReleaseTestState> {
        LandManager<LandReleaseTestState>(
            landFactory: landFactory,
            initialStateFactory: { _ in LandReleaseTestState() },
            transport: transport,
            keeperModeResolver: keeperModeResolver,
            syncLagPolicy: nil
        )
    }

    private func create(
        _ manager: LandManager<LandReleaseTestState>,
        _ landID: LandID,
        ownsTransport: Bool = true,
        clock: HeldTurnClock? = nil
    ) async throws -> WeakLand {
        let container = try await KeeperTurnClock.$forNewKeepers.withValue(clock) {
            try await manager.getOrCreateLand(
                landID: landID,
                definition: releaseTestLand(landID, destroyWhenEmpty: clock != nil),
                initialState: LandReleaseTestState(),
                metadata: [:]
            )
        }
        return WeakLand(container, ownsTransport: ownsTransport)
    }

    @Test("The empty-room timer: the destroyed land is released")
    func emptyRoomTimer() async throws {
        let manager = makeManager()
        let landID = LandID("land-release:empty")
        let clock = HeldTurnClock()
        let land = try await create(manager, landID, clock: clock)
        try await emptyAndDestroy(try #require(land.keeper), clock: clock)
        #expect(await manager.getLand(landID: landID) == nil)
        let released = await waitUntilReleased(land)
        #expect(released, "after the empty-room destruction: \(land.description)")
    }

    @Test("shutdownAllLands: every land is released")
    func shutdownAllLands() async throws {
        let manager = makeManager()
        let first = try await create(manager, LandID("land-release:shutdown-1"))
        let second = try await create(manager, LandID("land-release:shutdown-2"))
        await manager.shutdownAllLands()
        let firstReleased = await waitUntilReleased(first)
        let secondReleased = await waitUntilReleased(second)
        #expect(firstReleased, "first land after shutdownAllLands: \(first.description)")
        #expect(secondReleased, "second land after shutdownAllLands: \(second.description)")
    }

    @Test("Detach by ID (detachLand): the detached land is released when it is destroyed")
    func removalByID() async throws {
        let manager = makeManager()
        let landID = LandID("land-release:removed")
        let clock = HeldTurnClock()
        let land = try await create(manager, landID, clock: clock)
        await manager.detachLand(landID: landID)
        #expect(await manager.getLand(landID: landID) == nil)
        try await emptyAndDestroy(try #require(land.keeper), clock: clock)
        let released = await waitUntilReleased(land)
        #expect(released, "after removal by ID and destruction: \(land.description)")
    }

    @Test("A failed creation: the half-wired instance torn down by its failed initialization is released")
    func failedCreation() async throws {
        let manager = makeManager(landFactory: { failingInitLand($0) })
        let landID = LandReleaseGates.freshLandID("land-release-failed")
        // The container is used inside this scope only, so the test holds nothing afterwards.
        var land: WeakLand
        do {
            let created: Result<LandContainer<LandReleaseTestState>, any Error> = await ResolverDeadline.$initOverrideForTesting.withValue(.milliseconds(20)) {
                do {
                    return .success(try await manager.getOrCreateLand(
                        landID: landID,
                        definition: failingInitLand(landID),
                        initialState: LandReleaseTestState(),
                        metadata: [:]
                    ))
                } catch {
                    return .failure(error)
                }
            }
            switch created {
            case .success(let container):
                // Published, then torn down by its failed initialization.
                land = WeakLand(container, ownsTransport: true)
            case .failure:
                // Torn down before its publication (half-wired).
                land = WeakLand(keeper: await manager.lastBuiltKeeperForTesting)
            }
        }
        do {
            let keeper = try #require(land.keeper)
            await keeper.waitUntilDrainStartedForTesting()
            await keeper.waitUntilDrained()
        }
        // The stuck resolver ignores cancellation; once it returns, nothing holds the instance.
        LandReleaseGates.gate(landID.stringValue).open()
        let released = await waitUntilReleased(land)
        #expect(released, "after the failed initialization's teardown: \(land.description)")
    }

    @Test("A creation whose teardown finished before it was wired (the half-wired instance) is released")
    func tornDownBeforeWiring() async throws {
        let manager = makeManager(landFactory: { failingInitLand($0) })
        // Held before the adapter is attached until the keeper's failed initialization has
        // finished its whole teardown: the adapter and the transport's delegate are then wired
        // to a keeper that has already made its last call to a transport.
        let built = BuiltLandBox()
        await manager.installHolds(HoldRegistry.at(.wiring) {
            guard let keeper = await manager.lastBuiltKeeperForTesting else { return }
            built.set(keeper: keeper, adapter: await manager.lastBuiltAdapterForTesting)
            await keeper.waitUntilDrainStartedForTesting()
            await keeper.waitUntilDrained()
        })
        let landID = LandReleaseGates.freshLandID("land-release-failed")
        let error: (any Error)? = await ResolverDeadline.$initOverrideForTesting.withValue(.milliseconds(20)) {
            do {
                _ = try await manager.getOrCreateLand(
                    landID: landID,
                    definition: failingInitLand(landID),
                    initialState: LandReleaseTestState(),
                    metadata: [:]
                )
                return nil
            } catch {
                return error
            }
        }
        if case .landShuttingDown? = error as? JoinError {} else {
            Issue.record("the creation fails before publication, got \(String(describing: error))")
        }
        #expect(built.wasSet, "the hold saw the built instance")
        var land = WeakLand(keeper: built.keeper)
        land.adapter = built.adapter
        LandReleaseGates.gate(landID.stringValue).open()
        let released = await waitUntilReleased(land)
        #expect(released, "after a teardown that finished before the wiring: \(land.description)")
    }

    @Test("#1522 R8: a land that fails in the .wiring hold refuses its attach: the creation throws .landShuttingDown, the land isn't stored, and the delegate is never set")
    func refusedAttachIsNotWired() async throws {
        let manager = makeManager()
        let failure = LandFailure(kind: .syncPlan, detail: "#1522 R8", position: LandFailurePosition(stage: .syncPhase))
        await manager.installHolds(HoldRegistry.at(.wiring) {
            guard let keeper = await manager.lastBuiltKeeperForTesting else { return }
            await keeper.failLandForTesting(failure)
        })
        let landID = LandReleaseGates.freshLandID("land-release-r8")
        defer { LandReleaseGates.gate(landID.stringValue).open() }
        var error: (any Error)?
        do {
            _ = try await manager.getOrCreateLand(
                landID: landID, definition: releaseTestLand(landID), initialState: LandReleaseTestState(), metadata: [:]
            )
        } catch let thrown {
            error = thrown
        }
        if case .landShuttingDown? = error as? JoinError {} else {
            Issue.record("the creation fails before publication, got \(String(describing: error))")
        }
        #expect(await manager.getLand(landID: landID) == nil, "the land isn't stored")
        #expect(await manager.delegatesSetForTesting == 0, "the refused attach wired no delegate")
    }

    @Test("A tickless land destroyed while an action job is held: answered landClosed once, nothing reaches the released transport uncounted, released", .resolverDeadlinesOff)
    func ticklessLandWithHeldJob() async throws {
        let manager = makeManager(landFactory: { ticklessJobLand($0) })
        let landID = LandReleaseGates.freshLandID("land-release-job")
        let container = try await manager.getOrCreateLand(
            landID: landID, definition: ticklessJobLand(landID), initialState: LandReleaseTestState(), metadata: [:]
        )
        let land = WeakLand(container, ownsTransport: true)
        do {
            let keeper = container.keeper
            let p = PlayerID("p1"), c = ClientID("c1"), sid = SessionID("s1")
            _ = try await keeper.join(playerID: p, clientID: c, sessionID: sid)
            let envelope = ActionEnvelope(typeIdentifier: String(describing: LandReleaseHeldAction.self),
                                          payload: AnyCodable(LandReleaseHeldAction(value: 9)))
            guard case .pending(let sequence) = try await keeper.submitAction(envelope, playerID: p, clientID: c, sessionID: sid) else {
                Issue.record("expected a pending action job on the tickless land")
                return
            }
            let gate = LandReleaseGates.gate(landID.stringValue)
            #expect(await gate.waitForArrivals(1), "the job's resolver is held")

            // Destroyed mid-job: the drain rejects the held job with landClosed.
            await manager.shutdownAllLands()
            await #expect(throws: LandInputRejection.landClosed) { _ = try await keeper.awaitActionResult(sequence: sequence).boundaryValue }
            // Exactly once: the slot was read.
            await #expect(throws: ActionResultUnavailable.self) { _ = try await keeper.awaitActionResult(sequence: sequence).boundaryValue }

            // The resolver returns after the destruction: nothing is applied, and no call went to
            // the released transport without being counted.
            gate.open()
            await keeper.waitForActionJobsForTesting()
            #expect(await keeper.currentState().value == 0, "the late completion applied nothing")
            #expect(await keeper.transportForTesting is ReleasedLandTransport)
            let late = await keeper.transportCallsAfterDestruction
            #expect(late == 0, "the late completion made \(late) transport call(s); each would be counted")
        }
        _ = consume container
        let released = await waitUntilReleased(land)
        #expect(released, "tickless land with a held job after shutdownAllLands: \(land.description)")
    }

    @Test("A shared transport: one land destroyed is released, the other keeps working, the transport and its delegate stay")
    func sharedTransportTwoLands() async throws {
        let shared = WebSocketTransport()
        let delegate = SharedTransportDelegate()
        await shared.setDelegate(delegate)
        let manager = makeManager(transport: shared)
        let clock = HeldTurnClock()
        let gone = try await create(manager, LandID("land-release:shared-1"), ownsTransport: false, clock: clock)
        // The second land must stay empty until the first has drained and been released.
        let kept = try await create(manager, LandID("land-release:shared-2"), ownsTransport: false)

        try await emptyAndDestroy(try #require(gone.keeper), clock: clock)
        let released = await waitUntilReleased(gone)
        #expect(released, "destroyed land on a shared transport: \(gone.description)")

        // The other land and the shared transport are untouched.
        let keeper = try #require(kept.keeper)
        #expect(kept.adapter != nil)
        #expect(await shared.delegate as AnyObject? === delegate, "the shared transport's delegate stays")
        _ = try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2"))
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: String(describing: LandReleaseSetAction.self), payload: AnyCodable(LandReleaseSetAction(value: 7))),
            playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")
        )
        #expect(await keeper.currentState().value == 7, "the remaining land still applies inputs")
        await manager.shutdownAllLands()
    }
}
