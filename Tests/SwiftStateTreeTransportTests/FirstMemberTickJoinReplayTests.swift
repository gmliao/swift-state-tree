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

@Suite("The first member's join committed at a tick replays to its sync output (#954 5c)", .timeLimit(.minutes(2)), .drainsFixtureKeepers)
struct FirstMemberTickJoinReplayTests {
    /// Also r32c (§R16.2.4, #1328's acceptance 3): since #546 B3-3d 1c-2b the join flips in its
    /// commit tick's own pass, the tick's output first and the joiner's seed after it, with no
    /// sync-only output, and that recording replays passed.
    @Test("A router join of the land's first member, committed in a tick turn, replays equal", arguments: [InTurnEncoding.opcodeJsonArray, .messagepack])
    func firstMemberJoinAtATickReplaysEqual(encoding: InTurnEncoding) async throws {
        let f = await VerifierFixture.makeThroughRouter(encoding: encoding, rowAddressing: false)
        // The join completes at tick 0, the turn that admits its session and then flips it.
        try await f.join(1)
        await f.tick()
        let stream = try await f.stream()
        let head = stream.prefix(2).map { entry -> String in
            switch entry {
            case .output(let output): return output.turnKind.rawValue
            case .marker(let marker): return marker.kind.rawValue
            }
        }
        #expect(head == ["tick", "seed"], "\(encoding): the commit tick's output, then the joiner's seed")
        let result = try await f.replay()
        #expect(result.syncOutput.verdict == .passed, "\(encoding): \(result.syncOutput.summary)")
        #expect(result.tickHashes == result.recordedStateHashes, "\(encoding): state hashes")
    }

    /// The sync paths a broadcast baseline is seeded on: the typed tables (with and without the
    /// one-pass extraction) and the snapshot cache (with and without it).
    static let seedPaths: [(syncTables: Bool, snapshotForSync: Bool)] = [(true, false), (true, true), (false, false), (false, true)]

    @Test("The tick plan that admits the first member, which nobody receives, seeds the broadcast baseline with every field", .joinBudgetOff, arguments: seedPaths)
    func recipientlessPlanSeedsEveryField(path: (syncTables: Bool, snapshotForSync: Bool)) async throws {
        let f = await VerifierFixture.makeThroughRouter(
            encoding: .opcodeJsonArray, rowAddressing: false, syncTables: path.syncTables, snapshotForSync: path.snapshotForSync
        )
        #expect(await f.adapter.usesSyncTablesForTesting() == path.syncTables)
        // Held after the tick turn that admits p1 and before the sync-only turn that flips it:
        // the tick's plan, the land's first, had no recipient and dirtied only `ticks` and
        // `board`.
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers p1, which would then
        // flip in that tick's own plan; held, the plan has no recipient, as this row needs.
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.setJoinFlipHeldForTesting(true)
        await f.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await gate.arrive() })
        let join = Task { try await f.join(1) }
        #expect(await withinHangBound { await gate.waitForArrivals(1) }, "\(path): the join never reached its sync request")
        try await expectBaselineIsTheShadows(f, path: path)
        await f.adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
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
