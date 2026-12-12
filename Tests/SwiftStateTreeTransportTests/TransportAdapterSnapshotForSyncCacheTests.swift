// Tests/SwiftStateTreeTransportTests/TransportAdapterSnapshotForSyncCacheTests.swift
//
// Regression test for a broadcast-cache seeding bug on the snapshotForSync path
// (USE_SNAPSHOT_FOR_SYNC, on by default): when only a per-player field is dirty,
// `extractSyncSnapshots` extracts broadcast + per-player fields together against a single
// combined dirty-field mode, excluding untouched broadcast fields from the extracted
// snapshot. If the diff is then computed with a mismatched "no filtering" mode, the bug
// had two symptoms:
// 1. The *first* post-join sync (the one seeding the cache) spuriously emitted a
//    `.delete` patch for the untouched broadcast field ("tick"), because the diff engine
//    compared the incomplete extracted snapshot against a cache that still held "tick".
// 2. The broadcast cache then got seeded with that incomplete snapshot, so the *next*
//    (truly unchanged) sync reported the previously-excluded broadcast fields as newly
//    added again.
//
// The snapshotForSync path is production's default (USE_SNAPSHOT_FOR_SYNC unset). The test
// pins it explicitly: the harness passes its own env config, so nothing reads the environment.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
private struct SnapshotCacheTestState: StateNodeProtocol {
    @Sync(.broadcast) var tick: Int = 0
    @Sync(.perPlayerSlice()) var scores: [PlayerID: Int] = [:]
    init() {}
}

/// Records every send with its target so per-session streams can be reconstructed.
private actor CacheTestRecordingTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var sent: [(target: SwiftStateTreeTransport.EventTarget, data: Data)] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sent.append((target, message))
    }
    func messages(for sessionID: SessionID) -> [Data] {
        sent.compactMap { entry in
            if case .session(let id) = entry.target, id == sessionID { return entry.data }
            return nil
        }
    }
    func clear() { sent.removeAll() }
}

@Test("snapshotForSync path does not resend unchanged broadcast fields after a per-player-only dirty sync")
func testSnapshotForSyncDoesNotReplayUnchangedBroadcastFieldsAfterPerPlayerOnlyDirtySync() async throws {
    let definition = Land("snapshot-cache-test", using: SnapshotCacheTestState.self) {
        Rules {
            OnJoin { state, ctx in
                // Only mutates a per-player field; the broadcast field ("tick") stays untouched.
                state.scores[ctx.playerID] = 0
            }
        }
    }
    let transport = CacheTestRecordingTransport()
    // The harness's adapter-attached form (#1319): its join is the router's in-turn join (#1333).
    // The path under test is pinned on: the harness's pinned config turns it off.
    let pinned = AdapterTestHarness<SnapshotCacheTestState>.pinnedEnvConfig()
    var envConfig = TransportEnvConfig(
        enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta, profilingConfig: nil)
    envConfig.useSyncTables = pinned.useSyncTables
    envConfig.typedLeafValues = pinned.typedLeafValues
    let harness = try await AdapterTestHarness(
        definition, initialState: SnapshotCacheTestState(), transport: transport,
        landID: "snapshot-cache-test", transportEnvConfig: envConfig)
    let adapter = harness.adapter

    let session = SessionID("s1")
    let client = ClientID("c1")
    let player = PlayerID("p1")
    let joined = try #require(try await harness.join(player.rawValue, session: session.rawValue, client: client.rawValue))
    #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
    try await Task.sleep(for: .milliseconds(100))
    // Drop the initial join snapshot (which legitimately includes "tick") so the next decode
    // reflects only what the first *regular* sync below actually sent.
    await transport.clear()

    // First regular sync after join: only "scores" (per-player) is dirty. This is where the
    // broadcast cache used to get seeded with an incomplete snapshot (missing "tick"), and
    // where the diff engine used to spuriously emit a `.delete /tick` patch for the
    // untouched broadcast field. Decode what was actually sent and check neither symptom.
    await adapter.syncNow()
    await adapter.waitForOutboundIdleForTesting()
    try await Task.sleep(for: .milliseconds(100))

    let decoder = JSONStateUpdateDecoder()
    let firstSyncUpdates = (await transport.messages(for: session)).compactMap { try? decoder.decode(data: $0).update }
    let firstSyncPatches: [StatePatch] = firstSyncUpdates.flatMap { update -> [StatePatch] in
        switch update {
        case .noChange: return []
        case .firstSync(let patches), .diff(let patches): return patches
        }
    }
    #expect(
        !firstSyncPatches.contains { $0.path == "/tick" },
        "untouched broadcast field must not be patched on a per-player-only dirty sync; got \(firstSyncPatches)"
    )

    await transport.clear()

    // Second sync: nothing changed at all.
    await adapter.syncNow()
    await adapter.waitForOutboundIdleForTesting()
    try await Task.sleep(for: .milliseconds(100))

    let updates = (await transport.messages(for: session)).compactMap { try? decoder.decode(data: $0).update }
    #expect(updates.isEmpty, "unchanged sync must not resend previously-excluded broadcast fields; got \(updates)")
    try await harness.land.finish()
}
