// Tests/SwiftStateTreeTransportTests/PortlessInitializeRecordTests.swift
//
// #546 L2d-2: a live keeper whose OnInitialize runs before its transport is attached (a hosted
// land initialized before `LandManager`'s `.wiring`, which is every land without an init
// resolver). The records in Fixtures/ReplayCompatibility/portless-initialize-*.reeval.sstr were
// made by the build before L2d-2 from `PortlessInitializeScenario`; they must keep replaying, and
// the same scenario recorded now must decode the same, frame by frame (a portless keeper records
// no sync stream, so its turn-path initialize adds no marker).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// The tickless verifier land with an OnInitialize that emits an event (`makeTicklessVerifierLand`
/// has none).
func makeTicklessInitVerifierLand() -> LandDefinition<VerifierState> {
    Land("sync-output-verifier-tickless-init-test", using: VerifierState.self) {
        ServerEvents { Register(SyncStreamTestEvent.self) }
        Rules {
            HandleAction(VerifierSetAction.self) { state, action, ctx in
                state.scores[ctx.playerID] = action.value
                ctx.requestSyncNow()
                return SyncStreamSetResponse(ok: true)
            }
        }
        Lifetime {
            OnInitialize { state, ctx in
                ctx.emitEvent(SyncStreamTestEvent(message: "init"), to: .all)
            }
        }
    }
}

enum PortlessInitializeScenario {
    static func name(tick: Bool) -> String {
        tick ? "portless-initialize-tick" : "portless-initialize-tickless"
    }

    static func definition(tick: Bool) -> LandDefinition<VerifierState> {
        tick ? makeVerifierLand() : makeTicklessInitVerifierLand()
    }

    /// OnInitialize with no transport, then the attach, a join, an action and a sync (two ticks on
    /// the tick land). Every step is the test's, so two runs of one build record the same.
    static func run(tick: Bool) async throws -> VerifierFixture {
        let f = await VerifierFixture.make(encoding: .messagepack, initializeFirst: true, definition: definition(tick: tick))
        try await f.join(1)
        try await f.set(1, "a", 3)
        if tick {
            await f.tick(2)
        } else {
            await f.adapter.syncNow()
            await f.adapter.waitForOutboundIdleForTesting()
        }
        return f
    }

    static func record(tick: Bool, to path: String) async throws {
        let f = try await run(tick: tick)
        try await f.saveRecord(to: path)
    }

