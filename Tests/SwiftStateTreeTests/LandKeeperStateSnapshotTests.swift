// Tests/SwiftStateTreeTests/LandKeeperStateSnapshotTests.swift
//
// `LandKeeperProtocol.stateSnapshot()` (#1097 step 8): the erased state read of the public
// protocol answers the broadcast fields only, never a per-player or a `serverOnly` field.

import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct StateSnapshotContractState: StateNodeProtocol {
    @Sync(.broadcast) var round: Int = 0
    @Sync(.perPlayerSlice()) var hands: [PlayerID: Int] = [:]
    @Sync(.serverOnly) var seed: Int = 0
    init() {}
}

@Payload
struct StateSnapshotContractStep: ClientEventPayload {
    init() {}
}

@Suite("LandKeeperProtocol.stateSnapshot: the broadcast fields only", .timeLimit(.minutes(1)))
struct LandKeeperStateSnapshotTests {
    @Test("A snapshot through the protocol holds the broadcast fields, not the per-player or server-only ones")
    func broadcastFieldsOnly() async throws {
        let definition = Land("state-snapshot-contract", using: StateSnapshotContractState.self) {
            ClientEvents { Register(StateSnapshotContractStep.self) }
            Rules {
                OnJoin { state, ctx in state.hands[ctx.playerID] = 3 }
                HandleEvent(StateSnapshotContractStep.self) { state, _, _ in
                    state.round += 1
                    state.seed += 41
                }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: StateSnapshotContractState(), autoStartLoops: false)
        let player = PlayerID("p1")
        _ = try await keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "d1", metadata: [:]),
            clientID: ClientID("c1"), sessionID: SessionID("s1"), services: LandServices()
        )
        try await keeper.handleClientEvent(
            AnyClientEvent(StateSnapshotContractStep()), playerID: player, clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
        await keeper.waitForInFlightWorkForTesting()

        let endpoint: any LandKeeperProtocol = keeper
        let snapshot = try await endpoint.stateSnapshot()
        #expect(snapshot.values["round"] == .int(1))
        #expect(snapshot.values["hands"] == nil, "a per-player field isn't in the broadcast view")
        #expect(snapshot.values["seed"] == nil, "a serverOnly field is never in it")
        #expect(Set(snapshot.values.keys) == ["round"])
    }
}
