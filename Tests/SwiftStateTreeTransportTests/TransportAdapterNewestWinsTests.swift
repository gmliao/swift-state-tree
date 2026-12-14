// Tests/SwiftStateTreeTransportTests/TransportAdapterNewestWinsTests.swift
//
// One session per player, newest wins (#92): a join of a player that has a session supersedes
// it in the admission segment (the keeper's join already ran OnLeave, then OnJoin). The old
// session leaves the membership and is closed; the keeper rejects its inputs once the player's
// entry is the new session's; its later disconnect clears nothing.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct NewestWinsTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var leaves: Int = 0
    @Sync(.broadcast)
    var bumps: Int = 0
}

@Payload
struct NewestWinsBumpResponse: ResponsePayload {
    let bumps: Int
}

@Payload
struct NewestWinsBumpAction: ActionPayload {
    typealias Response = NewestWinsBumpResponse
    let by: Int
}

/// Gates for OnJoin resolvers, by client ID: a join from a registered client is held at its
/// gate, and any other client passes. Held client IDs come only from `fresh`, never a literal,
/// so parallel cases don't release each other's joins.
private enum NewestWinsJoinHold {
    static let shared = KeyedGates<ClientID, TestGate> { TestGate() }
}

struct NewestWinsJoinResolver: ContextResolver {
    typealias Output = NewestWinsJoinOutput

    static func resolve(ctx: ResolverContext) async throws -> NewestWinsJoinOutput {
        if let gate = NewestWinsJoinHold.shared.registeredGate(ctx.clientID) {
            await gate.arrive()
        }
        return NewestWinsJoinOutput()
    }
}

@PlainData
struct NewestWinsJoinOutput: ResolverOutput {}

@Payload
struct NewestWinsHeldBumpAction: ActionPayload {
    typealias Response = NewestWinsBumpResponse
    let by: Int
}

/// Holds the resolver of a held bump from a client registered with `NewestWinsActionHold`.
private enum NewestWinsActionHold {
    static let gates = KeyedGates<ClientID, TestGate> { TestGate() }
}

@PlainData
struct NewestWinsActionResolver: Resolver {
    typealias Dependencies = NoServices
    let clientID: ClientID

    typealias Output = NewestWinsActionOutput

    func resolve(_ deps: NoServices) async throws -> NewestWinsActionOutput {
        if let gate = NewestWinsActionHold.gates.registeredGate(clientID) {
            await gate.arrive()
        }
        return NewestWinsActionOutput()
    }
}

@PlainData
struct NewestWinsActionOutput: ResolverOutput {}

/// Records frames (in send order) and closed sessions.
private actor NewestWinsTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var frames: [(data: Data, target: SwiftStateTreeTransport.EventTarget)] = []
    private(set) var closed: [SessionID] = []
    /// Each close with its code, reason and grace: `closeSession(_:)` alone drops them.
    private(set) var closes: [(sessionID: SessionID, close: SessionClose)] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}

    private struct Waiter {
        let id: Int
        let predicate: @Sendable (isolated NewestWinsTransport) -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []
    private var nextWaiterID = 0

    private func resumeWaiters() {
        let ready = waiters.filter { $0.predicate(self) }
        waiters.removeAll { waiter in ready.contains { $0.id == waiter.id } }
        for waiter in ready { waiter.continuation.resume(returning: true) }
    }

    /// Returns once `predicate` holds for what the transport recorded: true when it does, false
    /// when it never did within `testHangBound`. Resumed by the send or close that makes it hold,
    /// not by polling.
    func wait(until predicate: @escaping @Sendable (isolated NewestWinsTransport) -> Bool) async -> Bool {
        if predicate(self) { return true }
        let id = nextWaiterID
        nextWaiterID += 1
        // The hang guard: cancelled once the wait resolves, so a successful wait leaves no sleeper.
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: testHangBound)) != nil else { return }
            await self?.expireWaiter(id)
        }
        let result = await withCheckedContinuation { continuation in
            waiters.append(Waiter(id: id, predicate: predicate, continuation: continuation))
        }
        timer.cancel()
        return result
    }

    private func expireWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        frames.append((message, target))
        resumeWaiters()
    }

    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates { frames.append((data, target)) }
        resumeWaiters()
    }

    func closeSession(_ sessionID: SessionID) async {
        closed.append(sessionID)
        resumeWaiters()
    }
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        closes.append((sessionID, close))
        closed.append(sessionID)
        resumeWaiters()
    }
    nonisolated var supportsCloseSession: Bool { true }

    /// What `sessionID` received, in order: "joinResponse", "actionResponse", "error",
    /// "firstSync", "diff", "noChange" or "other".
    func kinds(for sessionID: SessionID) -> [String] {
        frames.compactMap { frame -> String? in
            guard case .session(let s) = frame.target, s == sessionID else { return nil }
            let decoder = JSONDecoder()
            if let message = try? decoder.decode(TransportMessage.self, from: frame.data) {
                switch message.kind {
                case .joinResponse: return "joinResponse"
                case .actionResponse: return "actionResponse"
                case .error: return "error"
                default: return "other"
                }
            }
            if let update = try? decoder.decode(StateUpdate.self, from: frame.data) {
                switch update {
                case .noChange: return "noChange"
                case .firstSync: return "firstSync"
                case .diff: return "diff"
                }
            }
            return "other"
        }
    }
}

