// Tests/SwiftStateTreeTransportTests/SyncTablesByteIdentityTests.swift
//
// The broadcast diff on the typed sync tables (`TransportEnvConfig.useSyncTables`) replaces the
// snapshot extraction and tree diff of the broadcast fields, and nothing else: each recipient must
// get the same frames, byte for byte and in order, with the switch on and off, on every encoding,
// with dirty tracking on and off and with the one-pass extraction on and off.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

private func syncTablesConfig(
    tables: Bool, dirtyTracking: Bool, snapshotForSync: Bool, typedLeafValues: Bool = false, perPlayerTables: Bool = true
) -> TransportEnvConfig {
    var config = TransportEnvConfig(
        enableDirtyTracking: dirtyTracking,
        useSnapshotForSync: snapshotForSync,
        syncStrategy: .delta,
        profilingConfig: nil
    )
    config.useSyncTables = tables
    config.typedLeafValues = typedLeafValues
    config.perPlayerSyncTables = perPlayerTables
    return config
}

/// Every encoding with dirty tracking and the one-pass extraction each on and off, without the
/// schema's path hashes (string paths) and with them, the path index on and off. With path hashes
/// the typed diff's patches carry their split, which the opcode encoders take.
private let syncTablesCells: [String] = dirtyIdentityEncodings.flatMap { encoding in
    [true, false].flatMap { dirty in
        [true, false].flatMap { onePass in
            ["paths", "hashes", "index"].map { schema in "\(encoding.0)|\(dirty)|\(onePass)|\(schema)" }
        }
    }
}

extension DirtyIdentityRun {
    /// More of the key space than the shared script: negative `Int` keys in a node map and a
    /// value map, created, changed and removed.
    func runNegativeKeys() async throws {
        try await step(1, add: -5, addUnit: -3)
        await sync()
        try await step(3, hitUnit: -3, moveBoss: 1)
        try await step(1, add: -6)
        await sync()
        try await step(1, remove: -5, removeUnit: -3)
        await sync()
        // A player that left comes back (the shared script's `leave(2)`): its whole view again.
        try await join(2, suffix: "-new")
        try await step(2, suffix: "-new", move: 2, item: "again", hitUnit: 1)
        await sync()
        await leave(2, suffix: "-new")
        try await step(1, title: "after")
        await sync()
    }
}

