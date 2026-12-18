import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

// #553: an in-turn sync phase returns its sync-stream entries as drafts, and the keeper numbers
// and submits them; a disconnect's clear stays outside the phase, after the leave returns and
// only for the player's last session. A live record of each leave case replays with every
// sync output, seed and event verified, on a tick land and on a tickless land.

/// How the second player's session ends in the script.
enum LeaveReplayCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// The player's only session disconnects: a clear outside any turn.
    case lastSession
    /// A newer session of the player supersedes the first (its clear is in the join's
    /// admission); the first then disconnects while the newer one remains: no clear. Since
    /// #531 the superseded session has left the membership, so its disconnect runs no leave.
    case otherSessionRemains
    /// The player's only session disconnects and the player joins again right after.
    case rejoinAfterLeave

    var testDescription: String { rawValue }
}

private let leaveReplayLandID = "leave-replay:local"

/// Each action changes the broadcast and per-player state, emits two events and asks for a
/// sync. A leave does too: it changes `total` and the staying players' scores, emits an event
/// and asks for a sync, so its turn records outputs a clear placed too early would precede.
/// With `tick`, a tick advances `ticks`, emits an event and asks for a sync.
private func makeLeaveReplayLand(tick: Bool, onJoin: Bool = false) -> LandDefinition<TurnBoundaryState> {
    let rule = HandleAction(TurnBoundaryAction.self) { (state: inout TurnBoundaryState, action: TurnBoundaryAction, ctx: LandContext) in
        state.total += action.value
        state.scores[ctx.playerID] = action.value
        ctx.requestSyncNow()
        ctx.emitEvent(SyncStreamTestEvent(message: "to-\(ctx.playerID.rawValue)"), to: .player(ctx.playerID))
        ctx.emitEvent(SyncStreamTestEvent(message: "all-\(action.value)"), to: .all)
        return SyncStreamSetResponse(ok: true)
    }
    let leave = OnLeave { (state: inout TurnBoundaryState, ctx: LandContext) in
        state.total += 100
        state.scores[ctx.playerID] = nil
        for playerID in state.scores.keys { state.scores[playerID, default: 0] += 1000 }
        ctx.emitEvent(SyncStreamTestEvent(message: "left-\(ctx.playerID.rawValue)"), to: .all)
        ctx.requestSyncNow()
    }
    // With `onJoin`, a superseding join kicks the old entry and appends an OnJoin input, so its
    // admission runs after the append (#700 K1b-5b J4) instead of after the insert.
    let join = OnJoin { (state: inout TurnBoundaryState, ctx: LandContext) in
        state.scores[ctx.playerID] = state.scores[ctx.playerID] ?? 0
    }
    guard tick else {
        return Land("leave-replay", using: TurnBoundaryState.self) {
            AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
            ServerEvents { Register(SyncStreamTestEvent.self) }
            Rules {
                rule; leave
                if onJoin { join }
            }
        }
    }
    return Land("leave-replay", using: TurnBoundaryState.self) {
        AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
        ServerEvents { Register(SyncStreamTestEvent.self) }
        Rules {
            rule; leave
            if onJoin { join }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.emitEvent(SyncStreamTestEvent(message: "tick-\(state.ticks)"), to: .all)
                ctx.requestSyncNow()
            }
        }
    }
}

/// What one recorded leave case left in the sync stream.
private struct LeaveCaseRecord {
    /// p2's sync-stream markers in stream order.
    let markers: [ReevaluationRecordedSyncMarker]
    /// Every output, in stream order.
    let outputs: [ReevaluationRecordedSyncOutput]
    /// The last stream index recorded before p2's first disconnect, nil when there is none.
    let lastIndexBeforeLeave: UInt64?
    /// The keeper's refused synchronous re-entries, and its failure, at the end of the script.
    let reentryViolations: Int
    let failure: LandFailure?
    /// p2's recorded OnJoin inputs.
    let p2JoinInputs: Int
}

