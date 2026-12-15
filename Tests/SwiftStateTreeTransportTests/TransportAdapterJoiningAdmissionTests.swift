// Tests/SwiftStateTreeTransportTests/TransportAdapterJoiningAdmissionTests.swift
//
// A join admits the session as `.joining` (#69): from the admission until its initial sync, the
// session is not a sync recipient and is not reached by `.player` or `.broadcast` frames, so it
// can't get a diff or an event before its JoinResponse and firstSync. On the in-turn path the
// keeper admits inside its join (same synchronous segment as its state change); otherwise the
// adapter admits right after the join returns. Either way exactly once.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct JoiningAdmissionTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

@Payload
struct JoiningAdmissionTestEvent: ServerEventPayload {
    let note: String
}

/// The test transport: records every frame with its target in `send`, in send order. (Recording
/// through a callback in an unstructured Task can reorder frames or miss the latest one.)
private actor SentFrames: Transport {
    var delegate: TransportDelegate?
    private(set) var frames: [(data: Data, target: SwiftStateTreeTransport.EventTarget)] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        frames.append((message, target))
    }

    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates { frames.append((data, target)) }
    }

    /// What `sessionID` received, in order: "joinResponse", "firstSync", "diff", "noChange",
    /// "event" or "other".
    func kinds(for sessionID: SessionID) -> [String] {
        frames.compactMap { frame -> String? in
            guard case .session(let s) = frame.target, s == sessionID else { return nil }
            let decoder = JSONDecoder()
            if let message = try? decoder.decode(TransportMessage.self, from: frame.data) {
                switch message.kind {
                case .joinResponse: return "joinResponse"
                case .event: return "event"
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

private struct Fixture {
    let keeper: LandKeeper<JoiningAdmissionTestState>
    let adapter: TransportAdapter
    let sent: SentFrames
}

private func makeFixture(
    tick: Bool = false,
    attachTransport: Bool = true,
    encoding: InTurnEncoding = .json
) async -> Fixture {
    let definition = tick
        ? Land("joining-admission", using: JoiningAdmissionTestState.self) {
            ServerEvents { Register(JoiningAdmissionTestEvent.self) }
            Rules {
                OnJoin { state, ctx in
                    state.joins += 1
                }
            }
            Lifetime {
                Tick(every: .milliseconds(50)) { _, _ in }
            }
        }
        : Land("joining-admission", using: JoiningAdmissionTestState.self) {
            ServerEvents { Register(JoiningAdmissionTestEvent.self) }
            Rules {
                OnJoin { state, ctx in
                    state.joins += 1
                }
            }
        }
    let sent = SentFrames()
    let transport = sent
    let keeper = LandKeeper(
        definition: definition,
        initialState: JoiningAdmissionTestState(),
        autoStartLoops: false
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "joining-admission",
        encodingConfig: encoding.config,
        pathHashes: encoding == .json ? nil : ["joins": DeterministicHash.fnv1a32("joins")]
    )
    await transport.setDelegate(adapter)
    if attachTransport {
        await keeper.setTransport(adapter)
    }
    return Fixture(keeper: keeper, adapter: adapter, sent: sent)
}

/// The builder-less join, kept for `joinBeforeSetTransport` only: a keeper without its transport
/// has no in-turn join (#1333 PR C decides that row).
private func legacyJoin(
    _ fixture: Fixture,
    session: SessionID,
    client: ClientID,
    player: PlayerID
) async throws -> TransportAdapter.JoinResult {
    await fixture.adapter.onConnect(sessionID: session, clientID: client)
    let result = try await joinSteppingTicksOnTickLand(fixture.keeper) { try await fixture.adapter.performJoin(
        playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev-\(client.rawValue)", metadata: [:]),
        clientID: client,
        sessionID: session,
        authInfo: nil
    ) }
    return try #require(result)
}

private typealias JoinTask = Task<TransportAdapter.JoinResult?, any Error>

/// An in-turn join held before its flip (#1333): flips are held, the join starts, and this
/// returns once it is registered with the transport (`.joinSyncRequested`), so the session is
/// admitted and joining, stepping the tick its commit waits for on a tick land. `flip` releases it. Each call counts one more registration.
private func joinHeld(
    _ fixture: Fixture,
    session: SessionID,
    client: ClientID,
    player: PlayerID,
    registered: TestGate,
    count: Int
) async throws -> JoinTask {
    await fixture.adapter.setJoinFlipHeldForTesting(true)
    await fixture.adapter.onConnect(sessionID: session, clientID: client)
    let join = Task {
        try await fixture.adapter.performJoin( // keeper-entry: allow the row's in-turn join
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev-\(client.rawValue)", metadata: [:]),
            clientID: client,
            sessionID: session,
            authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "joining-admission")
        )
    }
    // On a tick land the join commits at a tick (#954 5c): step one while the join waits for it.
    let reached = try await joinSteppingTicksOnTickLand(fixture.keeper) {
        await registered.waitForArrivals(count, within: testHangBound)
    }
    try #require(reached, "session \(session.rawValue) never registered")
    return join
}

/// A pre-opened gate that counts the in-turn joins' registrations without holding them.
private func registrationSignal(_ fixture: Fixture) async -> TestGate {
    let gate = TestGate()
    gate.open()
    await fixture.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await gate.arrive() })
    return gate
}

/// Releases the held flips and waits for `join`'s answer, stepping ticks on a tick land.
private func flip(_ fixture: Fixture, _ join: JoinTask) async throws -> TransportAdapter.JoinResult {
    await fixture.adapter.setJoinFlipHeldForTesting(false)
    let result = try await joinSteppingTicksOnTickLand(fixture.keeper) { try await join.value }
    let joined = try #require(result)
    // Loud, not silent: a join that fell back to the not-in-turn path would still answer.
    #expect(joined.completedInTurn, "the join took the not-in-turn path")
    return joined
}

@Suite("Joining at admission (#69)", .joinBudgetOff)
struct TransportAdapterJoiningAdmissionTests {
    @Test(
        "A joining session gets no sync frame and no group event before its initial sync",
        arguments: InTurnEncoding.allCases
    )
    func joiningSessionGetsNothingBeforeInitialSync(encoding: InTurnEncoding) async throws {
        let fixture = await makeFixture(tick: true, encoding: encoding)
        let adapter = fixture.adapter
        let s1 = SessionID("s1"), c1 = ClientID("c1"), p1 = PlayerID("p1")
        let registered = await registrationSignal(fixture)
        let join = try await joinHeld(fixture, session: s1, client: c1, player: p1, registered: registered, count: 1)
        defer { join.cancel() }
        #expect(await adapter.isJoining(s1))

        // Held between the admission and the initial sync: group events, then a sync (which
        // also delivers queued opcode 107 events).
        await adapter.sendEvent(AnyServerEvent(JoiningAdmissionTestEvent(note: "all")), to: .all)
        await adapter.sendEvent(AnyServerEvent(JoiningAdmissionTestEvent(note: "p1")), to: .player(p1))
        await adapter.sendEvent(AnyServerEvent(JoiningAdmissionTestEvent(note: "ps")), to: .players([p1]))
        await adapter.syncNow()
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
        let beforeInitialSync = await fixture.sent.kinds(for: s1)
        #expect(beforeInitialSync == [], "frames before the initial sync: \(beforeInitialSync)")

        // The flip hands `.joining` over and sends the JoinResponse and the firstSync first.
        _ = try await flip(fixture, join)
        #expect(await adapter.isJoining(s1) == false)
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
        guard encoding == .json else { return }  // frame kinds below are decoded as JSON
        let afterFlip = await fixture.sent.kinds(for: s1)
        #expect(Array(afterFlip.prefix(2)) == ["joinResponse", "firstSync"])
        // The events addressed to the player while it joined were held, and follow its firstSync.
        #expect(afterFlip.dropFirst(2).filter { $0 == "event" }.count >= 2, "\(afterFlip)")

        // Afterwards the session is a recipient again.
        await adapter.sendEvent(AnyServerEvent(JoiningAdmissionTestEvent(note: "after")), to: .all)
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
        #expect(await fixture.sent.kinds(for: s1).last == "event")
    }

    @Test("An in-turn joining session resolves no target before its flip, not even its own; after it, all three")
    func joiningSessionGetsSessionFrames() async throws {
        // On the builder-less join a joining session still got `.session` frames (its JoinResponse
        // went out before its firstSync). The in-turn join sends the JoinResponse in its flip's
        // element and holds the session's own frames until then (#1333).
        let fixture = await makeFixture(tick: true)
        let s1 = SessionID("s1"), p1 = PlayerID("p1")
        let registered = await registrationSignal(fixture)
        let join = try await joinHeld(fixture, session: s1, client: ClientID("c1"), player: p1, registered: registered, count: 1)
        defer { join.cancel() }
        #expect(await fixture.adapter.sessionIDs(for: .session(s1)) == [])
        #expect(await fixture.adapter.sessionIDs(for: .player(p1)) == [])
        #expect(await fixture.adapter.sessionIDs(for: .broadcast) == [])
        _ = try await flip(fixture, join)
        #expect(await fixture.adapter.sessionIDs(for: .session(s1)) == [s1])
        #expect(await fixture.adapter.sessionIDs(for: .player(p1)) == [s1])
        #expect(await fixture.adapter.sessionIDs(for: .broadcast) == [s1])
    }

    @Test("The in-turn keeper admits inside its join, exactly once")
    func admissionPointAndExactlyOnce() async throws {
        let fixture = await makeFixture(tick: true)
        let adapter = fixture.adapter
        let s1 = SessionID("s1")
        let registered = await registrationSignal(fixture)
        let join = try await joinHeld(fixture, session: s1, client: ClientID("c1"), player: PlayerID("p1"), registered: registered, count: 1)
        defer { join.cancel() }
        try #require(adapter.runsSyncPhaseInTurn(of: fixture.keeper))
        #expect(await adapter.inTurnAdmissionCountForTesting == 1)
        #expect(await adapter.isJoining(s1))
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [s1])
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) != nil, "the admission allocated the slot")
        let result = try await flip(fixture, join)
        #expect(await adapter.inTurnAdmissionCountForTesting == 1, "the flip admits nothing again")
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) == result.playerSlot)
    }

    @Test("A tickless in-turn land: the OnJoin turn inside the join sends the joiner nothing")
    func ticklessOnJoinTurnSendsJoinerNothing() async throws {
        let fixture = await makeFixture()
        let adapter = fixture.adapter
        // A player already joined, so a sync has a recipient and commits.
        let s0 = SessionID("s0"), p0 = PlayerID("p0")
        let registered = await registrationSignal(fixture)
        let first = try await joinHeld(fixture, session: s0, client: ClientID("c0"), player: p0, registered: registered, count: 1)
        defer { first.cancel() }
        _ = try await flip(fixture, first)

        let s1 = SessionID("s1"), p1 = PlayerID("p1")
        let join = try await joinHeld(fixture, session: s1, client: ClientID("c1"), player: p1, registered: registered, count: 2)
        defer { join.cancel() }
        try #require(adapter.runsSyncPhaseInTurn(of: fixture.keeper))
        #expect(await adapter.inTurnAdmissionCountForTesting == 2)
        // An input turn syncs only on request; a sync while the joiner is joining reaches the
        // earlier player (the OnJoin's change) and not the joiner.
        await adapter.syncNow()
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
        #expect(await fixture.sent.kinds(for: s1) == [])
        #expect(await fixture.sent.kinds(for: s0).contains("diff"))

        _ = try await flip(fixture, join)
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "outbound writer never went idle")
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
    }

    @Test("A join before the keeper has its transport is admitted by the adapter")
    func joinBeforeSetTransport() async throws {
        let fixture = await makeFixture(tick: true, attachTransport: false)
        let s1 = SessionID("s1")
        _ = try await legacyJoin(fixture, session: s1, client: ClientID("c1"), player: PlayerID("p1"))
        #expect(await fixture.adapter.inTurnAdmissionCountForTesting == 0)
        #expect(await fixture.adapter.isJoining(s1))
        #expect(await fixture.adapter.membershipSessionIDs(for: PlayerID("p1")) == [s1])
    }

    /// §R16.4.8 (#546 B3-3d 1c-2c, red first): an adapter that isn't its keeper's transport
    /// can't have a join admitted in a keeper step, so the join is refused with `.notAttached`
    /// and admits nothing. Today the adapter's own fallback admits it (`joinEndAdmit`).
    @Test("An unattached join is refused with notAttached, and leaves no member, mapping or keeper entry")
    func unattachedJoinIsRefused() async throws {
        let fixture = await makeFixture(tick: true, attachTransport: false)
        let s1 = SessionID("s1"), player = PlayerID("p1")
        var thrown: (any Error)?
        do {
            _ = try await legacyJoin(fixture, session: s1, client: ClientID("c1"), player: player)
        } catch {
            thrown = error
        }
        #expect(thrown as? JoinFlipError == .notAttached, "the unattached join answered \(String(describing: thrown))")
        #expect(await fixture.adapter.membershipSessionIDs(for: player).isEmpty, "the unattached join left a member")
        #expect(!(await fixture.adapter.isJoining(s1)), "the unattached join left a joining mark")
        #expect(await fixture.keeper.entrySession(for: player) == nil, "the unattached join left a keeper entry")
    }

    @Test("A disconnect while joining clears the joining mark")
    func disconnectWhileJoining() async throws {
        let fixture = await makeFixture(tick: true)
        let s1 = SessionID("s1"), c1 = ClientID("c1"), p1 = PlayerID("p1")
        let registered = await registrationSignal(fixture)
        let join = try await joinHeld(fixture, session: s1, client: c1, player: p1, registered: registered, count: 1)
        defer { join.cancel() }
        #expect(await fixture.adapter.getPlayerSlot(for: p1) != nil, "control: the joining session holds a slot")
        await fixture.adapter.onDisconnect(sessionID: s1, clientID: c1)
        #expect(await fixture.adapter.isJoining(s1) == false)
        #expect(await fixture.adapter.getPlayerSlot(for: p1) == nil)
        // The held join ends disconnected; the release flips nothing.
        await fixture.adapter.setJoinFlipHeldForTesting(false)
        do {
            let result = try await joinSteppingTicksOnTickLand(fixture.keeper) { try await join.value }
            Issue.record("the disconnected join answered \(String(describing: result))")
        } catch let error as JoinFlipError {
            #expect(error == .disconnected)
        }
    }
}

