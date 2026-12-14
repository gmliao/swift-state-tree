// Tests/SwiftStateTreeTransportTests/TransportAdapterConcurrencyTests.swift
//
// Tests for concurrency scenarios - multiple sessions, same playerID, rapid connect/disconnect

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

// MARK: - Test State

@StateNodeBuilder
struct ConcurrencyTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]

    @Sync(.broadcast)
    var joinCount: Int = 0
}

// MARK: - Helper Types

actor ManagedCounter {
    private var count: Int = 0

    func increment() {
        count += 1
    }

    var value: Int {
        count
    }
}

actor LeaveTracker {
    private var called = false
    private var playerID: PlayerID?

    func record(playerID: PlayerID) {
        self.called = true
        self.playerID = playerID
    }

    func getInfo() -> (called: Bool, playerID: PlayerID?) {
        (called: called, playerID: playerID)
    }
}

// MARK: - Tests

@Test("Multiple sessions join in rapid succession", .joinBudgetOff)
func testMultipleSessionsJoinInRapidSuccession() async throws {
    // Arrange
    let definition = Land(
        "concurrency-test",
        using: ConcurrencyTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
                state.joinCount += 1
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { ConcurrencyTestState() })
    let keeper = h.keeper, adapter = h.adapter

    // Act: Connect and join multiple sessions in rapid succession
    let sessions = (1...5).map { SessionID("sess-\($0)") }
    let clients = (1...5).map { ClientID("cli-\($0)") }

    for (session, client) in zip(sessions, clients) {
        await h.connect(session, clientID: client)
    }

    // Join all sessions rapidly (not truly concurrent, but rapid succession)
    for (index, session) in sessions.enumerated() {
        let joinRequest = TransportMessage.join(
            requestID: "join-\(index)",
            landType: "concurrency-test",
            landInstanceId: nil,
            playerID: "player-\(index)", // Use unique playerID for each session
            deviceID: nil,
            metadata: nil
        )
        let joinData = try JSONEncoder().encode(joinRequest)
        // The legacy join is handled inside `onMessage`: it returns once the join is done.
        await h.send(joinData, from: session)
    }

    // Assert: All sessions should be joined
    for session in sessions {
        let joined = await adapter.isJoined(sessionID: session)
        #expect(joined, "Session \(session.rawValue) should be joined")
    }

    // Assert: State should have all players
    let state = await keeper.currentState()
    let expectedPlayerIDs = (0..<5).map { PlayerID("player-\($0)") }
    for playerID in expectedPlayerIDs {
        #expect(state.players[playerID] == "Joined", "Player \(playerID.rawValue) should be in state")
    }
    #expect(state.players.count == 5, "State should have 5 players, got \(state.players.count)")
    #expect(state.joinCount == 5, "Join count should be 5, got \(state.joinCount)")
}

