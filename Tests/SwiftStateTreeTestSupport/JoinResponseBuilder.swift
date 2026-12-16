// Tests/SwiftStateTreeTestSupport/JoinResponseBuilder.swift
//
// The JoinResponse builder a test passes to `TransportAdapter.performJoin(joinResponse:)` when its
// fixture owns its adapter (#1333): the router's in-turn join needs one, and the frame it builds
// is sent at the flip, before the joiner's firstSync. `AdapterTestHarness` builds the same frame
// for the joins it makes.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// A JSON JoinResponse frame for `landID`, built from the final player ID and slot.
package func testJoinResponseBuilder(
    landID: String, requestID: String = "test-join"
) -> @Sendable (PlayerID, Int32) throws -> Data {
    let id = LandID(landID)
    return { playerID, playerSlot in
        try TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.joinResponse(
            requestID: requestID, success: true, landType: id.landType, landInstanceId: id.instanceId,
            landID: id.rawValue, playerID: playerID.rawValue, playerSlot: playerSlot, encoding: nil,
            reason: nil, stateUpdateFeatures: nil))
    }
}
