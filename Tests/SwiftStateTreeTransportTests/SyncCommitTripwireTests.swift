// The sync commit's part 3 under the engine's D27 commit flag (#954 §4.8, #1239; #546 B2-3,
// B2-D9). The non-trapping cases run anywhere; the trapping ones are exit tests, run on Linux
// (the cloud): crash cases don't run on the development Mac. Debug builds only.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTurns

#if DEBUG
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func add(_ value: Bool) { lock.withLock { values.append(value) } }
    var all: [Bool] { lock.withLock { values } }
}

/// Whether the trapping cases run here: set on the Linux runner (`SST_SYNC_COMMIT_TRAPS=1`).
private let runsTraps = ProcessInfo.processInfo.environment["SST_SYNC_COMMIT_TRAPS"] == "1"

@Suite("#546 B2-D9: the sync commit's part 3 runs under the engine's commit flag", .joinBudgetOff, .timeLimit(.minutes(2)))
struct SyncCommitTripwireTests {
    @Test("part 3 runs with the flag set, and the flag is clear once the commit returns")
    func partThreeIsCommitting() async throws {
        let f = await VerifierFixture.make(encoding: .messagepack)
        try await f.join(1)
        let seen = Seen()
        await f.adapter.setSyncCommitPart3ProbeForTesting(.observe { seen.add($0) })
        try await f.set(1, "a")
        await f.tick()
        #expect(seen.all == [true], "\(seen.all)")
        #expect(!FlowTripwire.isCommitting)
    }

    @Test("a log line part 3 defers is emitted through the wrapped logger after the commit, with the flag clear")
    func deferredLogsDontTrap() async throws {
        // Part 3's own lines go through `logAfterCommit`; the probe defers one the same way and
        // reports the flag at its emission, after the wrapped logger took the line. Round 1 on
        // #1246: the earlier version's ticks produced no deferred line, so they observed nothing.
        let f = await VerifierFixture.make(encoding: .messagepack)
        try await f.join(1)
        let seen = Seen()
        await f.adapter.setSyncCommitPart3ProbeForTesting(.deferredLog { seen.add($0) })
        try await f.set(1, "b")
        await f.tick()
        #expect(seen.all == [false], "the deferred line's emission: \(seen.all)")
    }

    @Test("outside a turn the keeper binds a sync ticket: the keeper-entry case has one to enter with")
    func keeperBindsATicketOutsideATurn() async throws {
        let f = await VerifierFixture.make(encoding: .messagepack)
        try await f.join(1)
        #expect(await f.adapter.keeperSyncTurnTicket() != nil)
    }

    @Test("a lapsed lag timer that a firstSync commit restarts ends the older epoch's lag sync after part 3, not in it (Review on #1246)")
    func lapsedTimerRestartsAfterPartThree() async throws {
        let clock = SyncLagManualClock()
        let f = await VerifierFixture.make(encoding: .messagepack, syncSequence: true, coreClock: clock)
        await f.adapter.setSyncLagPolicy(.default)
        await f.adapter.setSyncLagTimerIntervalForTesting(.seconds(3600))
        let held = TestGate()
        await f.adapter.installHolds(HoldRegistry.at(.syncLagTimerSync) { await held.arrive() })
        try await f.join(1)
        let session = SessionID("s1")
        let first = try #require(await f.adapter.syncLagLastCommittedSeqForTesting(session))
        await f.adapter.onSyncAck(first, from: session)
        await f.tick()
        clock.advance(3.5)
        await f.adapter.onSyncAck(first, from: session)
        // A pass requests a lag sync, held at its hold; the only session leaves, so the next
        // pass finds none tracked and the timer lapses with the sync still live.
        try #require(await f.adapter.syncLagTimerPassForTesting())
        try #require(await held.waitForArrivals(1))
        await f.leave(1)
        #expect(await !f.adapter.syncLagTimerPassForTesting())
        #expect(await !f.adapter.syncLagTimerRunningForTesting)
        #expect(await f.adapter.hasLiveBackgroundSyncs)
        // The next session's firstSync commit starts tracking, and the timer starts again: a new
        // epoch, which ends the held sync through its `onDrain`, after part 3.
        try await f.join(2)
        #expect(await f.adapter.syncLagTimerRunningForTesting)
        let drains = await f.adapter.flowBehavior.holds.lagSyncDrainsCommitting
        #expect(drains == [false], "the held lag sync's onDrain ran inside the commit's part 3: \(drains)")
        held.open()
        await f.adapter.waitForBackgroundSyncsForTesting()
        await f.adapter.installHolds(nil)
    }

    @Test("the digest fault hook runs before the commit's check, not in part 3 (Review on #1246)")
    func digestFaultBeforePartThree() async throws {
        let f = await VerifierFixture.make(encoding: .messagepack)
        try await f.join(1)
        let seen = Seen()
        await f.adapter.setSyncOutputDigestFaultForTesting { _ in seen.add(FlowTripwire.isCommitting) }
        try await f.set(1, "e")
        await f.tick()
        #expect(!seen.all.isEmpty, "the hook never ran")
        #expect(!seen.all.contains(true), "the digest fault ran in part 3: \(seen.all)")
    }

    @Test("a log line emitted in part 3 stops the process, naming the log handler", .enabled(if: runsTraps))
    func logInPartThreeTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let f = await VerifierFixture.make(encoding: .messagepack)
            try await f.join(1)
            await f.adapter.setSyncCommitPart3ProbeForTesting(.log)
            try await f.set(1, "c")
            await f.tick()
        }
        let err = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(err.contains("the transport adapter's log handler"), "\(err)")
    }

    @Test("a keeper sync turn entered from part 3 stops the process, naming the entry", .enabled(if: runsTraps))
    func keeperEntryInPartThreeTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let f = await VerifierFixture.make(encoding: .messagepack)
            try await f.join(1)
            await f.adapter.setSyncCommitPart3ProbeForTesting(.keeperSyncTurn)
            try await f.set(1, "d")
            await f.tick()
        }
        let err = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(err.contains("LandKeeper.syncTurnNow entered after a flow step's final check"), "\(err)")
    }
}
#endif