    /// The record's frames as canonical JSON, one string per frame, each payload as its tree: the
    /// record before L2d-2 holds trees, and one made now holds bytes (#700 K1a).
    static func decodedFrames(atPath path: String) throws -> [String] {
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("portless-initialize-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: copy) }
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        try ReevaluationRecordFile.convertToJSONViewForTesting(atPath: copy)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(FramesOnly.self, from: Data(contentsOf: URL(fileURLWithPath: copy)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try file.tickFrames.map {
            String(decoding: try RecordedPayloadTree.treeForm(frameJSON: encoder.encode($0)), as: UTF8.self)
        }
    }

    private struct FramesOnly: Codable {
        var tickFrames: [ReevaluationTickFrame]
    }
}

@Suite("Portless initialize: records across #546 L2d-2", .timeLimit(.minutes(2)), .resolverDeadlinesOff, .drainsFixtureKeepers)
struct PortlessInitializeRecordTests {
    /// One top-level member of a frame's tree form, re-encoded with sorted keys.
    static func member(_ key: String, of frame: String) throws -> String {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        let value = try #require(object[key], "no \(key) in the frame")
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self)
    }

    /// A frame re-encoded with sorted keys.
    static func canonical(_ frame: String) throws -> String {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// `frame` without its stream's first entry (the in-turn join's flip output, #1333), every
    /// later entry's stream index (and each output's index among the outputs) one lower,
    /// re-encoded with sorted keys.
    static func removingFirstStreamEntry(of frame: String) throws -> String {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        func shifted(_ key: String) -> [[String: Any]] {
            (object[key] as? [[String: Any]] ?? []).compactMap { entry in
                guard let index = entry["streamIndex"] as? Int, index > 0 else { return nil }
                var entry = entry
                entry["streamIndex"] = index - 1
                // An output also carries its position among the frame's outputs.
                if let position = entry["index"] as? Int { entry["index"] = position - 1 }
                return entry
            }
        }
        object["syncOutputs"] = shifted("syncOutputs")
        object["syncMarkers"] = shifted("syncMarkers")
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// A frame's sync stream in stream order: each output's turn kind and each marker's kind,
    /// with its stream index.
    static func streamShape(of frame: String) throws -> [String] {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        let outputs = (object["syncOutputs"] as? [[String: Any]] ?? []).map { ($0["streamIndex"] as? Int ?? -1, $0["turnKind"] as? String ?? "?") }
        let markers = (object["syncMarkers"] as? [[String: Any]] ?? []).map { ($0["streamIndex"] as? Int ?? -1, $0["kind"] as? String ?? "?") }
        return (outputs + markers).sorted { $0.0 < $1.0 }.map { "\($0.1)#\($0.0)" }
    }

    /// Every state hash the record holds is reproduced. A tickless land records none per tick (its
    /// replay still hashes tick 0); the tick land records one per tick.
    static func expectRecordedHashesReproduced(_ result: ReevaluationEngine.RunResult, tick: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        if tick { #expect(!result.recordedStateHashes.isEmpty, sourceLocation: sourceLocation) }
        for (tickId, hash) in result.recordedStateHashes {
            #expect(result.tickHashes[tickId] == hash, "state hash of tick \(tickId)", sourceLocation: sourceLocation)
        }
    }

    /// Writes the scenario's records to `PORTLESS_INITIALIZE_RECORD_DIR` (how the fixtures were made).
    @Test(
        "Writes the portless-initialize records",
        .enabled(if: ProcessInfo.processInfo.environment["PORTLESS_INITIALIZE_RECORD_DIR"] != nil),
        arguments: [false, true]
    )
    func writeRecords(tick: Bool) async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["PORTLESS_INITIALIZE_RECORD_DIR"])
        let path = URL(fileURLWithPath: directory)
            .appendingPathComponent("\(PortlessInitializeScenario.name(tick: tick)).reeval.sstr").path
        try await PortlessInitializeScenario.record(tick: tick, to: path)
    }

    @Test("The record made before L2d-2 replays: every hash reproduced, sync outputs and initialize verified", arguments: [false, true])
    func baseRecordReplays(tick: Bool) async throws {
        let path = ReplayCompatibilityRecordTests.path(PortlessInitializeScenario.name(tick: tick))
        let result = try await ReplayCompatibilityRecordTests.replayUpgraded(path, definition: PortlessInitializeScenario.definition(tick: tick))
        Self.expectRecordedHashesReproduced(result, tick: tick)
        #expect(result.syncOutput.verdict == .passed, "\(result.syncOutput.summary)")
        #expect(result.initialize == .passed)
    }

    @Test("The scenario recorded now replays: every hash reproduced, sync outputs and initialize verified", arguments: [false, true])
    func newRecordReplays(tick: Bool) async throws {
        let f = try await PortlessInitializeScenario.run(tick: tick)
        let result = try await f.replay()
        Self.expectRecordedHashesReproduced(result, tick: tick)
        #expect(result.syncOutput.verdict == .passed, "\(result.syncOutput.summary)")
        #expect(result.initialize == .passed)
    }

    // On a tick land the join commits at a tick of its own (#954 5c): the base's join seeded
    // before tick 0 (observedTickId -1) and its action ran in tick 0, while now the join seeds
    // at tick 0 and the action runs later. So tick 0's frame differs, and every frame after
    // it, by design. The tick case checks what this suite is about, the portless initialize:
    // tick 0's frame records the same initialize and the same lifecycle events as the base.
    // The base stays as it is: the fixtures are never regenerated (their README), and
    // `baseRecordReplays` keeps replaying it; `newRecordReplays` covers the record made now.
    @Test("The scenario recorded now decodes as the record made before L2d-2: whole on a tickless land; on a tick land, tick 0 records the same initialize", .joinBudgetOff, arguments: [false, true])
    func decodedAsBase(tick: Bool) async throws {
        let base = try PortlessInitializeScenario.decodedFrames(
            atPath: ReplayCompatibilityRecordTests.path(PortlessInitializeScenario.name(tick: tick))
        )
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("portless-initialize-now-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await PortlessInitializeScenario.record(tick: tick, to: path)
        let now = try PortlessInitializeScenario.decodedFrames(atPath: path)
        guard tick else {
            // The in-turn join's flip records an output before its seed (#1333; replay reproduces
            // it, `newRecordReplays`), so the sync stream gains that entry and its indices move.
            // Since #546 B3-3d 1c-2b the join flips in its OnJoin turn's own pass, so the entry is
            // that turn's (`tick`), not a sync-only turn's. Every other member is the base's.
            // Whole frames, once the flip's output is taken out of the record made now.
            #expect(now.count == base.count)
            let first = try #require(now.first)
            #expect(try Self.streamShape(of: first) == ["tick#0", "seed#1", "tick#2", "syncOnly#3"])
            #expect(try Self.streamShape(of: try #require(base.first)) == ["seed#0", "tick#1", "syncOnly#2"])
            for (index, pair) in zip(now, base).enumerated() {
                let normalized = index == 0 ? try Self.removingFirstStreamEntry(of: pair.0) : try Self.canonical(pair.0)
                #expect(normalized == (try Self.canonical(pair.1)), "frame \(index)")
            }
            return
        }
        let nowFirst = try #require(now.first), baseFirst = try #require(base.first)
        for key in ["initialize", "lifecycleEvents"] {
            #expect(try Self.member(key, of: nowFirst) == Self.member(key, of: baseFirst), "tick 0's \(key) differs from the base")
        }
        #expect(nowFirst != baseFirst, "tick 0's frame now matches the base: the join no longer commits at its own tick, so the tick case should compare every frame again")
    }
}