@Test("Duplicate playerID login kicks old session (Kick Old strategy)", .joinBudgetOff)
func testDuplicatePlayerIDKicksOldSession() async throws {
    // Arrange
    let onLeaveTracker = LeaveTracker()
    // Counts the OnLeave handler's record (open, so arrivals only count).
    let leaveRecorded = TestGate()
    leaveRecorded.open()

    let definition = Land(
        "concurrency-test",
        using: ConcurrencyTestState.self
    ) {
        AccessControl { UnverifiedTakeover() }  // takes over by name, without a token (#1097 step 6)
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
                state.joinCount += 1
            }

            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
                Task {
                    await onLeaveTracker.record(playerID: ctx.playerID)
                    await leaveRecorded.arrive()
                }
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { ConcurrencyTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let sharedPlayerID = "shared-player"
    let session1 = SessionID("sess-1")
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")

    // Act: Connect both sessions
    await h.connect(session1, clientID: client1)
    await h.connect(session2, clientID: client2)

    // Act: Join first session with playerID
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landType: "concurrency-test",
        landInstanceId: nil,
        playerID: sharedPlayerID,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: session1)

    // Assert: First session should be joined
    let joined1 = await adapter.isJoined(sessionID: session1)
    #expect(joined1, "Session 1 should be joined")

    // Act: Join second session with same playerID (should kick first session)
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landType: "concurrency-test",
        landInstanceId: nil,
        playerID: sharedPlayerID,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    await h.send(joinData2, from: session2)

    // Assert: First session should be kicked (not joined)
    let joined1After = await adapter.isJoined(sessionID: session1)
    #expect(!joined1After, "Session 1 should be kicked after duplicate login")

    // Assert: Second session should be joined
    let joined2 = await adapter.isJoined(sessionID: session2)
    #expect(joined2, "Session 2 should be joined")

    // Assert: OnLeave should be called for the old session. The handler records from an
    // unstructured `Task`, so wait for its arrival.
    #expect(await leaveRecorded.waitForArrivals(1), "OnLeave did not run")
    let leaveInfo = await onLeaveTracker.getInfo()
    #expect(leaveInfo.called, "OnLeave should be called when old session is kicked")
    #expect(leaveInfo.playerID?.rawValue == sharedPlayerID, "OnLeave should be called with correct playerID")

    // Assert: Only second session should map to playerID
    let playerID1 = await adapter.getPlayerID(for: session1)
    let playerID2 = await adapter.getPlayerID(for: session2)
    #expect(playerID1 == nil, "Session 1 should not map to playerID after being kicked")
    #expect(playerID2?.rawValue == sharedPlayerID, "Session 2 should map to playerID")

    // Assert: getSessions should return only second session
    let playerID = PlayerID(sharedPlayerID)
    let sessions = await adapter.getSessions(for: playerID)
    #expect(sessions.count == 1, "PlayerID should map to 1 session")
    #expect(sessions.contains(session2), "Sessions should include session2")
    #expect(!sessions.contains(session1), "Sessions should not include session1")

    // Assert: State should have the player (only once)
    let state = await keeper.currentState()
    #expect(state.players[playerID] == "Joined", "Player should be in state")
    #expect(state.joinCount == 2, "Join count should be 2 (first join + second join)")
}

@Test("Rapid connect and disconnect maintains state consistency")
func testRapidConnectDisconnect() async throws {
    // Arrange
    let definition = Land(
        "concurrency-test",
        using: ConcurrencyTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
                state.joinCount += 1
            }

            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone). Each
    // reconnect is a new session ID (the transport refuses an ID in use, #1159), so the guest's
    // player is the client's, not the session's: every iteration joins as the same guest, and
    // an entry an earlier leave left behind would refuse the next join (the land doesn't take
    // over by name).
    let h = try await RouterJoinHarness.make(
        definition,
        initialState: { ConcurrencyTestState() },
        createGuestSession: { _, clientID in PlayerSession(playerID: "guest-\(clientID.rawValue)") }
    )
    let keeper = h.keeper, adapter = h.adapter

    // Act: Rapidly connect, join, disconnect, reconnect, rejoin
    let client1 = ClientID("cli-1")
    let guest = PlayerID("guest-cli-1")

    for iteration in 1...3 {
        let session1 = SessionID("sess-1-\(iteration)")
        await h.connect(session1, clientID: client1)

        // Join
        let joinRequest = TransportMessage.join(
            requestID: "join-\(iteration)",
            landType: "concurrency-test",
            landInstanceId: nil,
            playerID: nil,
            deviceID: nil,
            metadata: nil
        )
        let joinData = try JSONEncoder().encode(joinRequest)
        await h.send(joinData, from: session1)
        // The disconnect's subject is a completed join: its flip, JoinResponse and firstSync.
        await h.settle()

        // Verify joined, as the same guest
        let joined = await adapter.isJoined(sessionID: session1)
        #expect(joined, "Session should be joined in iteration \(iteration)")
        #expect(await adapter.getPlayerID(for: session1) == guest, "Iteration \(iteration) joined as another player")
        #expect(await keeper.currentState().players == [guest: "Joined"], "Iteration \(iteration)'s keeper players")

        // Disconnect: waits for the router's forward and the adapter's leave.
        await h.disconnect(session1)

        // Verify not joined
        let notJoined = await adapter.isJoined(sessionID: session1)
        #expect(!notJoined, "Session should not be joined after disconnect in iteration \(iteration)")
        #expect(await adapter.getSessions(for: guest).isEmpty, "The guest kept a session after disconnect in iteration \(iteration)")
    }

    // Final state check
    let state = await keeper.currentState()
    #expect(state.players.isEmpty, "State should be empty after all disconnects")
    #expect(state.joinCount == 3, "Each iteration's join should run OnJoin once, got \(state.joinCount)")
}

