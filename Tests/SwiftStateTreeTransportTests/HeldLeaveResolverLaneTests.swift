// Tests/SwiftStateTreeTransportTests/HeldLeaveResolverLaneTests.swift
//
// #363: a held OnLeave resolver of one player, and what other players' joins and leaves do
// meanwhile. At the keeper they proceed. Through the adapter a leave queues behind the leave on
// the land-wide membership lane (`landLane`), so a slow resolver holds it up to its deadline; a
// join no longer does (#546 B3-3d D1: a join's start takes only its session's lane). The adapter
// row pins the leave as a known issue; whether leaves should leave the lane is a design choice
// (#363).

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@PlainData
private struct HeldLeaveOut: ResolverOutput { let seen: String }

/// Holds a leave on the gate installed for its client (`HeldLeaveGates`); other clients pass.
private struct HeldLeaveResolver: ContextResolver {
    typealias Output = HeldLeaveOut
    static func resolve(ctx: ResolverContext) async throws -> HeldLeaveOut {
        if let gate = HeldLeaveGates.gate(for: ctx.clientID.rawValue) { await gate.arrive() }
        return HeldLeaveOut(seen: ctx.playerID.rawValue)
    }
}

private enum HeldLeaveGates {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]
    static func install(_ gate: TestGate, for client: String) { lock.withLock { gates[client] = gate } }
    static func gate(for client: String) -> TestGate? { lock.withLock { gates[client] } }
}

@StateNodeBuilder
private struct HeldLeaveState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    @Sync(.broadcast) var leaves: Int = 0
}

private func heldLeaveDefinition() -> LandDefinition<HeldLeaveState> {
    Land("held-leave", using: HeldLeaveState.self) {
        Rules {
            OnJoin { state, _ in state.joins += 1 }
            OnLeave(resolvers: HeldLeaveResolver.self) { state, _, _ in state.leaves += 1 }
        }
    }
}