/// Plays the case's script live with in-turn sync and the sync stream recorded, saves the
/// record to `path`, and returns what its sync stream holds.
private func recordLeaveCase(_ leaveCase: LeaveReplayCase, tick: Bool, path: String, onJoin: Bool = false) async throws -> LeaveCaseRecord {
    let keeper = LandKeeper<TurnBoundaryState>(
        definition: makeLeaveReplayLand(tick: tick, onJoin: onJoin),
        initialState: TurnBoundaryState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false,
        landID: leaveReplayLandID
    )
    let recorder = try #require(await keeper.getReevaluationRecorder())
    let transport = VerifierTransport()
    let adapter = TransportAdapter(
        keeper: keeper, transport: transport, landID: leaveReplayLandID
    )
    await transport.setDelegate(adapter)
    await keeper.awaitInitialization()
    await keeper.setTransport(adapter)
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: leaveReplayLandID,
        landType: "leave-replay",
        createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        metadata: [:],
        landDefinitionID: "leave-replay",
        rngSeed: DeterministicSeed.fromLandID(leaveReplayLandID),
        recordsSyncStream: await keeper.recordsSyncStream,
        syncConfig: adapter.syncConfigForRecord
    ))
    #expect(await keeper.recordsSyncStream)

    // A tickless join goes through the adapter's join path and flips in a sync-only turn; a
    // tick land's join would wait for a tick, so it joins the direct way. A tick land's join
    // behind a leave (the kick's, or the disconnect's) waits for the tick that applies that
    // leave (#1097 step 6), stepped here at a settled point.
    func join(_ player: Int, session: String) async throws {
        let sessionID = SessionID(session), clientID = ClientID("c-\(session)")
        await adapter.onConnect(sessionID: sessionID, clientID: clientID)
        if !tick {
            let result = try await adapter.performJoin(
                playerSession: PlayerSession(playerID: "p\(player)", deviceID: "dev", metadata: [:]),
                clientID: clientID, sessionID: sessionID, authInfo: nil,
                joinResponse: { playerID, slot in
                    try JSONEncoder().encode(TransportMessage.joinResponse(
                        requestID: "r-\(session)", success: true,
                        playerID: playerID.rawValue, playerSlot: slot, encoding: "json"
                    ))
                }
            )
            #expect(result != nil)
        } else {
            try await joinSteppingTicks(keeper) {
                try await simulateRouterJoin(
                    adapter: adapter, keeper: keeper, sessionID: sessionID, clientID: clientID, playerID: PlayerID("p\(player)")
                )
            }
        }
        // Drain the join output before recording subsequent actions and the leave boundary.
        await adapter.waitForOutboundIdleForTesting()
        await keeper.waitForRecorderSubmissionsForTesting()
    }
    func act(_ player: Int, session: String, _ value: Int) async throws {
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(
                typeIdentifier: String(describing: TurnBoundaryAction.self),
                payload: AnyCodable(TurnBoundaryAction(value: value))
            ),
            playerID: PlayerID("p\(player)"), clientID: ClientID("c-\(session)"), sessionID: SessionID(session)
        )
        await keeper.waitForRecorderSubmissionsForTesting()
    }
    func step() async {
        guard tick else { return }
        await keeper.stepTickOnce()
        await keeper.waitForRecorderSubmissionsForTesting()
    }
    var lastIndexBeforeLeave: UInt64?
    func disconnect(_ session: String) async {
        if lastIndexBeforeLeave == nil {
            lastIndexBeforeLeave = ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames()).map(\.streamIndex).max()
        }
        await adapter.onDisconnect(sessionID: SessionID(session), clientID: ClientID("c-\(session)"))
        await keeper.waitForRecorderSubmissionsForTesting()
    }

    try await join(1, session: "s1")
    try await join(2, session: "s2")
    try await act(1, session: "s1", 5)
    await step()
    try await act(2, session: "s2", 6)
    await step()
    switch leaveCase {
    case .lastSession:
        await disconnect("s2")
        try await act(1, session: "s1", 7)
        await step()
    case .otherSessionRemains:
        try await join(2, session: "s2b")
        await disconnect("s2")
        try await act(2, session: "s2b", 7)
        await step()
    case .rejoinAfterLeave:
        await disconnect("s2")
        try await join(2, session: "s2-new")
        try await act(2, session: "s2-new", 7)
        await step()
    }
    try await act(1, session: "s1", 8)
    await step()

    await keeper.waitForRecorderSubmissionsForTesting()
    try await recorder.save(to: path)
    let stream = ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames())
    let markers = stream.compactMap { entry -> ReevaluationRecordedSyncMarker? in
        if case .marker(let marker) = entry, marker.playerID == "p2" { return marker } else { return nil }
    }
    let outputs = stream.compactMap { entry -> ReevaluationRecordedSyncOutput? in
        if case .output(let output) = entry { return output } else { return nil }
    }
    return LeaveCaseRecord(
        markers: markers, outputs: outputs, lastIndexBeforeLeave: lastIndexBeforeLeave,
        reentryViolations: await keeper.reentryViolationsForTesting, failure: keeper.failure,
        p2JoinInputs: await recorder.getAllFrames().flatMap(\.lifecycleEvents).filter { $0.kind == "join" && $0.playerID == "p2" }.count
    )
}

