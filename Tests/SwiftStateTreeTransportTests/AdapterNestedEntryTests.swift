// The adapter's nested-entry guard (#546 B2-1): a call into the adapter's turn core from inside
// that core's own work (a `read`, a step, the segment's `flush`) would stop the process in the
// core. The adapter refuses it first, through its keeper, which counts a re-entry, notes the
// failure and closes the output gate, so the land ends instead of the process.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

#if DEBUG
// The probe is DEBUG-only (`TransportAdapter.nestedEntryProbeForTesting`).
@Suite("The adapter refuses a nested entry into its own core (#546 B2-1)")
struct AdapterNestedEntryTests {
    @Test("a lag query from inside the core's work is refused through the keeper, and the land ends", arguments: TransportAdapter.NestedEntryProbe.allCases)
    func nestedEntryIsRefused(_ probe: TransportAdapter.NestedEntryProbe) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let violationsBefore = await land.keeper.reentryViolationsForTesting
        #expect(land.keeper.pendingFailureForTesting == nil)
        #expect(!land.adapter.outputGate.isClosed, "\(probe): the gate was closed before the probe")

        #expect(await land.adapter.nestedEntryProbeForTesting(probe), "\(probe): the query wasn't refused")
        // The refusal closes the adapter's gate at once, before the keeper's next step.
        #expect(land.adapter.outputGate.isClosed, "\(probe): the gate wasn't closed at the refusal")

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
#endif

@Suite("The bounded background-sync wait withdraws its waiter (#546 B2-1)")
struct AdapterBackgroundWaitBoundTests {
    @Test("a quiescence wait that times out on a held repair flow leaves no .backgroundIdle waiter, and the flow still retires")
    func timedOutWaitLeavesNoWaiter() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        await land.adapter.installHolds(HoldRegistry.at(.failedPlanFollowUp) { await gate.arrive() })
        await land.adapter.beginBackgroundSyncForTesting()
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

    @Test("a cancelled quiescence wait on a held repair returns false at once, not at its deadline (Review r1 on #1229)")
    func cancelledWaitReturnsAtOnce() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        await land.adapter.installHolds(HoldRegistry.at(.failedPlanFollowUp) { await gate.arrive() })
        await land.adapter.beginBackgroundSyncForTesting()
        #expect(await gate.waitForArrivals(1), "the repair never reached its hold")

        let adapter = land.adapter
        // Its deadline is far past the race's bound: only the cancel can end it in time.
        let wait = Task { await adapter.waitForSyncQuiescenceForTesting(timeout: .seconds(600)) }
        wait.cancel()
        let outcome = await raceDeadline(.seconds(10)) { await wait.value }
        guard case .finished(.success(let quiet)) = outcome else {
            Issue.record("the cancelled wait didn't return before the bound: \(outcome)")
            gate.open()
            return
        }
        #expect(quiet == false, "a cancelled wait reported quiescence")
        #expect(await land.adapter.waiterCountForTesting(.backgroundIdle) == 0)

        gate.open()
        await land.adapter.waitForBackgroundSyncsForTesting()
        await land.adapter.installHolds(nil)
    }
}

@Suite("An ended lag sync counts until its worker returns (#546 B2-1, Review r0 S2 on #1229)")
struct AdapterEndedLagSyncWaitTests {
    @Test("after the timer's stop ends a held lag sync, its epoch and the background stay busy until the worker returns")
    func endedWorkerStillCounts() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) { await gate.arrive() })
        await land.adapter.beginBackgroundSyncForTesting(lagEpoch: 7)
        #expect(await gate.waitForArrivals(1), "the lag sync never reached its hold")
        // A named end (`.endLagSyncs`): the record goes, the worker is still out.
        await land.adapter.stopSyncLagTimer()
        #expect(await land.adapter.hasLiveBackgroundSyncs, "the ended worker no longer counts as background work")
        #expect(await land.adapter.lagSyncLive(epoch: 7), "the ended worker's epoch no longer counts")

        gate.open()
        await land.adapter.waitForSyncLagTimerSyncsForTesting(epoch: 7)
        #expect(await land.adapter.lagSyncLive(epoch: 7) == false)
        await land.adapter.waitForBackgroundSyncsForTesting()
        #expect(await land.adapter.hasLiveBackgroundSyncs == false)
        await land.adapter.installHolds(nil)
    }
}
