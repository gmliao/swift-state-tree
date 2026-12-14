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

/// `foldReportLandEmitting` whose sync handler runs the hook registered for its land, once.
private func foldReportLandSyncReentering() -> LandDefinition<FoldReportState> {
    Land("fold-report-test", using: FoldReportState.self) {
        ServerEvents { Register(FoldTickEvent.self) }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.emitEvent(FoldTickEvent(ticks: state.ticks), to: .all)
            }
            StateSync(every: .seconds(3600)) { _, ctx in SyncHandlerReentry.fire(ctx.landID) }
        }
    }
}

/// A sync handler's re-entry, by land ID (parallel cases have their own), one-shot.
private enum SyncHandlerReentry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hooks: [String: @Sendable () -> Void] = [:]
    static func register(_ landID: String, _ hook: @escaping @Sendable () -> Void) { lock.withLock { hooks[landID] = hook } }
    static func fire(_ landID: String) {
        let hook = lock.withLock { hooks.removeValue(forKey: landID) }
        hook?()
    }
}

@Suite("A tick land's failure before its first tick ends frame 0's inputs (#901)", .timeLimit(.minutes(2)))
struct TickLandFailureBeforeFirstTickTests {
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

    /// Where the land fails, outside any tick turn (#1090: the actor's sites, on the core). The
    /// actor's sync-only turn made two port calls (the in-turn witness, then the phase); the
    /// core's makes one, the phase, because it reads the witness once at the attach. The actor's
    /// fifth site, a re-entry outside any call out applied by a backstop, is the sync handler's
    /// on the core: it runs outside any frame, and the sync step applies its refusal after it
    /// (Review on #1089).
    enum Site: String, CaseIterable {
        /// A sync-only turn's re-entry at its only port call, the phase.
        case syncOnlyPhase
        /// A failure a transport noted outside a turn, applied by the next sync-only turn.
        case mailbox
        /// The same, applied by the next tick's step: its prologue takes it before the tick's
        /// inputs and handler (#1425), so that tick never runs.
        case mailboxAtTick
        /// A settle's re-entry at its first call out.
        case settle
        /// The sync handler calls the facade: the sync step's backstop applies the refusal.
        case syncHandler
    }

    @Test("a failure outside a tick turn replays as it ran, before and after the first tick", arguments: Site.allCases, [false, true])
    func failureOutsideATickReplays(site: Site, afterFirstTick: Bool) async throws {
        let transport = FoldRecordingTransport(records: true)
        let definition = site == .syncHandler ? foldReportLandSyncReentering() : foldReportLandEmitting()
        // Before the first tick, the land has no member: a tick land's join commits at a tick
        // (#954 5c), so a land fails before its first tick only while it has none. After it, the
        // fixture's join has stepped its own tick, and the counts below are relative to it.
        let keeper = try await InTurnSyncFoldReportTests().makeKeeper(transport, definition: definition, recording: true, joinsPlayer: afterFirstTick)
        let baseTicks = await keeper.currentState().ticks
        if afterFirstTick { await keeper.stepTickOnce() }
        let turns = try #require(keeper.liveTurns, "the keeper runs on its core")
        switch site {
        case .syncHandler:
            let landID = try #require(keeper.behavior.config.actualLandID, "a recording keeper has its own land ID")
            let phasesBefore = transport.phaseCount
            SyncHandlerReentry.register(landID) { [keeper] in
                keeper.assumeIsolated { _ = $0.currentState() } // lint-allow: turns-isolated: the sync handler calls the facade outside any frame, which refuses it
            }
            await turns.driveSyncDueForTesting(now: nil, tickDeadline: nil)
            #expect(transport.phaseCount == phasesBefore, "a sync phase ran after the refusal")
        case .syncOnlyPhase:
            transport.armNthCallInBody(1, keeper: keeper, joinsWait: false)
            await turns.driveSyncDueForTesting(now: nil, tickDeadline: nil)
            #expect(transport.reenteredCall == "runSyncPhaseInTurn(state:events:includeSync:recording:)", "\(String(describing: transport.reenteredCall))")
        case .mailbox:
            keeper.notePendingFailure(Self.failure)
            await turns.driveSyncDueForTesting(now: nil, tickDeadline: nil)
        case .mailboxAtTick:
            keeper.notePendingFailure(Self.failure)
            await keeper.stepTickOnce() // keeper-entry: allow this site steps the raw tick its prologue fails, as the afterFirstTick step above
        case .settle:
            try #require(await keeper.debugFreeze(generation: 1, timeout: .seconds(10)))
            transport.armNthCallInBody(1, keeper: keeper, joinsWait: false)
            let outcome = await keeper.settleTurn(
                attachment: keeper.attachmentForTesting,
                fence: KeeperSettleFence(generation: 1, deadline: .now + .seconds(10))
            )
            guard case .failed = outcome else {
                Issue.record("the settle's outcome: \(outcome)")
                return
            }
        }

        let failure = try #require(keeper.failure)
        #expect(failure.kind == (site == .mailbox || site == .mailboxAtTick ? .syncPlan : .keeperReentry))
        // Before the first tick no handler ran in frame 0, so the failure ended its inputs; after
        // it, the frame is the committed tick, whose handler ran.
        #expect(failure.position.endsInputs == (afterFirstTick ? nil : true))
        #expect(await keeper.currentState().ticks == baseTicks + (afterFirstTick ? 1 : 0))
        try await Self.expectReplayMatches(keeper, definition: site == .syncHandler ? foldReportLandSyncReentering() : foldReportLandEmitting(),
                                           frame: afterFirstTick ? Int64(baseTicks) : 0)
    }

    /// Controls: a failure inside a tick turn keeps the flag its site passes. The fold report sits
    /// before the inputs (ended), on a land with no member, so this tick is its first; the joins
    /// read after the tick's commit (the handler ran), and need a member, whose join stepped the
    /// land's first tick (#954 5c): the counts are relative to it.
    @Test("a failure inside a tick turn replays as it ran", arguments: [
        FoldRecordingTransport.Reentry.foldNote, .joinsRead,
    ])
    func failureInsideTheFirstTickReplays(_ reentry: FoldRecordingTransport.Reentry) async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await InTurnSyncFoldReportTests().makeKeeper(transport, definition: foldReportLandEmitting(), recording: true,
                                                                      joinsPlayer: reentry != .foldNote)
        let baseTicks = await keeper.currentState().ticks
        transport.arm(reentry, keeper: keeper, joinsWait: reentry != .foldNote)
        if reentry == .foldNote {
            let deadline = ContinuousClock.now + .seconds(1)
            let turns = try #require(keeper.liveTurns, "the keeper runs on its core")
            await turns.driveSyncDueForTesting(now: deadline - .milliseconds(1), tickDeadline: deadline)
        }
        await keeper.stepTickOnce()

        let failure = try #require(keeper.failure)
        #expect(failure.kind == .keeperReentry)
        #expect(failure.position.endsInputs == (reentry == .foldNote ? true : nil))
        #expect(await keeper.currentState().ticks == baseTicks + (reentry == .foldNote ? 0 : 1))
        try await Self.expectReplayMatches(keeper, frame: Int64(baseTicks))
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
