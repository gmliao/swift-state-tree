// Tests/SwiftStateTreeTests/ReevaluationExportNonFiniteTests.swift
//
// The re-evaluation JSONL export holds a NaN or an infinity in a server event as a token,
// instead of the encoder's error ending the replay (#1511). A state holding one doesn't reach the
// exporter: its hash fails first and the tick's snapshot is empty.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

private func stepOnce<S: StateNodeProtocol>(_ keeper: LandKeeper<S>) async { await keeper.stepTickOnce() } // keeper-entry: allow a live run recorded and saved as a record, which the harness doesn't give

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

/// A live run of the land, recorded and saved as a record (not its JSON view, which can't hold a
/// non-finite value, #714).
private func recordExportRatioRun(_ definition: LandDefinition<ExportRatioState>) async throws -> String {
    let landID = "export-ratio:\(UUID().uuidString)"
    let keeper = LandKeeper<ExportRatioState>( // keeper-entry: allow a live run recorded and saved as a record, which the harness doesn't give
        definition: definition,
        initialState: ExportRatioState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false,
        landID: landID
    )
    let recorder = try #require(await keeper.getReevaluationRecorder())
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: landID,
        landType: definition.id,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        metadata: [:],
        landDefinitionID: definition.id,
        rngSeed: DeterministicSeed.fromLandID(landID),
        version: ReevaluationRecordVersion.current
    ))
    let player = PlayerID("p-1"), client = ClientID("c-p-1"), session = SessionID("s-p-1")
    try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: player, clientID: client, sessionID: session) } // keeper-entry: allow a live run recorded and saved as a record, which the harness doesn't give
    await stepOnce(keeper)
    await stepOnce(keeper)
    await keeper.waitForRecorderSubmissionsForTesting()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("export-ratio-\(UUID().uuidString).sstr").path
    try await recorder.save(to: path)
    return path
}

@Suite("Re-evaluation JSONL export of non-finite doubles", .timeLimit(.minutes(2)))
struct ReevaluationExportNonFiniteTests {
    @Test("A replay with an export path finishes and writes the value as a token",
          arguments: [(Double.nan, "nan"), (Double.infinity, "+inf"), (-Double.infinity, "-inf"), (1.5, "1.5")])
    func replayExportsNonFinite(_ row: (Double, String)) async throws {
        let definition = makeExportRatioLand(row.0)
        let path = try await recordExportRatioRun(definition)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("export-ratio-\(UUID().uuidString).jsonl").path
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
}