@Suite("The broadcast diff on the typed tables sends the same frames", .timeLimit(.minutes(2)))
struct SyncTablesByteIdentityTests {
    @Test("The same script sends the same frames with the tables on and off, and with typed leaves on", arguments: syncTablesCells)
    func onAndOffSendIdenticalFrames(cell: String) async throws {
        let parts = cell.split(separator: "|").map(String.init)
        let encoding = try #require(dirtyIdentityEncodings.first { $0.0 == parts[0] }?.1)
        let dirtyTracking = parts[1] == "true", onePass = parts[2] == "true"
        let pathHashes = parts[3] == "paths" ? nil : try dirtyIdentityPathHashes()
        let wire = encoding.withPathIndex(parts[3] == "index")
        let on = await DirtyIdentityRun(
            envConfig: syncTablesConfig(tables: true, dirtyTracking: dirtyTracking, snapshotForSync: onePass),
            encoding: wire,
            pathHashes: pathHashes
        )
        let off = await DirtyIdentityRun(
            envConfig: syncTablesConfig(tables: false, dirtyTracking: dirtyTracking, snapshotForSync: onePass),
            encoding: wire,
            pathHashes: pathHashes
        )
        // The tables with leaf fields converted by their typed form (`TYPED_LEAF_VALUES`).
        let leaf = await DirtyIdentityRun(
            envConfig: syncTablesConfig(tables: true, dirtyTracking: dirtyTracking, snapshotForSync: onePass, typedLeafValues: true),
            encoding: wire,
            pathHashes: pathHashes
        )
        // The broadcast tables alone: per-player fields on today's per-player snapshot diff (#514).
        let broadcastOnly = await DirtyIdentityRun(
            envConfig: syncTablesConfig(tables: true, dirtyTracking: dirtyTracking, snapshotForSync: onePass, perPlayerTables: false),
            encoding: wire,
            pathHashes: pathHashes
        )
        #expect(await on.adapter.usesPerPlayerTablesForTesting())
        #expect(await leaf.adapter.usesPerPlayerTablesForTesting())
        #expect(await !broadcastOnly.adapter.usesPerPlayerTablesForTesting())
        #expect(await !off.adapter.usesPerPlayerTablesForTesting(), "\(cell): the per-player tables need the broadcast tables")
        #expect(await leaf.adapter.usesTypedLeafValuesForTesting())
        #expect(await !on.adapter.usesTypedLeafValuesForTesting())
        // Each arm runs what it says: row addressing turns the tables on whatever the env says,
        // so with it in effect the off arm would quietly run the tables too.
        #expect(await on.adapter.usesSyncTablesForTesting())
        #expect(!(await off.adapter.usesSyncTablesForTesting()), "\(cell): the off arm runs the snapshot diff")
        #expect(!on.adapter.rowAddressing && !off.adapter.rowAddressing && !leaf.adapter.rowAddressing)
        try await on.runScript()
        try await on.runNegativeKeys()
        try await off.runScript()
        try await off.runNegativeKeys()
        try await leaf.runScript()
        try await leaf.runNegativeKeys()
        try await broadcastOnly.runScript()
        try await broadcastOnly.runNegativeKeys()
        let onFrames = await on.transport.sent
        let offFrames = await off.transport.sent
        #expect(onFrames.count > 20, "the script sends frames")
        expectSameFrames(onFrames, offFrames, cell)
        expectSameFrames(await leaf.transport.sent, offFrames, "\(cell), typed leaves")
        expectSameFrames(await broadcastOnly.transport.sent, offFrames, "\(cell), broadcast tables alone")

        // Last-sent ends equal too: the tables, as a snapshot, against the broadcast cache.
        let tablesLastSent = await on.adapter.lastSentBroadcastSnapshotForTesting()
        let cache = await off.adapter.lastSentBroadcastSnapshotForTesting()
        #expect(tablesLastSent != nil, "the tables are seeded")
        #expect(tablesLastSent == cache, "\(cell): last-sent")
        // With the tables on, the engine's broadcast cache is never written.
        #expect(await on.adapter.syncEngineForTesting().cachedBroadcastSnapshotForTesting == nil)

        // Per-player last-sent ends equal per player: the per-player tables' committed boxes
        // against the engine's per-player cache, which the tables never write.
        for n in [1, 3, 4] {
            let player = PlayerID("p\(n)")
            let tables = await on.adapter.lastSentPerPlayerSnapshotForTesting(player)
            let cached = await off.adapter.lastSentPerPlayerSnapshotForTesting(player)
            #expect(tables != nil, "\(cell): \(player) is seeded")
            #expect(tables == cached, "\(cell): \(player) per-player last-sent")
            #expect(await on.adapter.syncEngineForTesting().cachedPerPlayerSnapshotForTesting(player) == nil)
        }
        // The per-player tables extract no per-player snapshot in a sync plan; today's path does.
        #expect(await on.adapter.perPlayerExtractionsForTesting == 0, "\(cell): no per-player extraction")
        #expect(await broadcastOnly.adapter.perPlayerExtractionsForTesting > 0)
        // A player that left has no per-player boxes.
        #expect(await on.adapter.lastSentPerPlayerSnapshotForTesting(PlayerID("p2")) == nil)
    }

    @Test("A config built with init takes USE_SYNC_TABLES (on by default), so a whole test run can be switched")
    func initTakesTheEnvironment() async throws {
        let config = TransportEnvConfig(
            enableDirtyTracking: true,
            useSnapshotForSync: true,
            syncStrategy: .delta,
            profilingConfig: nil
        )
        let expected = EnvHelpers.getEnvBool(key: "USE_SYNC_TABLES", defaultValue: true)
        #expect(config.useSyncTables == expected)
        // The adapter follows the config: its engine's broadcast cache stays empty on the tables.
        let run = await DirtyIdentityRun(envConfig: config, encoding: .messagepack)
        #expect(await run.adapter.usesSyncTablesForTesting() == expected)
        try await run.runScript()
        let cache = await run.adapter.syncEngineForTesting().cachedBroadcastSnapshotForTesting
        #expect((cache == nil) == expected)
        #expect(await run.adapter.lastSentBroadcastSnapshotForTesting() != nil)
    }