private struct NewestWinsFixture {
    let keeper: LandKeeper<NewestWinsTestState>
    let adapter: TransportAdapter
    let transport: NewestWinsTransport

    func connect(_ session: SessionID, _ client: ClientID) async {
        await adapter.onConnect(sessionID: session, clientID: client)
    }

    /// The router's join, in-turn: admission, then the flip with its JoinResponse and firstSync.
    @discardableResult
    func join(_ session: SessionID, _ client: ClientID, as player: PlayerID) async throws -> TransportAdapter.JoinResult {
        let result = try await adapter.performJoin( // keeper-entry: allow the fixture's in-turn join
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client,
            sessionID: session,
            authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "newest-wins")
        )
        let joined = try #require(result)
        // Loud, not silent: a join that fell back to the not-in-turn path would still answer.
        #expect(joined.completedInTurn, "the join took the not-in-turn path")
        return joined
    }

    /// A bump action sent by the client of `session`.
    func bump(from session: SessionID, by: Int = 1) async throws {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: NewestWinsBumpAction.self),
            payload: AnyCodable(NewestWinsBumpAction(by: by))
        )
        let message = TransportMessage.action(requestID: "bump-\(session.rawValue)-\(by)", action: envelope)
        await adapter.onMessage(try JSONEncoder().encode(message), from: session)
    }
}

private func newestWinsDefinition() -> LandDefinition<NewestWinsTestState> {
    Land("newest-wins", using: NewestWinsTestState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name, without a token (#1097 step 6)
        Rules {
            OnJoin(resolvers: NewestWinsJoinResolver.self) { state, _, _ in
                state.joins += 1
            }
            OnLeave { state, _ in
                state.leaves += 1
            }
            HandleAction(NewestWinsBumpAction.self) { state, action, _ in
                state.bumps += action.by
                return NewestWinsBumpResponse(bumps: state.bumps)
            }
            HandleAction(NewestWinsHeldBumpAction.self).prepare { _, _, ctx in NewestWinsActionResolver(clientID: ctx.clientID) } apply: {
                state, action, _, _ in
                state.bumps += action.by
                return NewestWinsBumpResponse(bumps: state.bumps)
            }
        }
    }
}

private func makeFixture() async -> NewestWinsFixture {
    let definition = newestWinsDefinition()
    let transport = NewestWinsTransport()
    let keeper = LandKeeper(
        definition: definition,
        initialState: NewestWinsTestState(),
        autoStartLoops: false
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "newest-wins"
    )
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)
    return NewestWinsFixture(keeper: keeper, adapter: adapter, transport: transport)
}

/// The close a superseded session gets (#861): 4017, "logged in elsewhere", the short grace. Spelled
/// out, so the test doesn't read the constant it checks.
private let supersededClose = SessionClose(code: 4017, reason: "logged in elsewhere", closeGrace: .milliseconds(500))

