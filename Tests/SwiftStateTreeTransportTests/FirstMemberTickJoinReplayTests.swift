// Tests/SwiftStateTreeTransportTests/FirstMemberTickJoinReplayTests.swift
//
// #954 5c (F1): on a tick land a join commits at the land's next tick, and a router join's
// session is admitted inside that tick turn's input phase. When it is the land's first member,
// the tick's own sync phase runs before the session's flip, in the same turn. This pins that a
// recording of that turn replays to the same sync output, field by field, including broadcast
// fields dirty tracking doesn't see (the verifier land's `box` and `fragile`).

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@Suite("The first member's join committed at a tick replays to its sync output (#954 5c)", .timeLimit(.minutes(1)), .drainsFixtureKeepers)
struct FirstMemberTickJoinReplayTests {
    @Test("A router join of the land's first member, committed in a tick turn, replays equal", arguments: [InTurnEncoding.opcodeJsonArray, .messagepack])
    func firstMemberJoinAtATickReplaysEqual(encoding: InTurnEncoding) async throws {
        let f = await VerifierFixture.makeThroughRouter(encoding: encoding, rowAddressing: false)
        // The join completes at tick 0, the turn that admits its session and then flips it.
        try await f.join(1)
        await f.tick()
        let result = try await f.replay()
        #expect(result.syncOutput.verdict == .passed, "\(encoding): \(result.syncOutput.summary)")
        #expect(result.tickHashes == result.recordedStateHashes, "\(encoding): state hashes")
    }

    /// The sync paths a broadcast baseline is seeded on: the typed tables (with and without the
    /// one-pass extraction) and the snapshot cache (with and without it).
    static let seedPaths: [(syncTables: Bool, snapshotForSync: Bool)] = [(true, false), (true, true), (false, false), (false, true)]

    @Test("The tick plan that admits the first member, which nobody receives, seeds the broadcast baseline with every field", arguments: seedPaths)
    func recipientlessPlanSeedsEveryField(path: (syncTables: Bool, snapshotForSync: Bool)) async throws {
        let f = await VerifierFixture.makeThroughRouter(
            encoding: .opcodeJsonArray, rowAddressing: false, syncTables: path.syncTables, snapshotForSync: path.snapshotForSync
        )
        #expect(await f.adapter.usesSyncTablesForTesting() == path.syncTables)
        // Held after the tick turn that admits p1 and before the sync-only turn that flips it:
        // the tick's plan, the land's first, had no recipient and dirtied only `ticks` and
        // `board`.
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await gate.arrive() })
        let join = Task { try await f.join(1) }
        #expect(await withinHangBound { await gate.waitForArrivals(1) }, "\(path): the join never reached its sync request")
        if KeeperJoinPath.current == .flow {
            try await expectBaselineIsTheShadows(f, path: path)
        } else {
            // On the drive path the admission isn't in a tick turn: no plan ran before the flip's.
            #expect(await f.adapter.lastSentBroadcastSnapshotForTesting() == nil, "\(path)")
        }
        gate.open()
        try await join.value
        // The flip then sends nothing the baseline already holds.
        await f.tick()
        let result = try await f.replay()
        #expect(result.syncOutput.verdict == .passed, "\(path): \(result.syncOutput.summary)")
    }

    /// Live's broadcast baseline after the land's first plan equals the replay shadow's, which
    /// extracts every field (`SyncOutputShadow.output`): the first output's hash is `[]` either
    /// way, so a partial seed only shows at a later output.
    private func expectBaselineIsTheShadows(_ f: VerifierFixture, path: (syncTables: Bool, snapshotForSync: Bool)) async throws {
        let live = try #require(await f.adapter.lastSentBroadcastSnapshotForTesting(), "\(path): the plan seeded no baseline")
        let shadow = try await f.keeper.currentState().broadcastSnapshot(dirtyFields: nil)
        #expect(live.values == shadow.values, "\(path): live \(live.values.keys.sorted()) vs shadow \(shadow.values.keys.sorted())")
    }
}