/// The adapter's in-step admission, called on its executor as a turn core's join step calls it.
private func admitInStep(_ adapter: isolated TransportAdapter, player: String, session: String, records: Bool) -> InStepJoinAdmission {
    adapter.admitJoiningSessionInStep(playerID: PlayerID(player), clientID: ClientID("c-\(session)"), sessionID: SessionID(session), joinSequence: nil, entryGeneration: Epoch(rawValue: 1), recordsSyncStream: records)
}

struct SyncStreamLeaveReplayTests {
    /// The adapter's side of the in-step admission (#700 K2-2 commit 4, plan §14.1): a
    /// superseding admission collects the old session's clear in the sink it returns, and calls
    /// the keeper for nothing, so the keeper records no clear. Told not to record, it collects
    /// none. The adapter's supersede is otherwise the same: the old session is superseded.
    @Test("The adapter's in-step admission returns a superseded session's clear instead of submitting it to the keeper; told not to record, it returns none (plan §14.1)", arguments: [true, false])
    func inStepAdmissionReturnsTheClear(records: Bool) async throws {
        let keeper = LandKeeper<TurnBoundaryState>(
            definition: makeLeaveReplayLand(tick: false),
            initialState: TurnBoundaryState(),
            enableLiveStateHashRecording: true,
            autoStartLoops: false,
            landID: leaveReplayLandID
        )
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let transport = VerifierTransport()
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: leaveReplayLandID)
        await transport.setDelegate(adapter)
        await keeper.awaitInitialization()
        await keeper.setTransport(adapter)
        #expect(await keeper.recordsSyncStream)
        // p2's first session joins the adapter's way (tickless: it flips in a sync-only turn).
        await adapter.onConnect(sessionID: SessionID("s2"), clientID: ClientID("c-s2"))
        let joined = try await adapter.performJoin(
            playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
            clientID: ClientID("c-s2"), sessionID: SessionID("s2"), authInfo: nil,
            joinResponse: { playerID, slot in
                try JSONEncoder().encode(TransportMessage.joinResponse(
                    requestID: "r-s2", success: true, playerID: playerID.rawValue, playerSlot: slot, encoding: "json"
                ))
            }
        )
        #expect(joined != nil)
        await keeper.waitForRecorderSubmissionsForTesting()
        let supersededBefore = await adapter.supersededSessionCount