/// Holds the OnLeave resolver of a session registered here ("Join during leave").
private enum JoinDuringLeaveHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

@PlainData
struct JoinDuringLeaveOutput: ResolverOutput {}

struct JoinDuringLeaveResolver: ContextResolver {
    typealias Output = JoinDuringLeaveOutput

    static func resolve(ctx: ResolverContext) async throws -> JoinDuringLeaveOutput {
        if let gate = JoinDuringLeaveHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        return JoinDuringLeaveOutput()
    }
}

/// The adapter core's parks, seen at each segment's end (`observeParksForTesting`), as in
/// `TransportAdapterJoinFlipTests`: a gate's park is an event here.
private final class JoinDuringLeaveParks: @unchecked Sendable {
    private let lock = NSLock()
    private var last = 0
    private var waits: [(above: Int, gate: TestGate, fired: Bool)] = []

    /// The parked count at the latest segment end.
    var current: Int { lock.withLock { last } }

    /// A gate that gets one arrival at the first segment end with more than `above` parked.
    func whenAbove(_ above: Int) -> TestGate {
        let gate = TestGate()
        gate.open()
        lock.withLock { waits.append((above, gate, false)) }
        return gate
    }

    func note(_ parked: Int) {
        var fired: [TestGate] = []
        lock.withLock {
            last = parked
            for index in waits.indices where !waits[index].fired && parked > waits[index].above {
                waits[index].fired = true
                fired.append(waits[index].gate)
            }
        }
        for gate in fired { Task { await gate.arrive() } }
    }
}

@Test("Join during leave maintains state consistency", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
func testJoinDuringLeave() async throws {
    // Arrange
    let onLeaveCallCount = ManagedCounter()
    // Counts the OnLeave handler's increment (open, so arrivals only count).
    let leaveCounted = TestGate()
    leaveCounted.open()

    let definition = Land(
        "concurrency-test",
        using: ConcurrencyTestState.self
    ) {
        // Takes over by name, without a token (#1097 step 6), should the join find a live entry.
        AccessControl { UnverifiedTakeover() }
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
                state.joinCount += 1
            }

            // The first session's leave is held in its resolver: the leave has begun, OnLeave
            // isn't applied yet.
            OnLeave(resolvers: JoinDuringLeaveResolver.self) { state, _, ctx in
                state.players.removeValue(forKey: ctx.playerID)
                Task {
                    await onLeaveCallCount.increment()
                    await leaveCounted.arrive()
                }
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { ConcurrencyTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let playerID = "player-1"
    let pid = PlayerID(playerID)
    let session1 = JoinDuringLeaveHold.gates.fresh { SessionID("sess-1-\($0)") }
    let leaveHeld = JoinDuringLeaveHold.gates.gate(session1)
    defer { leaveHeld.open() }
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")

    // Act: Connect and join first session
    await h.connect(session1, clientID: client1)
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landType: "concurrency-test",
        playerID: playerID,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: session1)
    await h.settle()
    #expect(await adapter.isJoined(sessionID: session1), "Session 1 should be joined")

    // Holds the second join's item at `.membershipQueued`, before its lane gate: the leave's
    // item is the queue's first arrival from here, the join's the second.
    let joinQueued = TestGate()
    defer { joinQueued.open() }
    await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.membershipQueued, arrival: 2) { await joinQueued.arrive() }.hook)
    let parks = JoinDuringLeaveParks()
    // Debug builds only: a release build has no park hook, and skips the park wait below.
    let parksObserved = await adapter.observeParksForTesting { parked, _ in parks.note(parked) }

    // Act: the first session's leave starts, and is held in its OnLeave resolver. Its end is
    // reported through a gate, so the test never awaits a call a regression could park.
    let leaveEnded = TestGate()
    leaveEnded.open()
    let leaveTask = Task {
        await h.disconnect(session1)
        await leaveEnded.arrive()
    }
    defer { leaveTask.cancel() }
    guard await leaveHeld.waitForArrivals(1) else {
        Issue.record("the first session's leave never reached its OnLeave resolver")
        return
    }

    // Act: while the leave is in flight, a second session joins as the same player. Its item
    // queues behind the leave in the adapter's membership queue, and parks at its lane gate.
    await h.connect(session2, clientID: client2)
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landType: "concurrency-test",
        landInstanceId: nil,
        playerID: playerID,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    let joinEnded = TestGate()
    joinEnded.open()
    let joinTask = Task {
        await h.send(joinData2, from: session2)
        await joinEnded.arrive()
    }
    defer { joinTask.cancel() }
    guard await joinQueued.waitForArrivals(1) else {
        Issue.record("the second join never reached the membership queue during the leave")
        return
    }
    // Released into its lane gate: it parks there, behind the held leave, before anything is read.
    let joinParked = parks.whenAbove(parks.current)
    joinQueued.open()
    if parksObserved {
        guard await joinParked.waitForArrivals(1) else {
            Issue.record("the second join never parked at its lane gate behind the leave")
            return
        }
    }
    // The leave is held: the second join's OnJoin hasn't run, and the first's OnLeave isn't applied.
    let during = await keeper.currentState()
    #expect(during.joinCount == 1, "the second join's OnJoin ran during the leave")
    #expect(during.players == [pid: "Joined"], "the leave's OnLeave applied before its release")

    leaveHeld.open()
    #expect(await leaveEnded.waitForArrivals(1), "the first session's leave didn't end after its release")
    #expect(await joinEnded.waitForArrivals(1), "the second join didn't end after the leave")
    await h.settle()

    // Assert: First session should be disconnected
    let joined1After = await adapter.isJoined(sessionID: session1)
    #expect(!joined1After, "Session 1 should not be joined")

    // Assert: Second session should be joined
    let joined2 = await adapter.isJoined(sessionID: session2)
    #expect(joined2, "Session 2 should be joined")
    #expect(await adapter.getSessions(for: pid) == [session2], "The player's sessions")

    // Assert: OnLeave should be called
    // The handler counts from an unstructured `Task`, so wait for its arrival.
    #expect(await leaveCounted.waitForArrivals(1), "OnLeave did not run")
    #expect(await onLeaveCallCount.value == 1, "OnLeave should be called once")

    // Assert: OnJoin should be called twice (first join + second join)
    let state = await keeper.currentState()
    #expect(state.joinCount == 2, "OnJoin should be called twice")

    // Assert: State should have player (only one)
    #expect(state.players[pid] == "Joined", "Player should be in state")
    #expect(state.players.count == 1, "State should have exactly 1 player")
}

