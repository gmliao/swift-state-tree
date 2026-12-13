// A failure noted through `notePendingFailure` fails the land (#1498): its mail's step queues
// the failure's input, so an idle tickless land, which gets no tick to read the noted box, still
// fails. Row v8 of the B3-3d plan (#546, `Notes/plans/2026-12-13-b3-3d-one-join-chain.md`
// §R6.10), which builds on this.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport

private func notedFailure(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

@Suite("A noted land failure is applied (#1498)", .serialized, .timeLimit(.minutes(1)))
struct KeeperNotedFailureTests {
    /// v8: a started, tickless keeper, idle. One report, or nine, which fill its 8 mail slots
    /// and have the ninth refused. The land fails with the first cause, with no tick or other
    /// input to carry it: the mail's own wake steps it.
    @Test("v8: an idle tickless land fails on a noted failure, its mailbox full or not", arguments: [1, 9])
    func idleTicklessLandFailsOnNotedFailure(reports: Int) async throws {
        let definition = Land("noted-failure", using: PrologueState.self) { Rules {} }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState()) // keeper-entry: allow the row reports failures through the keeper's nonisolated entry (#1498)
        await keeper.awaitInitialization()
        for n in 0..<reports { keeper.notePendingFailure(notedFailure("report \(n)")) }
        // A waiter on the land's failure flag, woken by the step that sets it.
        #expect(await keeper.waitForFailureForTesting(), "the land never failed: its failure was noted, not applied")
        #expect(keeper.failure?.detail == "report 0", "the first cause: \(String(describing: keeper.failure))")
    }

    /// The check in a record (#1498): its completion is the `.landFailure` input, which isn't
    /// an input to record (`applyInputs` ends the batch at it, LandKeeper's `.landFailure` arm);
    /// the failure is the record's terminal entry. A reevaluation of the record steps no check
    /// (a reevaluation keeper never notes a failure) and reports the live failure.
    @Test("v8 in a record: the failure the check applied replays as the record's terminal entry")
    func checkAppliedFailureReplays() async throws {
        let definition = Land("noted-failure-replay", using: PrologueState.self) { Rules {} }
        let landID = "\(definition.id):\(UUID().uuidString)"
        let keeper = LandKeeper(definition: definition, initialState: PrologueState(), enableLiveStateHashRecording: true, landID: landID) // keeper-entry: allow the row reports a failure through the keeper's nonisolated entry and records it (#1498)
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
        await keeper.awaitInitialization()
        keeper.notePendingFailure(notedFailure("report 0"))
        try #require(await keeper.waitForFailureForTesting(), "the land never failed")
        let liveFailure = try #require(keeper.failure)

        let path = FileManager.default.temporaryDirectory.appendingPathComponent("noted-failure-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        await keeper.waitForRecorderSubmissionsForTesting()
        try await recorder.save(to: path)
        await keeper.forceShutdown()
        let result = try await ReevaluationEngine.run(
            definition: Land("noted-failure-replay", using: PrologueState.self) { Rules {} },
            initialState: PrologueState(),
            recordFilePath: path
        )
        #expect(result.liveFailure == liveFailure, "\(String(describing: result.liveFailure)) vs \(liveFailure)")
        let recorded = try await ReevaluationRecordFile.openSource(filePath: path).getLandFailure()
        #expect(recorded != nil, "the record carries the failure as its terminal entry")
        #expect(result.serverEventMismatches.isEmpty)
    }
}