@Suite("A held OnLeave resolver and the other players' joins and leaves (#363)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct HeldLeaveResolverLaneTests {
    @Test("keeper: while player A's OnLeave resolver is held, B joins and B0 leaves")
    func keeperDoesNotSerialize() async throws {
        let gate = TestGate()
        HeldLeaveGates.install(gate, for: "hKeeper")
        let keeper = LandKeeper(definition: heldLeaveDefinition(), initialState: HeldLeaveState(), autoStartLoops: false) // keeper-entry: allow the held per-player leave resolver needs the raw keeper (#363)
        @Sendable func join(_ player: String, _ client: String) async {
            _ = try? await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: player, deviceID: nil, isVerified: true), clientID: ClientID(client),
                sessionID: SessionID(client), services: LandServices(), admitThroughTransport: false, intake: nil,
                attemptEnded: nil, inserted: nil)
        }
        await join("pA", "hKeeper")
        await join("pB0", "cB0")
        let aLeave = Task { try? await keeper.leave(playerID: PlayerID("pA"), clientID: ClientID("hKeeper")) } // keeper-entry: allow the held per-player leave resolver needs the raw keeper (#363)
        #expect(await gate.waitForArrivals(1), "A's leave resolver is held")
        #expect(await withinHangBound { await join("pB", "cB") }, "B's join ends while A's leave resolver is held")
        #expect(await withinHangBound { try? await keeper.leave(playerID: PlayerID("pB0"), clientID: ClientID("cB0")) }, // keeper-entry: allow the held per-player leave resolver needs the raw keeper (#363)
                "B0's leave ends while A's leave resolver is held")
        #expect(await keeper.currentState().leaves == 1, "only B0's OnLeave ran")
        gate.open()
        _ = await aLeave.value
        #expect(await keeper.currentState().leaves == 2)
        await keeper.forceShutdown()
    }

    /// Through the adapter, one more op while A's leave resolver is held. A leave's item queues
    /// on `.membership` behind A's leave, which owns it (`.leaving`, #546 B3-1c PR 4); the lane
    /// snapshot is the event (plan D7). A join's start takes only its session's lane and ends.
    /// Nothing is timed.
    @Test("adapter: while player A's OnLeave resolver is held, another player's leave is queued behind it (known issue #363); a join isn't (#546 D1)",
          .callsOnly("a disconnect queued on .membership behind a held leave resolver: by mail a disconnect takes only its session's lane; by mail: the S3 leave rows (Code-1's table)"), arguments: ["join", "leave"])
    func adapterQueuesBehindTheLeave(op: String) async throws {
        let gate = TestGate()
        HeldLeaveGates.install(gate, for: "hZ-\(op)")
        let keeper = LandKeeper(definition: heldLeaveDefinition(), initialState: HeldLeaveState(), autoStartLoops: false) // keeper-entry: allow the lane snapshot needs the adapter on a raw keeper (#363)
        let transport = WebSocketTransport()
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "held-leave:\(op)")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let builder = testJoinResponseBuilder(landID: "held-leave:\(op)")
        @Sendable func join(_ player: String, _ client: String) async {
            await adapter.onConnect(sessionID: SessionID(client), clientID: ClientID(client))
            _ = try? await adapter.performJoin( // keeper-entry: allow the lane snapshot needs the adapter on a raw keeper (#363)
                playerSession: PlayerSession(playerID: player, deviceID: "d", metadata: [:]), clientID: ClientID(client),
                sessionID: SessionID(client), authInfo: nil, joinResponse: builder)
        }
        await join("pZ", "hZ-\(op)")
        await join("pB0", "cB0")
        // The lanes' places as events (#546 B3-1c PR 4 plan D7), read while A's leave holds them.
        let places = LanePlaces(adapter: adapter)

        let aLeave = Task { await adapter.onDisconnect(sessionID: SessionID("hZ-\(op)"), clientID: ClientID("hZ-\(op)")) }
        #expect(await gate.waitForArrivals(1), "A's leave resolver is held")
        let other = Task {
            if op == "join" {
                await join("pB", "cB")
            } else {
                await adapter.onDisconnect(sessionID: SessionID("cB0"), clientID: ClientID("cB0"))
            }
        }
        if op == "leave" {
            // B0's disconnect queues on `.membership` behind A's `.leaving` owner (known issue #363).
            #expect(await places.waitFor { !$0.land.queue.isEmpty }, "the other player's op never queued")
        } else {
            // A join's start takes only its session's lane: it ends without waiting on A.
            #expect(await withinHangBound { _ = await other.value }, "B's join waited for A's held leave")
        }
        let lanes = await adapter.membershipLanesForTesting()
        if op == "join" {
            // Since #546 B3-3d D1 (1c-2d) a join's start takes only its session's lane.
            #expect(lanes.land.queue.isEmpty, "the join waits behind A's leave: land lane owner \(String(describing: lanes.land.owner)), queue \(lanes.land.queue.count)")
            // B's join ends while A's leave resolver is still held: B is joined, with its entry.
            let joined = await withinHangBound { _ = await other.value }
            #expect(joined, "B's join waited for A's held leave")
            #expect(await adapter.membershipSessionIDs(for: PlayerID("pB")) == [SessionID("cB")])
            #expect(await keeper.entrySession(for: PlayerID("pB"))?.sessionID == SessionID("cB"))
            #expect(await keeper.currentState().leaves == 0, "A's leave ran before B's join ended")
        } else {
            withKnownIssue("#363: the leave queues behind A's held leave resolver on the land lane") {
                #expect(lanes.land.queue.isEmpty, "the op waits behind A's leave: land lane owner \(String(describing: lanes.land.owner)), queue \(lanes.land.queue.count)")
            }
        }
        gate.open()
        _ = await aLeave.value
        _ = await other.value
        #expect(await adapter.membershipLanesForTesting().allFree, "every lane is free once both ended")
        await keeper.forceShutdown()
    }
}
