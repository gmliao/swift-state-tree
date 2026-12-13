// Examples/GameDemo/Sources/EncodingBenchmark/BenchmarkJoinResponse.swift
//
// The JoinResponse builder the benchmark's joins pass, so each join completes in a turn as the
// router's does (#1333): the JoinResponse and the joiner's firstSync go out in the join's flip.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// A JSON JoinResponse frame for `landID`, from the final player ID and slot, as the router builds it.
func benchmarkJoinResponse(landID: String) -> @Sendable (PlayerID, Int32) -> Data? {
    let id = LandID(landID)
    return { playerID, playerSlot in
        try? TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.joinResponse(
            requestID: "benchmark-join", success: true, landType: id.landType, landInstanceId: id.instanceId,
            landID: id.rawValue, playerID: playerID.rawValue, playerSlot: playerSlot, encoding: nil,
            reason: nil, stateUpdateFeatures: nil))
    }
}
