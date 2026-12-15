// Tests/SwiftStateTreeTransportTests/SyncDeferredLeaveSyncTests.swift
//
// #1163: `SyncTablesByteIdentityTests` sent 119 frames in one arm and 117 in another, about 1
// run in 60 on macOS. A tickless leave turn runs its own broadcast-only sync phase; the script's
// `leave` didn't wait for that phase's frames to leave the writer, so the next `sync()` could be
// deferred by back-pressure. Its writer-drain retry then ran after the late joiner's OnJoin and
// sent that change in a frame of its own: one frame more to s1 and s3, and s4's frame 2 without
// it. `DirtyIdentityRun.leave` now waits for the writer, and `sync()` fails on a deferral.
//
// This test forces that deferral with the adapter's back-pressure override (deterministic, no
// timing). On the not-in-turn join the frames came out as in the failing runs. The late join is
// now the in-turn join, its flip held after OnJoin (#1333): the deferral still happens, and no
// recipient's frames change.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// The back-pressure override's switch (`setWriterBackPressureOverrideForTesting`).
private final class LeaveSyncPressure: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    var isOn: Bool { lock.withLock { on } }
}

private extension DirtyIdentityRun {
    /// `runScript`, with the sync after `leave(2)` deferred when `deferLeaveSync`: the override
    /// holds its writer-drain retry until p4's in-turn admission has applied OnJoin, and p4's
    /// flip (its JoinResponse and firstSync) is held until the retry ran (#1333: the late join
    /// was split open on the not-in-turn path).
    func runScriptDeferringLeaveSync(_ deferLeaveSync: Bool) async throws {
        for n in 1...3 { try await join(n) }
        await sync()
        for round in 1...4 {
            try await step(1, add: round, title: "r\(round)", addUnit: round)
            try await step(2, move: round, item: "item\(round)")
            if round > 1 { try await step(3, hitUnit: round - 1, moveBoss: round) }
            await sync()
        }
        await sync()
        try await step(2, secretOnly: true)
        await sync()
        try await step(3, remove: 2, move: -1, removeUnit: 2, hitUnit: 3)
        await sync()
        try await step(1, clearInventory: true)
        await sync()
        try await step(1, item: "back")
        await sync()
        await leave(2)
        guard deferLeaveSync else {
            await sync()
            try await join(4)
            try await step(4, add: 42, item: "late")
            await sync()
            return
        }
        let pressure = LeaveSyncPressure()
        pressure.set(true)
        await adapter.setWriterBackPressureOverrideForTesting { pressure.isOn }
        #expect(await adapter.syncNowReportingOutcome() == .deferredBackPressure, "the sync after the leave was deferred")
        await adapter.waitForOutboundIdleForTesting()
        // `join(4)` split open: the admission applies OnJoin, its flip held; the retry runs
        // after OnJoin and before p4's firstSync.
        let session = SessionID("s4"), client = ClientID("c4"), player = PlayerID("p4")
        await adapter.onConnect(sessionID: session, clientID: client)
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = try await adapter.admitJoin( // keeper-entry: allow the run's own adapter; the in-turn admission, its flip held
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev-mock-p4", metadata: [:], isVerified: false),
            clientID: client, sessionID: session, authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "dirty-identity")
        )
        guard let admitted, admitted.completedInTurn else {
            Issue.record("p4's in-turn admission was refused or took the not-in-turn path")
            return
        }
        pressure.set(false)
        #expect(await adapter.waitForSyncQuiescenceForTesting(), "the writer-drain retry did not run")
        await adapter.setWriterBackPressureOverrideForTesting(nil)
        await adapter.setJoinFlipHeldForTesting(false)
        #expect(await withinHangBound { try? await adapter.awaitJoined(sessionID: session) }, "p4's flip never came")
        await adapter.waitForOutboundIdleForTesting()
        await keeper.waitForInFlightWorkForTesting()
        try await step(4, add: 42, item: "late")
        await sync()
    }
}

/// Frames per recipient, in order.
private func framesByTarget(_ frames: [(target: String, data: Data)]) -> [String: [Data]] {
    Dictionary(grouping: frames, by: \.target).mapValues { $0.map(\.data) }
}

