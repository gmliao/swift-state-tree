// Tests/SwiftStateTreeTests/ReevaluationExportNonFiniteTests.swift
//
// The re-evaluation JSONL export holds a NaN or an infinity in a server event as a token,
// instead of the encoder's error ending the replay (#1511). A state holding one doesn't reach the
// exporter: its hash fails first and the tick's snapshot is empty.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting

@StateNodeBuilder
struct ExportRatioState: StateNodeProtocol {
    @Sync(.broadcast)
    var ratio: Double = 0

    init() {}
}

@Payload
struct ExportRatioEvent: ServerEventPayload {
    let value: Double
}

private func makeExportRatioLand(_ value: Double) -> LandDefinition<ExportRatioState> {
    Land("export-ratio", using: ExportRatioState.self) {
        ServerEvents { Register(ExportRatioEvent.self) }
        Lifetime {
            Tick(every: .milliseconds(50)) { (state: inout ExportRatioState, ctx: LandContext) in
                // The tick's event reaches the export; a state holding the value doesn't (its hash
                // and snapshot fail first, so the tick's snapshot is empty).
                state.ratio = value
                ctx.emitEvent(ExportRatioEvent(value: value), to: .all)
            }
        }
    }
}

/// A live run of the land under the harness with recording on, saved as a record (not its JSON
/// view, which can't hold a non-finite value, #714): p1 joins, two more ticks.
private func recordExportRatioRun(_ definition: LandDefinition<ExportRatioState>) async throws -> String {
    let landID = "export-ratio:\(UUID().uuidString)"
    let land = try await KeeperTestHarness(definition, initialState: ExportRatioState(), landID: landID, recording: true, hangBound: testHangBound)
    try await land.join("p1", client: "a")
    try await land.advance(ticks: 2)
    let keeper = land.keeper
    let recorder = try #require(await keeper.getReevaluationRecorder())
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: landID, landType: definition.id, createdAt: Date(timeIntervalSince1970: 1_800_000_000), metadata: [:],
        landDefinitionID: definition.id, rngSeed: await keeper.getRngSeed()))
    await keeper.waitForRecorderSubmissionsForTesting()
    let path = ReplayTestTempFiles.path("export-ratio", "sstr")
    try await recorder.save(to: path)
    try await land.finish()
    return path
}

@Suite("Re-evaluation JSONL export of non-finite doubles", .timeLimit(.minutes(2)))
struct ReevaluationExportNonFiniteTests {
    @Test("A replay with an export path finishes and writes the value as a token",
          arguments: [(Double.nan, "nan"), (Double.infinity, "+inf"), (-Double.infinity, "-inf"), (1.5, "1.5")])
    func replayExportsNonFinite(_ row: (Double, String)) async throws {
        let definition = makeExportRatioLand(row.0)
        let path = try await recordExportRatioRun(definition)
        let out = ReplayTestTempFiles.path("export-ratio", "jsonl")
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: out)
        }
        _ = try await ReevaluationEngine.run(
            definition: definition, initialState: ExportRatioState(), recordFilePath: path, exportJsonlPath: out
        )
        let text = try String(contentsOfFile: out, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(!lines.isEmpty, "the export has a line per tick")
        for line in lines {
            #expect(try JSONSerialization.jsonObject(with: Data(line.utf8)) is [String: Any], "every line is JSON")
        }
        if row.1 == "1.5" {
            #expect(text.contains("1.5"))
        } else {
            #expect(text.contains("\"\(row.1)\""), "the token \(row.1) is in the export: \(text.prefix(400))")
        }
    }

    @Test("The replay-side state diff reads a snapshot holding a non-finite value, as the export's tokens (#1511)")
    func diffReadsNonFiniteState() throws {
        let snapshot = StateSnapshot(values: ["a": .double(.nan), "b": .double(.infinity), "c": .double(-.infinity), "d": .double(1.5)])
        let computed = try #require(ReevaluationEngine.diffComputedState(snapshot), "a snapshot with a non-finite value encodes")
        let values = try #require(computed["values"] as? [String: Any])
        #expect(values["a"] as? String == "nan")
        #expect(values["b"] as? String == "+inf")
        #expect(values["c"] as? String == "-inf")
        #expect(values["d"] as? Double == 1.5)
        // Against a recorded export line that holds the same tokens, nothing differs.
        let recorded: [String: Any] = ["values": ["a": "nan", "b": "+inf", "c": "-inf", "d": 1.5] as [String: Any]]
        #expect(StateSnapshotDiff.compare(recorded: recorded, computed: computed).isEmpty)
    }
}
