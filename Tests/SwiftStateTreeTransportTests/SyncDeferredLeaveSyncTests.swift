// Tests/SwiftStateTreeTransportTests/SyncDeferredLeaveSyncTests.swift
//
// #1163: `SyncTablesByteIdentityTests` sent 119 frames in one arm and 117 in another, about 1
// run in 60 on macOS. A tickless leave turn runs its own broadcast-only sync phase; the script's
// `leave` didn't wait for that phase's frames to leave the writer, so the next `sync()` could be
// deferred by back-pressure. Its writer-drain retry then ran after the late joiner's OnJoin and
// sent that change in a frame of its own: one frame more to s1 and s3, and s4's frame 2 without
// it. `DirtyIdentityRun.leave` now waits for the writer, and `sync()` fails on a deferral.
//
// This test forces that path with the adapter's back-pressure override (deterministic, no
// timing): the frames and the sync counters come out as in the failing runs.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// The back-pressure override's switch (`setWriterBackPressureOverrideForTesting`).
private final class LeaveSyncPressure: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    var isOn: Bool { lock.withLock { on } }
}

private extension DirtyIdentityRun {
    /// `runScript`, with the sync after `leave(2)` deferred when `deferLeaveSync`: the override
    /// holds its writer-drain retry until the keeper's join of p4 has applied OnJoin.
    func runScriptDeferringLeaveSync(_ deferLeaveSync: Bool) async throws {
        // Legacy path, removed with it in PR C (#1333): the late join below is split open on it.
        for n in 1...3 { try await joinNotInTurn(n) }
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
            try await joinNotInTurn(4)  // the deferred arm's split-open join, whole
            try await step(4, add: 42, item: "late")
            await sync()
            return
        }
        let pressure = LeaveSyncPressure()
        pressure.set(true)
        await adapter.setWriterBackPressureOverrideForTesting { pressure.isOn }
        #expect(await adapter.syncNowReportingOutcome() == .deferredBackPressure, "the sync after the leave was deferred")
        await adapter.waitForOutboundIdleForTesting()
        // `join(4)` split open (`simulateRouterJoin`'s steps): the retry runs after OnJoin.
        let session = SessionID("s4"), client = ClientID("c4"), player = PlayerID("p4")
        await adapter.onConnect(sessionID: session, clientID: client)
        let decision = try await keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev-mock-p4", metadata: [:], isVerified: false),
            clientID: client,
            sessionID: session,
            services: LandServices()
        )
        // The join joins as the player it requested (#1309).
        let joined = player
        guard decision == .allow else {
            Issue.record("join of p4 denied")
            return
        }
        pressure.set(false)
        #expect(await adapter.waitForSyncQuiescenceForTesting(), "the writer-drain retry did not run")
        await adapter.setWriterBackPressureOverrideForTesting(nil)
        await adapter.registerSession(sessionID: session, clientID: client, playerID: joined, authInfo: nil)
        _ = await adapter.allocatePlayerSlot(accountKey: joined.rawValue, for: joined)
        await adapter.syncStateForNewPlayer(playerID: joined, sessionID: session)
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

@Suite("A deferred sync after a leave moves a change into the retry's frame (#1163)", .timeLimit(.minutes(1)))
struct SyncDeferredLeaveSyncTests {
    @Test("The retry after the late join's OnJoin: s1 and s3 one frame more, s4's first update differs, one deferral", arguments: deferredLeaveCells)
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
        // One more frame to each member that saw the leave, the retry's with OnJoin(p4) alone.
        for target in ["session(s1)", "session(s3)"] {
            #expect(mine[target]?.count == (base[target]?.count ?? 0) + 1, "\(cell): \(target) one frame more")
        }
        // The late joiner gets as many frames; its first state update after its firstSync lacks
        // the change the retry sent. Frame 2 behind step(4)'s event frame; frame 1 with
        // MessagePack, which merges that event into the state frame.
        let s4 = mine["session(s4)"] ?? [], baseS4 = base["session(s4)"] ?? []
        #expect(s4.count == baseS4.count, "\(cell): s4 as many frames")
        let firstDiff = zip(s4, baseS4).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        let update = parts[1] == "messagepack" ? 1 : 2
        #expect(firstDiff == update, "\(cell): s4 frame \(update) differs (first difference at \(firstDiff.map(String.init) ?? "none") of \(s4.count))")

        // The counters as in the failing runs: one phase deferred by the writer's backlog and
        // entered once more by its retry, the same commits and the same requested syncs.
        let plainAdapter = plain.adapter, deferredAdapter = deferred.adapter
        #expect(await deferred.keeper.inTurnDeferredTurns == plain.keeper.inTurnDeferredTurns + 1)
        #expect(await deferredAdapter.syncSkipCounts().outboundBacklog == plainAdapter.syncSkipCounts().outboundBacklog + 1)
        #expect(await deferredAdapter.syncPhasesEnteredForTesting == plainAdapter.syncPhasesEnteredForTesting + 1)
        #expect(await deferredAdapter.syncPhaseCommitsForTesting == plainAdapter.syncPhaseCommitsForTesting)
        #expect(await deferred.keeper.requestedSyncTurnsForTesting == plain.keeper.requestedSyncTurnsForTesting)
    }
}