/// The arms and cells the flake was seen in, the tables off among them.
private let deferredLeaveCells: [String] = [
    "tables|json|true|false|hashes",
    "broadcastOnly|messagepack|true|false|paths",
    "off|jsonOpcode|false|false|hashes",
]

@Suite("A deferred sync after a leave, across an in-turn late join (#1163, #1333)", .joinBudgetOff, .timeLimit(.minutes(2)))
struct SyncDeferredLeaveSyncTests {
    @Test("The retry after an in-turn late join's OnJoin, before its flip: one deferral, and every recipient gets the same frames", arguments: deferredLeaveCells)
    func deferredLeaveSyncSplitsTheLateJoin(cell: String) async throws {
        let parts = cell.split(separator: "|").map(String.init)
        let encoding = try #require(dirtyIdentityEncodings.first { $0.0 == parts[1] }?.1)
        let pathHashes = parts[4] == "paths" ? nil : try dirtyIdentityPathHashes()
        var config = TransportEnvConfig(
            enableDirtyTracking: parts[2] == "true", useSnapshotForSync: parts[3] == "true",
            syncStrategy: .delta, profilingConfig: nil
        )
        config.useSyncTables = parts[0] != "off"
        config.perPlayerSyncTables = parts[0] == "tables"
        config.typedLeafValues = false
        let wire = encoding.withPathIndex(parts[4] == "index")
        let plain = await DirtyIdentityRun(envConfig: config, encoding: wire, pathHashes: pathHashes)
        let deferred = await DirtyIdentityRun(envConfig: config, encoding: wire, pathHashes: pathHashes)
        try await plain.runScriptDeferringLeaveSync(false)
        try await deferred.runScriptDeferringLeaveSync(true)

        let base = framesByTarget(await plain.transport.sent), mine = framesByTarget(await deferred.transport.sent)
        // In turn, the deferral moves no change into a frame of its own: the retry runs after
        // OnJoin(p4) and before p4's flip, and every recipient gets the plain arm's frames, byte
        // for byte. On the not-in-turn join (this row before #1333) the retry split the late
        // join: s1 and s3 got one frame more, and s4's first update lacked the retry's change.
        #expect(Set(mine.keys) == Set(base.keys), "\(cell): the same recipients")
        for (target, frames) in base {
            #expect(mine[target] == frames, "\(cell): \(target)'s frames differ: \(mine[target]?.count ?? 0) vs \(frames.count)")
        }

        // The deferral happened, as in the failing runs: one phase deferred by the writer's
        // backlog and entered once more by its retry, the same commits and the same requested
        // syncs.
        let plainAdapter = plain.adapter, deferredAdapter = deferred.adapter
        #expect(await deferred.keeper.inTurnDeferredTurns == plain.keeper.inTurnDeferredTurns + 1)
        #expect(await deferredAdapter.syncSkipCounts().outboundBacklog == plainAdapter.syncSkipCounts().outboundBacklog + 1)
        let deferredPhases = await deferredAdapter.syncPhasesEnteredForTesting, plainPhases = await plainAdapter.syncPhasesEnteredForTesting
        let deferredJoinSyncs = await deferred.keeper.joinSyncTurnsForTesting, plainJoinSyncs = await plain.keeper.joinSyncTurnsForTesting
        // Two more: the retry, and the sync turn the flip hold's release asks for. Since #546
        // B3-3d 1c-2b the plain arm's p4 flips in its admission's own phase; the deferred arm's
        // held p4 flips in that released turn (before, both arms flipped p4 in a sync turn).
        #expect(deferredPhases == plainPhases + 2, "\(cell): phases entered \(deferredPhases) vs \(plainPhases); join sync turns \(deferredJoinSyncs) vs \(plainJoinSyncs)")
        #expect(await deferredAdapter.syncPhaseCommitsForTesting == plainAdapter.syncPhaseCommitsForTesting)
        #expect(await deferred.keeper.requestedSyncTurnsForTesting == plain.keeper.requestedSyncTurnsForTesting)
    }
}
