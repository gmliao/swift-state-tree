// A failure noted through `notePendingFailure` fails the land (#1498): its mail's step starts
// the keeper's check (`KeeperEffect.landFailureCheck`), whose result, a later entry, applies the
// noted failure unless a step's prologue did first, so an idle tickless land, which gets no tick
// to read the noted box, still fails. Row v8 of the B3-3d plan (#546, `Notes/plans/2026-12-13-b3-3d-one-join-chain.md`
// §R6.10), which builds on this.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns
import SwiftStateTreeTestSupport

private func notedFailure(_ detail: String) -> LandFailure {
    LandFailure(kind: .syncPlan, detail: detail, position: LandFailurePosition(stage: .syncPhase))
}

/// Posts `count` failure mail from inside one job on the core: each post's wake is a job of
/// its own, which can't start before this one returns. The mail is what `notePendingFailure`
/// posts; the core's `post` is called directly for its result. The posts' results, in order.
private func postReports(_ core: isolated LiveLandTurns, _ count: Int) -> [Bool] {
    (0..<count).map { core.post(.landFailure(notedFailure("report \($0)"))) }
}

@Suite("A noted land failure is applied (#1498)", .serialized, .timeLimit(.minutes(2)))
struct KeeperNotedFailureTests {
    /// v8: a started, tickless keeper, idle. One report, or nine, which fill its 8 mail slots
    /// and have the ninth refused. The land fails with the first cause, with no tick or other
    /// input to carry it: the mail's own wake steps it.
    @Test("v8: an idle tickless land fails on a noted failure, its mailbox full or not", arguments: [1, 9])
    func idleTicklessLandFailsOnNotedFailure(reports: Int) async throws {
        let definition = Land("noted-failure", using: PrologueState.self) { Rules {} }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState()) // keeper-entry: allow the row reports failures through the keeper's nonisolated entry (#1498)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        // All posts in one job on the core, so no wake drains the mailbox between them: with
        // nine, the 8 ordinary slots fill and the ninth is refused (Codex on #1501, S1).
        let posted = await postReports(core, reports)
        #expect(posted == Array(repeating: true, count: min(reports, 8)) + Array(repeating: false, count: max(reports - 8, 0)), "\(posted)")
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

    /// The check's completion after the land's stop (Codex on #1501, S2): `endAll` neither
    /// changes the core's incarnation nor drops an untracked completion, so a held check can
    /// still step after the stop. It finds the land draining and changes nothing: the land's
    /// end, and its cause, stay what they were before the check let go.
    @Test("a check that returns after the land's stop changes nothing")
    func checkAfterShutdownIsANoOp() async throws {
        let definition = Land("noted-failure-stop", using: PrologueState.self) { Rules {} }
        let keeper = LandKeeper(definition: definition, initialState: PrologueState()) // keeper-entry: allow the row holds the keeper's check across its stop (#1498)
        await keeper.awaitInitialization()
        let check = TestGate()
        defer { check.open() }
        await keeper.installHolds { point in if point == .landFailureCheck { await check.arrive() } }
        keeper.notePendingFailure(notedFailure("report 0"))
        try #require(await check.waitForArrivals(1), "the mail's step started the check")
        await keeper.forceShutdown()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        let cause = keeper.destructionCause
        let failure = keeper.failure
        check.open()
        let core = try #require(keeper.liveTurns)
        #expect(await withinHangBound { _ = await core.waitForQuiescence(.effects) }, "the check never returned")
        #expect(keeper.destructionCause == cause, "the land's end stays: \(String(describing: keeper.destructionCause))")
        #expect(keeper.failure == failure, "the cause stays: \(String(describing: keeper.failure))")
    }
}