@Suite("One session per player, newest wins (#92)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct TransportAdapterNewestWinsTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")

    @Test("A second join of the player supersedes the first session: one member, the old one closed")
    func secondJoinSupersedesFirst() async throws {
        let f = await makeFixture()
        await f.connect(s1, c1)
        let first = try await f.join(s1, c1, as: player)
        await f.connect(s2, c2)
        let second = try await f.join(s2, c2, as: player)

        #expect(second.playerSlot == first.playerSlot, "the slot is kept")
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
        #expect(await f.adapter.supersededSessionCount == 1)
        let kicked = s1
        #expect(await f.transport.wait { $0.closed == [kicked] }, "the superseded session is closed")
        let closes = await f.transport.closes
        #expect(closes.map(\.sessionID) == [s1])
        #expect(closes.first?.close.code == 4017)
        #expect(closes.first?.close.reason == "logged in elsewhere")
        #expect(closes.first?.close.closeGrace == .milliseconds(500))
        #expect(closes.first?.close == supersededClose)
        // The keeper: OnLeave for the old entry, then OnJoin for the new one.
        let state = await f.keeper.currentState()
        #expect(state.joins == 2 && state.leaves == 1)
        #expect(await f.keeper.playerCount() == 1)

        // From the kick on, only the new session gets frames; its first are the JoinResponse and
        // the firstSync, from its flip.
        let s1Frames = await f.transport.kinds(for: s1).count
        try await f.bump(from: s2)
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.kinds(for: s1).count == s1Frames)
        let s2Kinds = await f.transport.kinds(for: s2)
        #expect(Array(s2Kinds.prefix(2)) == ["joinResponse", "firstSync"], "\(s2Kinds)")
        #expect(s2Kinds.contains("diff"), "\(s2Kinds)")
        #expect(await f.keeper.currentState().bumps == 1)

        // The old session's disconnect, when it comes, clears nothing and leaves nothing.
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
        #expect(await f.adapter.getPlayerSlot(for: player) == first.playerSlot)
        #expect(await f.adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player))
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.keeper.currentState().leaves == 1)
    }

    @Test("A reconnect from the same client supersedes the old session; the old one's input is rejected")
    func sameClientReconnectSupersedes() async throws {
        let f = await makeFixture()
        await f.connect(s1, c1)
        try await f.join(s1, c1, as: player)
        await f.connect(s2, c1)
        try await f.join(s2, c1, as: player)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])

        // The keeper's entry is the new session: an input as the old session is rejected, by
        // session (the client ID is the same).
        await #expect(throws: LandInputRejection.self) {
            _ = try await f.keeper.handleActionEnvelope(
                ActionEnvelope(
                    typeIdentifier: String(describing: NewestWinsBumpAction.self),
                    payload: AnyCodable(NewestWinsBumpAction(by: 1))
                ),
                playerID: player, clientID: c1, sessionID: s1
            )
        }
        #expect(await f.keeper.supersededSenderRejections == 1)
        #expect(await f.keeper.currentState().bumps == 0)
    }

    @Test("The old session's action between the keeper's kick and the admission never reaches the keeper")
    func oldSessionActionInKickToAdmissionGap() async throws {
        let f = await makeFixture()
        let held = NewestWinsJoinHold.shared.fresh { ClientID("held-client-\($0)") }
        let gate = NewestWinsJoinHold.shared.gate(held)
        await f.connect(s1, c1)
        try await f.join(s1, c1, as: player)

        // The second join is held in its OnJoin resolver: the keeper has left the old entry and
        // inserted the new one, and the adapter hasn't admitted it yet (in-turn it admits at the
        // OnJoin input's append, after the resolvers). The kick's removal step retired S1 at the
        // adapter (#1097 step 6, §4.7.4), so the player has no member in between and S1's action
        // is dropped there; before, S1 stayed the member and the keeper's intake rejected it.
        await f.connect(s2, held)
        let second = Task { try await f.join(s2, held, as: player) }
        #expect(await gate.waitForArrivals(1))
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        try await f.bump(from: s1)
        #expect(await f.keeper.supersededSenderRejections == 0)
        #expect(await f.keeper.currentState().bumps == 0)

        gate.open()
        _ = try await second.value
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
        try await f.bump(from: s2)
        // The action's response frame goes out after the handler ran.
        let answered = s2
        #expect(await f.transport.wait { $0.kinds(for: answered).contains("actionResponse") }, "S2's bump is answered")
        #expect(await f.keeper.currentState().bumps == 1)
    }

    @Test("An action whose resolver awaits across the kick is rejected, not applied to the new session")
    func actionHeldAcrossKickIsRejected() async throws {
        let f = await makeFixture()
        let oldClient = NewestWinsActionHold.gates.fresh { ClientID("held-action-client-\($0)") }
        let gate = NewestWinsActionHold.gates.gate(oldClient)
        await f.connect(s1, oldClient)
        try await f.join(s1, oldClient, as: player)

        // S1's action passes the intake check and is held in its resolver.
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: NewestWinsHeldBumpAction.self),
            payload: AnyCodable(NewestWinsHeldBumpAction(by: 5))
        )
        let action = Task {
            try await f.keeper.handleActionEnvelope(envelope, playerID: player, clientID: oldClient, sessionID: s1)
        }
        #expect(await gate.waitForArrivals(1))

        // Meanwhile S2 joins (OnLeave, OnJoin), is admitted and supersedes S1.
        await f.connect(s2, c2)
        try await f.join(s2, c2, as: player)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])

        // Released, the action is rejected in its append segment: S2's state is untouched.
        gate.open()
        await #expect(throws: LandInputRejection.senderSuperseded) { _ = try await action.value }
        #expect(await f.keeper.supersededSenderRejections == 1)
        #expect(await f.keeper.currentState().bumps == 0)
    }

    @Test("Router join: the second join supersedes the first, OnLeave runs once")
    func routerJoinSupersedes() async throws {
        // Through the router (#1333 PR C, D1: this row was the adapter's own join frame).
        let h = try await RouterJoinHarness.make(newestWinsDefinition(), initialState: { NewestWinsTestState() })
        var connections: [RouterJoinConnection] = []
        for (session, client) in [(s1, c1), (s2, c2)] {
            connections.append(await h.connect(session, clientID: client))
            try await h.join(session, requestID: "join-\(session.rawValue)", playerID: player.rawValue, deviceID: "dev")
            // The router's handler returns after the join's admission; the first sync goes out at
            // the flip, after it, so wait for that before the next join (as the old row did).
            await h.settle()
            let firstSyncs = await connections.last!.frames.filter {
                if case .firstSync = try? JSONDecoder().decode(StateUpdate.self, from: $0) { return true }
                return false
            }
            #expect(firstSyncs.count == 1, "\(session)'s first sync didn't go out")
        }
        #expect(await h.adapter.membershipSessionIDs(for: player) == [s2])
        #expect(await connections[0].waitUntilClosed(), "the superseded session is closed")
        #expect(await connections[0].sessionCloses == [supersededClose], "the old session is closed with 4017, its reason and grace")
        #expect(await connections[1].closeCodes.isEmpty)
        let state = await h.keeper.currentState()
        #expect(state.joins == 2 && state.leaves == 1)
        #expect(await h.keeper.playerCount() == 1)
    }

    @Test("Direct-caller intake is unchanged: a join then sends, an absent player, the system player")
    func directCallerIntakeUnchanged() async throws {
        let f = await makeFixture()
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: NewestWinsBumpAction.self),
            payload: AnyCodable(NewestWinsBumpAction(by: 1))
        )
        // A join, then sends with the same client and session.
        _ = try await f.keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: c1, sessionID: s1, services: LandServices()
        )
        _ = try await f.keeper.handleActionEnvelope(envelope, playerID: player, clientID: c1, sessionID: s1)
        // A player with no entry.
        _ = try await f.keeper.handleActionEnvelope(envelope, playerID: PlayerID("never-joined"), clientID: c2, sessionID: s2)
        // The system player.
        _ = try await f.keeper.handleActionEnvelope(
            envelope,
            playerID: LandContext.systemPlayerID,
            clientID: LandContext.systemClientID,
            sessionID: LandContext.systemSessionID
        )
        // Each call returns once its action ran (a tickless land).
        #expect(await f.keeper.currentState().bumps == 3)
        #expect(await f.keeper.supersededSenderRejections == 0)

        // Another client or another session than the entry's is rejected.
        await #expect(throws: LandInputRejection.self) {
            _ = try await f.keeper.handleActionEnvelope(envelope, playerID: player, clientID: c2, sessionID: s1)
        }
        await #expect(throws: LandInputRejection.self) {
            _ = try await f.keeper.handleActionEnvelope(envelope, playerID: player, clientID: c1, sessionID: s2)
        }
        #expect(await f.keeper.supersededSenderRejections == 2)
    }

    @Test("leave with a session leaves only that session's entry")
    func leaveChecksSession() async throws {
        let f = await makeFixture()
        _ = try await f.keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: c1, sessionID: s1, services: LandServices()
        )
        try await f.keeper.leave(playerID: player, clientID: c1, sessionID: s2)
        #expect(await f.keeper.playerCount() == 1, "another session with a colliding client ID")
        try await f.keeper.leave(playerID: player, clientID: c1, sessionID: s1)
        #expect(await f.keeper.playerCount() == 0)
    }

}

/// Hands out one gate per call, in order; later calls pass.
private final class HoldSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [TestGate]
    init(_ gates: [TestGate]) { self.gates = gates }

    func next() async {
        await take()?.arrive()
    }

    private func take() -> TestGate? {
        lock.lock()
        defer { lock.unlock() }
        return gates.isEmpty ? nil : gates.removeFirst()
    }
}