        // A second session of p2, admitted in a core's step.
        await adapter.onConnect(sessionID: SessionID("s2b"), clientID: ClientID("c-s2b"))
        await adapter.expectAdmissionForTesting(
            SessionID("s2b"), joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound)
        )
        let answer = await admitInStep(adapter, player: "p2", session: "s2b", records: records)
        await keeper.waitForRecorderSubmissionsForTesting()

        // The builder makes this an in-turn admission. No keeper consumes the answer here.
        // The admission witnesses the supersession whose clear the step returns.
        #expect(answer.admission == .admittedCompletesInTurn, "\(answer.admission)")
        #expect(await adapter.supersededSessionCount - supersededBefore == 1, "s2 was superseded")
        #expect(answer.syncStreamDrafts.count == (records ? 1 : 0), "the clear is returned, not submitted: \(answer.syncStreamDrafts.count) drafts")
        let clears = ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames()).filter { entry in
            if case .marker(let marker) = entry { return marker.kind == .clear && marker.playerID == "p2" } else { return false }
        }
        #expect(clears.isEmpty, "the keeper recorded no clear: \(clears.count)")
        #expect(await keeper.reentryViolationsForTesting == 0 && keeper.failure == nil, "\(String(describing: keeper.failure))")
    }

    /// A superseding join on a land with OnJoin: it kicks the old entry, inserts a first entry
    /// and appends its OnJoin input, then the transport admits it, recording the old session's
    /// clear through the keeper. The admission runs after the append, between two segments,
    /// with no turn body holding the model (#700 K1b-5b §3.5): the sentinel refuses nothing,
    /// and the record replays.
    @Test("A superseding join with an OnJoin input records its clear with no refused re-entry", .joinBudgetOff, arguments: [true, false])
    func supersedingJoinWithOnJoinRecordsItsClear(tick: Bool) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("leave-replay-onjoin-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let record = try await recordLeaveCase(.otherSessionRemains, tick: tick, path: path, onJoin: true)

        #expect(record.reentryViolations == 0)
        #expect(record.failure == nil, "\(String(describing: record.failure))")
        #expect(record.markers.contains { $0.kind == .clear }, "\(record.markers.map(\.kind))")
        // Both of p2's joins appended an OnJoin input: the superseding one went through J4.
        #expect(record.p2JoinInputs == 2)

        let result = try await ReevaluationEngine.run(
            definition: makeLeaveReplayLand(tick: tick, onJoin: true),
            initialState: TurnBoundaryState(),
            recordFilePath: path
        )
        #expect(result.recordCompleteness == .complete)
        #expect(result.serverEventVerification == .passed, "\(result.serverEventMismatches.map(\.tickId))")
    }

    @Test(
        "A leave's clear stays after the leave, for the last session only; the live record replays with every check passed (#553)", .joinBudgetOff,
        arguments: [true, false], LeaveReplayCase.allCases
    )
    func leaveRecordReplays(tick: Bool, leaveCase: LeaveReplayCase) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("leave-replay-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let record = try await recordLeaveCase(leaveCase, tick: tick, path: path)
        let markers = record.markers
        // The superseding join's admission records the old session's clear through the
        // keeper (`submitSyncStream`). The join runs it between two segments, with no turn body
        // holding the model (#700 K1b-5b §3.5), so the sentinel refuses nothing.
        #expect(record.reentryViolations == 0)
        #expect(record.failure == nil, "\(String(describing: record.failure))")

        // p2's markers in stream order: the clear sits between the views it ends and starts.
        let kinds = markers.map { "\($0.kind.rawValue)\($0.rejoin == true ? "-rejoin" : "")" }
        switch leaveCase {
        case .lastSession:
            #expect(kinds == ["seed", "clear"])
        case .otherSessionRemains:
            // The superseding join's clear, then its seed; the older session's disconnect
            // records nothing.
            #expect(kinds == ["seed", "clear", "seed-rejoin"])
        case .rejoinAfterLeave:
            #expect(kinds == ["seed", "clear", "seed-rejoin"])
        }
        let indices = markers.map(\.streamIndex)
        #expect(indices == indices.sorted())
        // A leave that runs OnLeave (the player's last session ends). Tickless, its turn's sync
        // phase records an output before the clear (#553 placement); p2's session is gone, so
        // the output doesn't address p2 and lists it as unverified, and replay neither compares
        // nor stages p2 there. On a tick land the leave's sync runs in the next tick, after the
        // clear, where its changes are verified. The superseded session's disconnect runs no leave.
        if leaveCase != .otherSessionRemains {
            let before = try #require(record.lastIndexBeforeLeave)
            let clear = try #require(markers.first { $0.kind == .clear })
            let leaveOutputs = record.outputs.filter { $0.streamIndex > before && $0.streamIndex < clear.streamIndex }
            let summary = "outputs \(record.outputs.map(\.streamIndex)), clear \(clear.streamIndex), before \(before)"
            if tick {
                #expect(leaveOutputs.isEmpty, "\(summary)")
            } else {
                #expect(leaveOutputs.count == 1, "\(summary)")
                #expect(leaveOutputs.allSatisfy { $0.perPlayerUnverified == ["p2"] }, "\(leaveOutputs.map(\.perPlayerUnverified))")
            }
            // p2 is unverified only there: every other output addresses the players it lists.
            let others = record.outputs.filter { !leaveOutputs.map(\.streamIndex).contains($0.streamIndex) }
            #expect(others.allSatisfy { $0.perPlayerUnverified == nil }, "\(others.map(\.perPlayerUnverified))")
        }

        let result = try await ReevaluationEngine.run(
            definition: makeLeaveReplayLand(tick: tick),
            initialState: TurnBoundaryState(),
            recordFilePath: path
        )
        #expect(result.recordCompleteness == .complete)
        #expect(result.serverEventVerification == .passed, "\(result.serverEventMismatches.map(\.tickId))")
        let sync = result.syncOutput
        if !tick {
            #expect(result.recordedPassMismatches.isEmpty, "\(result.recordedPassMismatches)")
        }
        // From record 3.4 a tickless land's entries are located by pass ordinal (#563), so both
        // land kinds verify. A tickless leave's output doesn't address the departed p2, and p2's
        // clear follows it before the next output (a rejoin's seed comes after that output): the
        // verifier skips that one per-player scope as departed (#1275), so every case passes.
        #expect(sync.verdict == .passed, "\(sync.summary)")
        #expect(sync.perPlayer.unverifiable == 0, "\(sync.summary)")
        let departs = !tick && leaveCase != .otherSessionRemains
        #expect(sync.perPlayer.skipped == (departs ? 1 : 0), "\(sync.summary)")
        let departed = sync.skipReasons.first { $0.key == .playerDeparted }?.value ?? 0
        #expect(departed == (departs ? 1 : 0), "\(sync.summary)")
        #expect(sync.broadcast.compared > 0)
        #expect(sync.perPlayer.compared > 0)
        #expect(sync.seed.compared == (leaveCase == .lastSession ? 2 : 3))
    }
}
