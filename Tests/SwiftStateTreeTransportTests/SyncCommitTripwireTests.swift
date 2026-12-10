// The sync commit's part 3 under the engine's D27 commit flag (#954 §4.8, #1239; #546 B2-3,
// B2-D9). The non-trapping cases run anywhere; the trapping ones are exit tests, run on Linux
// (the cloud): crash cases don't run on the development Mac. Debug builds only.

import Foundation
import Testing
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

@Suite("#546 B2-D9: the sync commit's part 3 runs under the engine's commit flag", .timeLimit(.minutes(1)))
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

    @Test("a log line part 3 produces is emitted after the commit, with the flag clear: the drop log's path runs without a trap")
    func deferredLogsDontTrap() async throws {
        // A full tick commits through part 3 with the wrapped logger at debug level: every line
        // part 3 produces goes through `logAfterCommit`, so none traps.
        let f = await VerifierFixture.make(encoding: .messagepack)
        try await f.join(1)
        try await f.set(1, "b")
        await f.tick()
        await f.tick()
        #expect(!FlowTripwire.isCommitting)
    }

    @Test("outside a turn the keeper binds a sync ticket: the keeper-entry case has one to enter with")
    func keeperBindsATicketOutsideATurn() async throws {
        let f = await VerifierFixture.make(encoding: .messagepack)
        try await f.join(1)
        #expect(await f.adapter.keeperSyncTurnTicket() != nil)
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
