// The adapter's nested-entry guard (#546 B2-1, narrowed in B2-2): a call into the adapter's turn
// core from inside that core's own work stops the process in the core where the core can't
// queue or step it (a query from a step or a read, a read from a step, a send from a read). The
// adapter refuses those first, through its keeper, which counts a re-entry, notes the failure
// and closes the output gate, so the land ends instead of the process. Every other cell passes.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

#if DEBUG
// The probe is DEBUG-only (`TransportAdapter.nestedEntryProbeForTesting`).
@Suite("The adapter refuses a nested entry into its own core only where the core would stop (#546 B2-2)")
struct AdapterNestedEntryTests {
    typealias Place = TransportAdapter.NestedEntryProbe
    typealias Kind = TransportAdapter.CoreEntryKind

    /// The cells the core stops the process on (plan rev 0.4 §3.3, P-B22-1): a query from a
    /// step or a read (either), a read from a step, a send from a read made outside a segment. A
    /// send from a read opened inside a segment queues. Every other cell queues or steps.
    static func stops(_ place: Place, _ kind: Kind) -> Bool {
        switch (kind, place) {
        case (.query, .step), (.query, .read), (.query, .readInSegment), (.read, .step), (.send, .read): return true
        default: return false
        }
    }

    @Test("an entry the core would stop on is refused through the keeper and the land ends; any other passes", arguments: Place.allCases, Kind.allCases)
    func nestedEntry(_ place: Place, _ kind: Kind) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let violationsBefore = await land.keeper.reentryViolationsForTesting
        #expect(land.keeper.pendingFailureForTesting == nil)
        #expect(!land.adapter.outputGate.isClosed, "\(place) \(kind): the gate was closed before the probe")

        let refused = await land.adapter.nestedEntryProbeForTesting(place, kind)
        guard Self.stops(place, kind) else {
            #expect(!refused, "\(place) \(kind): an entry the core allows was refused")
            #expect(!land.adapter.outputGate.isClosed, "\(place) \(kind): the gate was closed")
            #expect(await land.keeper.reentryViolationsForTesting == violationsBefore, "\(place) \(kind): a re-entry was counted")
            #expect(land.keeper.pendingFailureForTesting == nil, "\(place) \(kind): a failure was noted")
            _ = try await land.okActionThroughKeeper(amount: 1)
            #expect(land.keeper.failure == nil, "\(place) \(kind): the land ended")
            return
        }
        #expect(refused, "\(place) \(kind): the entry wasn't refused")
        // The refusal closes the adapter's gate at once, before the keeper's next step.
        #expect(land.adapter.outputGate.isClosed, "\(place) \(kind): the gate wasn't closed at the refusal")

        #expect(await land.keeper.reentryViolationsForTesting - violationsBefore == 1, "\(place) \(kind): one re-entry counted")
        let pending = land.keeper.pendingFailureForTesting
        #expect(pending?.kind == .keeperReentry, "\(place) \(kind): \(String(describing: pending))")
        #expect(pending?.detail.contains("TransportAdapter.nestedEntryProbe") == true, "\(place) \(kind): the entry is named")
        // The keeper's next step takes the noted failure: the land ends.
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.okActionThroughKeeper(amount: 1) }
        #expect(land.keeper.failure?.kind == .keeperReentry, "\(place) \(kind): \(String(describing: land.keeper.failure))")
        await land.keeper.waitUntilDrained()
    }
}
#endif

@Suite("The bounded background-sync wait withdraws its waiter (#546 B2-1)")
struct AdapterBackgroundWaitBoundTests {
    @Test("a quiescence wait that times out on a held lag sync flow leaves no .backgroundIdle waiter, and the flow still retires")
    func timedOutWaitLeavesNoWaiter() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) { await gate.arrive() })
        await land.adapter.beginBackgroundSyncForTesting(lagEpoch: land.adapter.syncLagTimerEpochForTesting)
        #expect(await gate.waitForArrivals(1, within: .seconds(10)), "the lag sync never reached its hold")

        #expect(await land.adapter.waitForSyncQuiescenceForTesting(timeout: .milliseconds(200)) == false,
                "the wait returned true while a lag sync was held")
        // Read right after the helper returned: the cancelled wait was withdrawn, not left parked.
        #expect(await land.adapter.waiterCountForTesting(.backgroundIdle) == 0)

        gate.open()
        #expect(await withinHangBound { await land.adapter.waitForBackgroundSyncsForTesting() }, "the background sync never finished")
        #expect(await land.adapter.hasLiveBackgroundSyncs == false, "the lag sync flow didn't retire")
        await land.adapter.installHolds(nil)
    }

    @Test("a cancelled quiescence wait on a held lag sync returns false at once, not at its deadline (Review r1 on #1229)")
    func cancelledWaitReturnsAtOnce() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) { await gate.arrive() })
        await land.adapter.beginBackgroundSyncForTesting(lagEpoch: land.adapter.syncLagTimerEpochForTesting)
        #expect(await gate.waitForArrivals(1, within: .seconds(10)), "the lag sync never reached its hold")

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
        #expect(await withinHangBound { await land.adapter.waitForBackgroundSyncsForTesting() }, "the background sync never finished")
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
        // The current epoch: a request of an older one begins nothing (`staleEpochBeginsNothing`).
        let epoch = await land.adapter.syncLagTimerEpochForTesting
        await land.adapter.beginBackgroundSyncForTesting(lagEpoch: epoch)
        #expect(await gate.waitForArrivals(1, within: .seconds(10)), "the lag sync never reached its hold")
        // A named end (`.endLagSyncs`): the record goes, the worker is still out.
        await land.adapter.stopSyncLagTimer()
        #expect(await land.adapter.hasLiveBackgroundSyncs, "the ended worker no longer counts as background work")
        #expect(await land.adapter.lagSyncLive(epoch: epoch), "the ended worker's epoch no longer counts")

        gate.open()
        await land.adapter.waitForSyncLagTimerSyncsForTesting(epoch: epoch)
        #expect(await land.adapter.lagSyncLive(epoch: epoch) == false)
        #expect(await withinHangBound { await land.adapter.waitForBackgroundSyncsForTesting() }, "the background sync never finished")
        #expect(await land.adapter.hasLiveBackgroundSyncs == false)
        await land.adapter.installHolds(nil)
    }

    @Test("a lag sync request of an epoch the timer left (a stop queued ahead of it) begins no flow (Review on #1236)")
    func staleEpochBeginsNothing() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let gate = TestGate()
        gate.open()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) { await gate.arrive() })
        let old = await land.adapter.syncLagTimerEpochForTesting
        await land.adapter.stopSyncLagTimer()
        await land.adapter.beginBackgroundSyncForTesting(lagEpoch: old)
        #expect(await land.adapter.hasLiveBackgroundSyncs == false, "a stale epoch's request began a flow")
        #expect(await land.adapter.lagSyncLive(epoch: old) == false)
        #expect(await withinHangBound { await land.adapter.waitForBackgroundSyncsForTesting() }, "the background sync never finished")
        await land.adapter.installHolds(nil)
    }
}
