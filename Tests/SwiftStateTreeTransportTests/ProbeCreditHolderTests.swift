// PROBE (not a row; #546 cut 1, 1c-3): does an unspent reply credit, or anything else, keep the
// keeper or the adapter alive after the keeper's forceShutdown? The row
// recipientlessPlanSeedsEveryField by mail left its spool file after its drain. This runs the
// same row's steps outside `.drainsFixtureKeepers` (so no registry holds the keeper), shuts the
// keeper down itself, prints what the two cores' mailboxes and the keeper's reply table still
// hold, lets go of the fixture, and prints whether weak references to both are nil.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

private final class Weak<T: AnyObject>: @unchecked Sendable { weak var value: T?; init(_ v: T) { value = v } }

@Suite("PROBE 1c-3: what holds a keeper after its shutdown", .timeLimit(.minutes(2)))
struct ProbeCreditHolderTests {
    @Test("PROBE 1c-3 credit holder", .joinBudgetOff, arguments: FirstMemberTickJoinReplayTests.seedPaths)
    func probe(path: (syncTables: Bool, snapshotForSync: Bool)) async throws {
        let channel = ProcessInfo.processInfo.environment["SST_MEMBERSHIP_CHANNEL"] ?? "default"
        var weakKeeper: Weak<LandKeeper<VerifierState>>?
        var weakAdapter: Weak<TransportAdapter>?
        var spool: String?
        do {
            let f = await VerifierFixture.makeThroughRouter(
                encoding: .opcodeJsonArray, rowAddressing: false, syncTables: path.syncTables, snapshotForSync: path.snapshotForSync
            )
            weakKeeper = Weak(f.keeper); weakAdapter = Weak(f.adapter)
            spool = await f.keeper.getReevaluationRecorder()?.getSpoolPath()
            let gate = TestGate()
            await f.adapter.setJoinFlipHeldForTesting(true)
            await f.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await gate.arrive() })
            let join = Task { try await f.join(1) }
            #expect(await withinHangBound { await gate.waitForArrivals(1) })
            await f.adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
            gate.open()
            try await join.value
            await f.tick()
            _ = try await f.replay()
            await f.keeper.forceShutdown()
            let k = f.keeper.liveTurns
            let kTable = k?.keeperBehavior.flowReads?.attemptReplies.counts
            let kBox = k?.core.mailbox
            let aBox = f.adapter.core.mailbox
            print("PROBE 1c3-holder channel=\(channel) path=\(path) after-shutdown"
                + " keeperReplyTable=\(String(describing: kTable))"
                + " keeperMailbox credits=\(String(describing: kBox?.creditCountsForTesting)) queued=\(kBox?.queuedCountForTesting { _ in true } ?? -1) outstandingReplies=\(kBox?.outstandingReplies ?? -1) held=\(kBox?.heldMailForTesting ?? -1)"
                + " adapterMailbox credits=\(String(describing: aBox?.creditCountsForTesting)) queued=\(aBox?.queuedCountForTesting { _ in true } ?? -1) outstandingReplies=\(aBox?.outstandingReplies ?? -1) held=\(aBox?.heldMailForTesting ?? -1)")
        }
        // Gone at once, or after the cores' last jobs end (bounded; a print, not a check).
        var waited = 0
        while (weakKeeper?.value != nil || weakAdapter?.value != nil), waited < 100 {
            try? await Task.sleep(for: .milliseconds(20)); waited += 1 // wall-clock: a probe; a deallocation sends no event to wait on
        }
        let spoolLeft = spool.map { FileManager.default.fileExists(atPath: $0) } ?? false
        print("PROBE 1c3-holder channel=\(channel) path=\(path) after-release keeperNil=\(weakKeeper?.value == nil) adapterNil=\(weakAdapter?.value == nil) waitedMs=\(waited * 20) spool=\(spool ?? "none") spoolLeft=\(spoolLeft)")
    }
}