@Test("Rapid leave and join maintains state consistency")
func testRapidLeaveAndJoin() async throws {
    // Arrange
    let definition = Land(
        "concurrency-test",
        using: ConcurrencyTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
                state.joinCount += 1
            }

            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { ConcurrencyTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let playerID = "player-1"
    let player = PlayerID(playerID)
    let client = ClientID("cli-1")

    // Act: Rapidly leave and join multiple times, as the same player. A new connection gets a
    // new session ID (the transport refuses an ID in use, #1159); "Multiple state transitions on
    // one session ID, at the adapter" covers a reused ID.
    for iteration in 1...3 {
        let session = SessionID("sess-1-\(iteration)")
        await h.connect(session, clientID: client)

        // Join
        let joinRequest = TransportMessage.join(
            requestID: "join-\(iteration)",
            landType: "concurrency-test",
            landInstanceId: nil,
            playerID: playerID,
            deviceID: nil,
            metadata: nil
        )
        let joinData = try JSONEncoder().encode(joinRequest)
        await h.send(joinData, from: session)
        // The disconnect's subject is a completed join: its flip, JoinResponse and firstSync.
        await h.settle()

        // Verify joined
        let joined = await adapter.isJoined(sessionID: session)
        #expect(joined, "Session should be joined in iteration \(iteration)")
        #expect(await adapter.getSessions(for: player) == [session], "The player's sessions in iteration \(iteration)")
        #expect(await keeper.currentState().players == [player: "Joined"], "Iteration \(iteration)'s keeper players")

        // Disconnect: waits for the router's forward and the adapter's leave.
        await h.disconnect(session)

        // Verify not joined
        let notJoined = await adapter.isJoined(sessionID: session)
        #expect(!notJoined, "Session should not be joined after disconnect in iteration \(iteration)")
    }

    // Final state check
    let state = await keeper.currentState()
    #expect(state.players.isEmpty, "State should be empty after all disconnects")
    #expect(state.joinCount == 3, "Each iteration's join should run OnJoin once, got \(state.joinCount)")
}
