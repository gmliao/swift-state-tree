// Tests/SwiftStateTreeTests/TickLandFailureBeforeFirstTickTests.swift
//
// A tick land's failure outside a tick turn writes its terminal entry into the frame of the last
// tick, frame 0 before any tick. Replay skips a frame's handler only when the failure ended its
// inputs, so a failure in a frame that hasn't committed (whose handler never ran) must say so
// (#901). Each case records the failure, replays it, and checks the server events.

import Foundation
import Testing
@testable import SwiftStateTree

/// `foldReportLandEmitting` with an OnInitialize: only a land with one runs initialization's
/// turn body, whose call outs the initialization case refuses.
private func foldReportLandInitializing() -> LandDefinition<FoldReportState> {
    Land("fold-report-test", using: FoldReportState.self) {
        ServerEvents { Register(FoldTickEvent.self) }
        Lifetime {
            OnInitialize { _, _ in }
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.emitEvent(FoldTickEvent(ticks: state.ticks), to: .all)
            }
            StateSync(every: .seconds(3600)) { _, _ in }
        }
    }
}

@Suite("A tick land's failure before its first tick ends frame 0's inputs (#901)", .timeLimit(.minutes(1)))
struct TickLandFailureBeforeFirstTickTests {
    /// Where the land fails, outside any tick turn.
    enum Site: String, CaseIterable {
        /// A sync-only turn's re-entry at its first port call (the sync-phase query).
        case syncOnlyFirstCall
        /// A sync-only turn's re-entry at its second port call (the phase).
        case syncOnlySecondCall
        /// A failure a transport noted outside a turn, applied by the next sync-only turn.
        case mailbox
        /// A settle's re-entry at its first call out.
        case settle
        /// A body's re-entry outside any call out, applied after the body (the intakes' path).
        case lateBackstop
    }

    private static let failure = LandFailure(kind: .syncPlan, detail: "the transport's noted failure", position: LandFailurePosition(stage: .syncPhase))

    /// Initialization's first call out re-enters: the land fails before any tick (#901).
    @Test("a refused initialization replays as it ran")
    func refusedInitializationReplays() async throws {
        let transport = FoldRecordingTransport(records: true, reentersAtFirstPhaseQuery: true)
        let definition = foldReportLandInitializing()
        let landID = "\(definition.id):\(UUID().uuidString)"
        let keeper = LandKeeper<FoldReportState>(
            definition: definition,
            initialState: FoldReportState(),
            enableLiveStateHashRecording: true,
            enableLoopPhaseOffset: false,
            landID: landID,
            transport: transport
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
        await keeper.awaitInitialization()

        let failure = try #require(keeper.failure)
        #expect(failure.kind == .keeperReentry)
        #expect(failure.position.endsInputs == true)
        #expect(await keeper.currentState().ticks == 0)
        try await Self.expectReplayMatches(keeper, definition: foldReportLandInitializing())
    }

    /// One sync-only turn, well before the next tick's deadline.
    private static func runSyncOnlyTurn(_ keeper: LandKeeper<FoldReportState>, deadline: ContinuousClock.Instant) async {
        await keeper.setNextTickDeadlineForTesting(deadline + .seconds(5))
        await keeper.runSyncLoopIterationForTesting(at: deadline - .seconds(10))
    }

    /// Saves the keeper's record, shuts it down, and replays the record: no server-event
    /// mismatch, and the events verified. The record must also carry the failure itself, as
    /// live reported it, in `frame`: without its terminal entry a record of a land that failed
    /// before its first tick has no frame at all, so replay steps no tick and the server-event
    /// checks pass on nothing.
    private static func expectReplayMatches(
        _ keeper: LandKeeper<FoldReportState>,
        definition: LandDefinition<FoldReportState> = foldReportLandEmitting(),
        frame: Int64 = 0
    ) async throws {
        let liveFailure = try #require(keeper.failure)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("failure-before-first-tick-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        await keeper.waitForRecorderSubmissionsForTesting()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        try await recorder.save(to: path)
        await keeper.forceShutdown()
        let result = try await ReevaluationEngine.run(
            definition: definition,
            initialState: FoldReportState(),
            recordFilePath: path
        )
        #expect(result.liveFailure == liveFailure, "\(String(describing: result.liveFailure)) vs \(liveFailure)")
        let recorded = try await ReevaluationRecordFile.openSource(filePath: path).getLandFailure()
        #expect(recorded?.tickId == frame, "the terminal entry's frame: \(String(describing: recorded?.tickId))")
        #expect(result.serverEventMismatches.isEmpty, "\(result.serverEventMismatches.map(\.tickId))")
        #expect(result.serverEventVerification == .passed)
    }
}
