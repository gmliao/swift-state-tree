// The adapter's nested-entry guard (#546 B2-1): a call into the adapter's turn core from inside
// that core's own work (a `read`, a step, the segment's `flush`) would stop the process in the
// core. The adapter refuses it first, through its keeper, which counts a re-entry, notes the
// failure and closes the output gate, so the land ends instead of the process.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@Suite("The adapter refuses a nested entry into its own core (#546 B2-1)")
struct AdapterNestedEntryTests {
    @Test("a lag query from inside the core's work is refused through the keeper, and the land ends", arguments: TransportAdapter.NestedEntryProbe.allCases)
    func nestedEntryIsRefused(_ probe: TransportAdapter.NestedEntryProbe) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let violationsBefore = await land.keeper.reentryViolationsForTesting
        #expect(land.keeper.pendingFailureForTesting == nil)

        #expect(await land.adapter.nestedEntryProbeForTesting(probe), "\(probe): the query wasn't refused")

        #expect(await land.keeper.reentryViolationsForTesting - violationsBefore == 1, "\(probe): one re-entry counted")
        let pending = land.keeper.pendingFailureForTesting
        #expect(pending?.kind == .keeperReentry, "\(probe): \(String(describing: pending))")
        #expect(pending?.detail.contains("TransportAdapter.nestedEntryProbe") == true, "\(probe): the entry is named")
        // The keeper's next step takes the noted failure: the land ends.
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.okActionThroughKeeper(amount: 1) }
        #expect(land.keeper.failure?.kind == .keeperReentry, "\(probe): \(String(describing: land.keeper.failure))")
        await land.keeper.waitUntilDrained()
    }
}
