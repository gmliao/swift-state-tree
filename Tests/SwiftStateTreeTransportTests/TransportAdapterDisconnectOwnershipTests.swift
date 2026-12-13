// Tests/SwiftStateTreeTransportTests/TransportAdapterDisconnectOwnershipTests.swift
//
// A disconnect clears the player's per-player state (sync cache and firstSync mark, initial-sync
// marker, player slot) only when it ends the player's last session (#92).

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct DisconnectOwnershipTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0
}

private func makeAdapter() async -> (TransportAdapter, LandKeeper<DisconnectOwnershipTestState>) {
    let definition = Land("disconnect-ownership", using: DisconnectOwnershipTestState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
        Rules {
            OnJoin { state, _ in
                state.ticks += 1
            }
        }
    }
    let transport = RecordingTransport()
    let keeper = LandKeeper(definition: definition, initialState: DisconnectOwnershipTestState())
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "disconnect-ownership"
    )
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)
    return (adapter, keeper)
}

/// The adapter's in-turn join (#1333): the joiner's JoinResponse and firstSync go out at its flip.
private func join(
    _ adapter: TransportAdapter,
    session: SessionID,
    client: ClientID,
    player: PlayerID
) async throws -> TransportAdapter.JoinResult {
    await adapter.onConnect(sessionID: session, clientID: client)
    let result = try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
        playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev-\(client.rawValue)", metadata: [:]),
        clientID: client,
        sessionID: session,
        authInfo: nil,
        joinResponse: testJoinResponseBuilder(landID: "disconnect-ownership")
    )
    return try #require(result)
}

@Test("An older session's disconnect keeps the player's state while a newer session is in its initial sync")
func olderSessionDisconnectKeepsPlayerState() async throws {
    let (adapter, _) = await makeAdapter()
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")

    let first = try await join(adapter, session: s1, client: c1, player: player)
    #expect(await adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player))

    // S2 joins as the same player and supersedes S1 (newest wins): S1 leaves the membership,
    // and the player's sync state restarts with S2. Its flip is held: admitted, in its initial
    // sync, its firstSync not sent (#1333: the builder-less join held it by not calling it).
    await adapter.setJoinFlipHeldForTesting(true)
    await adapter.onConnect(sessionID: s2, clientID: c2)
    let second = try #require(try await adapter.admitJoin( // keeper-entry: allow the fixture's own adapter; the in-turn admission, its flip held
        playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev-\(c2.rawValue)", metadata: [:]),
        clientID: c2, sessionID: s2, authInfo: nil,
        joinResponse: testJoinResponseBuilder(landID: "disconnect-ownership")
    ))
    #expect(second.completedInTurn)
    #expect(second.playerSlot == first.playerSlot)
    #expect(await adapter.membershipSessionIDs(for: player) == [s2])
    #expect(await adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player) == false)

    // S1's queued disconnect runs while S2 is in its initial sync: it clears nothing of S2's.
    await adapter.onDisconnect(sessionID: s1, clientID: c1)

    #expect(await adapter.isJoiningInTurn(s2), "S2's join was ended by S1's disconnect")
    #expect(await adapter.getPlayerSlot(for: player) == first.playerSlot)
    #expect(await adapter.membershipSessionIDs(for: player) == [s2])

    // S2's flip, released after S1's disconnect, still completes: its JoinResponse and its
    // firstSync go out, so the disconnect left S2's join and its sync state in place.
    await adapter.setJoinFlipHeldForTesting(false)
    // Bounded: a flip that never comes fails the row instead of hanging it.
    #expect(await withinHangBound { try? await adapter.awaitJoined(sessionID: s2) }, "S2's flip never came")
    #expect(await adapter.isJoiningInTurn(s2) == false)
    #expect(await adapter.isJoined(sessionID: s2))
    #expect(await adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player))

    // The last session's disconnect clears it all.
    await adapter.onDisconnect(sessionID: s2, clientID: c2)
    #expect(await adapter.isJoined(sessionID: s2) == false)
    #expect(await adapter.getPlayerSlot(for: player) == nil)
    #expect(await adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player) == false)
}

@Test("A registration issued while the disconnect awaits keeper.leave waits for it: the player's state is cleared, then S2 is registered")
func sessionRegisteredDuringLeaveWaitsForIt() async throws {
    let (adapter, keeper) = await makeAdapter()
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")

    _ = try await join(adapter, session: s1, client: c1, player: player)

    // Hold S1's disconnect at `keeper.leave`, inside the membership queue.
    let leaveGate = TestGate()
    await keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
    let disconnect = Task { await adapter.onDisconnect(sessionID: s1, clientID: c1) }
    #expect(await leaveGate.waitForArrivals(1))
    #expect(await adapter.membershipSessionIDs(for: player).isEmpty)

    // During the hold, the host registers S2 for P. Registrations run in the membership queue
    // (#531), so it waits for the disconnect.
    await adapter.onConnect(sessionID: s2, clientID: c2)
    let queued = TestGate()
    queued.open()
    await adapter.installHolds(HoldRegistry.at(.membershipQueued) { await queued.arrive() })
    let registration = Task {
        await adapter.registerSession(sessionID: s2, clientID: c2, playerID: player, authInfo: nil)
    }
    #expect(await queued.waitForArrivals(1), "the registration is queued behind the held disconnect")
    #expect(await adapter.membershipSessionIDs(for: player).isEmpty)

    leaveGate.open()
    await disconnect.value
    await registration.value

    // The disconnect ended P's last session and cleared its state; S2 was registered after.
    #expect(await adapter.getPlayerSlot(for: player) == nil)
    #expect(await adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player) == false)
    #expect(await adapter.membershipSessionIDs(for: player) == [s2])
}

@Test("A player's only session clears the player's state on disconnect")
func onlySessionDisconnectClearsPlayerState() async throws {
    let (adapter, _) = await makeAdapter()
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")

    _ = try await join(adapter, session: s1, client: c1, player: player)
    await adapter.onDisconnect(sessionID: s1, clientID: c1)

    #expect(await adapter.getPlayerSlot(for: player) == nil)
    #expect(await adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(player) == false)
    #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
}