    @Test("A config built with init takes TYPED_LEAF_VALUES (on by default), which applies only where the tables do")
    func initTakesTypedLeafValues() async throws {
        let expected = EnvHelpers.getEnvBool(key: "TYPED_LEAF_VALUES", defaultValue: true)
        var config = syncTablesConfig(tables: false, dirtyTracking: true, snapshotForSync: true)
        config.typedLeafValues = expected
        #expect(TransportEnvConfig(
            enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta, profilingConfig: nil
        ).typedLeafValues == expected)
        // Tables off: the switch is ignored.
        let off = await DirtyIdentityRun(envConfig: config, encoding: .messagepack)
        #expect(await !off.adapter.usesTypedLeafValuesForTesting())
        // Tables on: the adapter follows the switch.
        config.useSyncTables = true
        let on = await DirtyIdentityRun(envConfig: config, encoding: .messagepack)
        #expect(await on.adapter.usesTypedLeafValuesForTesting() == expected)
    }

    /// `setDirtyTrackingEnabled(_:)` is the only way dirty tracking changes at run time: both
    /// diffs must send the same frames across the switch, off in busy steps and on again in quiet
    /// ones.
    @Test("Switching dirty tracking at run time sends the same frames with the tables on and off", arguments: dirtyIdentityEncodings.map(\.0))
    func runTimeDirtySwitch(encodingName: String) async throws {
        let encoding = try #require(dirtyIdentityEncodings.first { $0.0 == encodingName }?.1)
        let pathHashes = try dirtyIdentityPathHashes()
        var frames: [[(target: String, data: Data)]] = []
        for tables in [true, false] {
            var config = dirtyIdentityConfig(dirtyTracking: true)
            config.useSyncTables = tables
            let run = await DirtyIdentityRun(envConfig: config, encoding: encoding, pathHashes: pathHashes)
            try await run.runScript()
            await run.adapter.setDirtyTrackingEnabled(false)
            for round in 0..<12 {
                // The round, the title and every player's position.
                try await run.step(1, move: 1, title: "b\(round)")
                await run.sync()
            }
            #expect(await !run.adapter.dirtyTrackingEnabledForTesting())
            await run.adapter.setDirtyTrackingEnabled(true)
            for round in 0..<12 {
                // The round and the title.
                try await run.step(1, title: "q\(round)")
                await run.sync()
            }
            #expect(await run.adapter.usesSyncTablesForTesting() == tables)
            frames.append(await run.transport.sent)
        }
        expectSameFrames(frames[0], frames[1], "run-time dirty switch, \(encodingName)")
    }

    @Test("The dirty-tracking land's broadcast fields are typed")
    func kinds() {
        // Otherwise the cells would compare the snapshot diff with itself.
        let tables = SyncTableBroadcastDiff<DirtyIdentityState>()
        #expect(tables.kinds == [
            "round": .value, "title": .value, "monsters": .value, "positions": .value,
            "units": .nodeMap, "boss": .node,
        ])
        #expect(tables.fallbackReasons.isEmpty, "\(tables.fallbackReasons)")
        #expect(!tables.alwaysSorts)
    }

    @Test("The full-snapshot strategy keeps today's path")
    func fullSnapshotKeepsTheCache() async throws {
        var config = TransportEnvConfig(
            enableDirtyTracking: true,
            useSnapshotForSync: true,
            syncStrategy: .fullSnapshot,
            profilingConfig: nil
        )
        config.useSyncTables = true
        config.perPlayerSyncTables = true
        let run = await DirtyIdentityRun(envConfig: config, encoding: .messagepack)
        #expect(await !run.adapter.perPlayerSyncTablesInEffect(), "the per-player tables follow the broadcast tables")
        try await run.runScript()
        #expect(await run.adapter.syncEngineForTesting().cachedBroadcastSnapshotForTesting != nil)
        #expect(await run.adapter.syncEngineForTesting().cachedPerPlayerSnapshotForTesting(PlayerID("p1")) != nil)
    }

    @Test("A config built with init takes PER_PLAYER_SYNC_TABLES (on by default), which applies only where the broadcast tables do")
    func perPlayerSyncTablesFromEnvironment() async {
        // CI runs a whole matrix entry with PER_PLAYER_SYNC_TABLES=false: the default follows it.
        let expected = ProcessInfo.processInfo.environment[TransportEnvKeys.perPlayerSyncTables].map {
            EnvHelpers.getEnvBool(key: TransportEnvKeys.perPlayerSyncTables, defaultValue: true, environment: [TransportEnvKeys.perPlayerSyncTables: $0])
        } ?? true
        let config = TransportEnvConfig(enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta, profilingConfig: nil)
        #expect(config.perPlayerSyncTables == expected)
        #expect(config.perPlayerSyncTablesEnabled == expected)
        // An adapter built from that config with the broadcast tables on runs what it says.
        var on = config
        on.useSyncTables = true
        let defaultRun = await DirtyIdentityRun(envConfig: on, encoding: .messagepack)
        #expect(await defaultRun.adapter.perPlayerSyncTablesInEffect() == expected, "in effect as the environment says")
        #expect(await defaultRun.adapter.syncEngineForTesting().perPlayerCacheRetired == expected)
        var off = config
        off.useSyncTables = false
        off.perPlayerSyncTables = true
        let run = await DirtyIdentityRun(envConfig: off, encoding: .messagepack)
        #expect(await !run.adapter.perPlayerSyncTablesInEffect(), "without the broadcast tables it is ignored")
    }
}

