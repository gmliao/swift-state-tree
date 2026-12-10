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

@Suite("The bounded background-sync wait withdraws its waiter (#546 B2-1)")
struct AdapterBackgroundWaitBoundTests {
    @Test("a quiescence wait that times out on a held repair flow leaves no .backgroundIdle waiter, and the flow still retires")
    func timedOutWaitLeavesNoWaiter() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        await land.adapter.installHolds(HoldRegistry.at(.failedPlanFollowUp) { await gate.arrive() })
        await land.adapter.beginRepairForTesting()
        // The repair's worker is held past its delay: a background sync is live.
        #expect(await gate.waitForArrivals(1), "the repair never reached its hold")

        #expect(await land.adapter.waitForSyncQuiescenceForTesting(timeout: .milliseconds(200)) == false,
                "the wait returned true while a repair was held")
        // Read right after the helper returned: the cancelled wait was withdrawn, not left parked.
        #expect(await land.adapter.waiterCountForTesting(.backgroundIdle) == 0)

        gate.open()
        await land.adapter.waitForBackgroundSyncsForTesting()
        #expect(await land.adapter.hasLiveBackgroundSyncs == false, "the repair flow didn't retire")
        await land.adapter.installHolds(nil)
    }
}
