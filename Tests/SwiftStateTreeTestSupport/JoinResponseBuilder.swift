// Tests/SwiftStateTreeTestSupport/JoinResponseBuilder.swift
//
// The JoinResponse builder a test passes to `TransportAdapter.performJoin(joinResponse:)` when its
// fixture owns its adapter (#1333): the router's in-turn join needs one, and the frame it builds
// is sent at the flip, before the joiner's firstSync. `AdapterTestHarness` builds the same frame
// for the joins it makes.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// A JSON JoinResponse frame for `landID`, built from the final player ID and slot. An encode
/// failure traps with a message: a nil frame would silently send the join down the not-in-turn
/// path (#1333), turning a migrated row back into a legacy one.
package func testJoinResponseBuilder(
    landID: String, requestID: String = "test-join"
) -> @Sendable (PlayerID, Int32) -> Data? {
    let id = LandID(landID)
    return { playerID, playerSlot in
        do {
            return try TransportEncodingConfig.json.makeMessageEncoder().encode(TransportMessage.joinResponse(
                requestID: requestID, success: true, landType: id.landType, landInstanceId: id.instanceId,
                landID: id.rawValue, playerID: playerID.rawValue, playerSlot: playerSlot, encoding: nil,
                reason: nil, stateUpdateFeatures: nil))
        } catch {
            preconditionFailure("testJoinResponseBuilder: the JoinResponse didn't encode (\(error)); a nil frame would send the join down the not-in-turn path")
        }
    }
}
