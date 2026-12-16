// Sources/SwiftStateTreeBenchmarks/BenchmarkJoinResponse.swift
//
// The JoinResponse builder the adapter benchmarks' joins pass, so each join completes in a turn as
// the router's does (#1333): the JoinResponse and the joiner's firstSync go out in the join's flip.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// A JSON JoinResponse frame for `landID`, from the final player ID and slot, as the router builds
/// it, except that `encoding` and `stateUpdateFeatures` stay nil where the router fills them in
/// (LandRouter's join): no benchmark client reads them.
func benchmarkJoinResponse(landID: String) -> @Sendable (PlayerID, Int32) throws -> Data {
    let id = LandID(landID)
    return { playerID, playerSlot in
        try TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.joinResponse(
            requestID: "benchmark-join", success: true, landType: id.landType, landInstanceId: id.instanceId,
            landID: id.rawValue, playerID: playerID.rawValue, playerSlot: playerSlot, encoding: nil,
            reason: nil, stateUpdateFeatures: nil))
    }
}

/// Joins one player with a response builder and stops the run on denial (#1333).
func benchmarkJoin(
    adapter: TransportAdapter, landID: String, playerSession: PlayerSession, clientID: ClientID, sessionID: SessionID
) async {
    let joined: TransportAdapter.JoinResult?
    do {
        joined = try await adapter.performJoin(
            playerSession: playerSession, clientID: clientID, sessionID: sessionID,
            authInfo: nil, joinResponse: benchmarkJoinResponse(landID: landID)
        )
    } catch {
        fatalError("benchmark join of \(sessionID.rawValue) threw \(error)")
    }
    guard joined != nil else {
        fatalError("benchmark join of \(sessionID.rawValue) was denied")
    }
}
