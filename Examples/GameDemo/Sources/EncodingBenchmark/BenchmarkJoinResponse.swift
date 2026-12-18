// Examples/GameDemo/Sources/EncodingBenchmark/BenchmarkJoinResponse.swift
//
// The JoinResponse builder the benchmark's joins pass, so each join completes in a turn as the
// router's does (#1333): the JoinResponse and the joiner's firstSync go out in the join's flip.

import Foundation
@_spi(Testing) import SwiftStateTree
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

/// Joins one player with the builder join, stepping the keeper's ticks until it is answered, and
/// exits when the join is denied or throws. Bind the keeper to `adapter` (`attachTransport`)
/// before joining, as `TransportAdapterBenchmarkHandle.performJoin` requires.
@discardableResult
func benchmarkJoin<State: StateNodeProtocol>(
    keeper: LandKeeper<State>,
    adapter: TransportAdapterBenchmarkHandle<State>,
    landID: String,
    playerSession: PlayerSession,
    clientID: ClientID,
    sessionID: SessionID
) async -> TransportAdapterBenchmarkHandle<State>.Joined {
    let joined: TransportAdapterBenchmarkHandle<State>.Joined?
    do {
        joined = try await keeper.stepTicks(until: { try await adapter.performJoin(
            playerSession: playerSession, clientID: clientID, sessionID: sessionID,
            authInfo: nil as AuthenticatedInfo?, joinResponse: benchmarkJoinResponse(landID: landID)
        ) })
    } catch {
        benchmarkJoinFail("the join of \(sessionID.rawValue) threw \(error)")
    }
    guard let joined else { benchmarkJoinFail("the join of \(sessionID.rawValue) was denied") }
    return joined
}

private func benchmarkJoinFail(_ message: String) -> Never {
    try? FileHandle.standardError.write(contentsOf: Data("error: \(message)\n".utf8))
    exit(1)
}