/// Seeding follows today's broadcast cache: a diff that finds nothing seeded seeds the plan's
/// fields only and sends nothing, a late join in the same plan seeds every field over it, and a
/// field left out of a committed seed is set whole by its first diff.
@Suite("Seeding the typed tables")
struct SyncTablesSeedingTests {
    private func changedState() -> (seedState: DirtyIdentityState, later: DirtyIdentityState) {
        var state = DirtyIdentityState()
        state.round = 1
        state.monsters[5] = 50
        var later = state
        later.round = 2
        later.monsters[6] = 60
        return (state, later)
    }

    @Test("A dirty-only seed and a joiner's full seed in one plan: every field is seeded")
    func partialSeedThenJoinerInOnePlan() {
        let (state, later) = changedState()
        let tables = SyncTableBroadcastDiff<DirtyIdentityState>()
        var drops = ExtractionDrops()
        var staged = SyncTableStaged()
        // The plan's broadcast diff: only `round` is dirty.
        #expect(tables.planDiff(state, fields: ["round"], drops: &drops, into: &staged).isEmpty)
        #expect(staged.holdsBroadcastDiff)
        // Its joiner: the tables are still unseeded (nothing is committed), so it seeds all.
        #expect(tables.isSeeded == false)
        tables.stageSeed(state, fields: nil, drops: &drops, into: &staged)
        #expect(tables.lastSentSnapshot == nil, "nothing is written before the commit")
        tables.apply(staged)
        #expect(tables.isSeeded)
        #expect(tables.lastSentSnapshot(of: "monsters") == .object(["5": .int(50)]))

        let patches = tables.diff(later, fields: nil, drops: &drops).patches
        #expect(Set(patches.map(\.path)) == ["/round", "/monsters/6"], "an incremental diff, no whole set")
    }

    @Test("A committed dirty-only seed leaves the other fields to be set whole by their first diff")
    func committedPartialSeed() {
        let (state, later) = changedState()
        let tables = SyncTableBroadcastDiff<DirtyIdentityState>()
        var drops = ExtractionDrops()
        var staged = SyncTableStaged()
        #expect(tables.planDiff(state, fields: ["round"], drops: &drops, into: &staged).isEmpty)
        tables.apply(staged)
        #expect(tables.isSeeded, "a later late join doesn't seed again")
        #expect(tables.lastSentSnapshot(of: "round") == .int(1))
        #expect(tables.lastSentSnapshot(of: "monsters") == nil)

        var next = SyncTableStaged()
        let patches = tables.planDiff(later, fields: nil, drops: &drops, into: &next)
        #expect(patches.contains(StatePatch(path: "/round", operation: .set(.int(2)))))
        #expect(
            patches.contains(StatePatch(path: "/monsters", operation: .set(.object(["5": .int(50), "6": .int(60)])))),
            "the unseeded field is set whole"
        )
        #expect(!patches.contains { $0.path == "/monsters/6" })
    }

    @Test("A discarded plan leaves the tables unseeded")
    func discardedSeed() {
        let (state, _) = changedState()
        let tables = SyncTableBroadcastDiff<DirtyIdentityState>()
        var drops = ExtractionDrops()
        var staged = SyncTableStaged()
        _ = tables.planDiff(state, fields: nil, drops: &drops, into: &staged)
        #expect(!staged.isEmpty)
        // The plan failed: `staged` is dropped, not applied.
        #expect(tables.isSeeded == false)
        #expect(tables.lastSentSnapshot == nil)
    }
}
