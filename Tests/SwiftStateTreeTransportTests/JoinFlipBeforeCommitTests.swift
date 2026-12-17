// #546 B3-3d 1c-2b, plan `Notes/plans/2026-12-13-b3-3d-one-join-chain.md` D2d (corrected) and
// §R16.2.4 (#1328): a join registered in its admission's step flips in its commit tick, before
// the join end's bind commits the start's mapping hold. The joiner then has its JoinResponse,
// seed and first sync, which the adapter sends to its session; a transport-level player send
// reaches it only once the hold is committed (B3-4 MF6). Both sides of that commit are pinned.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting

@StateNodeBuilder
struct FlipBeforeCommitState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

private actor FlipBeforeCommitFrames {
    private(set) var frames: [Data] = []
    let marker = TestGate()
    /// Arrives once, at the connection's second frame (the first sync after a JoinResponse).
    let second = TestGate()
    func note(_ data: Data) {
        frames.append(data)
        if frames.count == 2 { Task { await second.arrive() } }
        if data == Data("marker".utf8) { Task { await marker.arrive() } }
    }
}

private struct FlipBeforeCommitConnection: WebSocketConnection {
    let received: FlipBeforeCommitFrames
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { await received.note(data) }
    func close() async throws {}
}

@Suite("#546 B3-3d 1c-2b: a joiner flips in its commit tick, before its mapping commits", .timeLimit(.minutes(2)))
struct JoinFlipBeforeCommitTests {
    /// The held row: a tick land's join, its end held at `.registrationBound` (the bind's act
    /// ran, its worker hasn't committed the hold).
    /// - Before the commit: the joiner flipped in its commit tick (no joining record, its frames
    ///   sent to its session), and a transport-level `.player` send misses it.
    /// - After the commit: the same send reaches it.
    /// Mutant M-2b-route: the flip's frames routed by player instead of session; the joiner
    /// then gets nothing before the commit.
    /// Also r32 (§R16.2.4, #1328's acceptance 1): the join's frames come from its commit tick's
    /// own pass, and no join sync turn runs for it. Mutant M-R16.4: the bind still requests a
    /// sync turn for an in-step-registered join; `joinSyncTurnsForTesting` goes one higher.
    @Test("A tick land's joiner has its join frames before its mapping commits; a transport player send reaches it only after")
    func joinerFlipsBeforeTheCommit() async throws {
        let definition = Land("flip-before-commit", using: FlipBeforeCommitState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(definition, initialState: FlipBeforeCommitState(), transport: transport, landID: "flip-before-commit")
        let keeper = harness.land.keeper, adapter = harness.adapter
        let session = SessionID("s1"), player = PlayerID("p1")
        let received = FlipBeforeCommitFrames()
        _ = await transport.handleConnection(sessionID: session, connection: FlipBeforeCommitConnection(received: received))
        let generation = try #require(await transport.connectionGeneration(for: session))
        let bound = TestGate()
        defer { bound.open() }
        // r32's request half (mini's M-R16.4 survivor on #1564): the join's end asks for no sync
        // turn. The keeper drops a request with no join awaiting it, so the count is read at the
        // adapter's request site; open, so an arrival blocks nothing.
        let requested = TestGate()
        requested.open()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            // Parked: the owed commit stopped here is at rest for the fixture's settle.
            .on(.registrationBound, arrival: 1) { await AdapterTestPort(adapter: adapter).parked(on: bound) }
            .on(.joinSyncRequested) { await requested.arrive() }
            .hook)
        let replied = HarnessGate()
        keeper.testPort.attach(KeeperHarnessSeams(joinReplied: { if $0 == session { replied.open() } }))
        let landID = await adapter.landIDForOutbound
        let syncTurnsBefore = await keeper.joinSyncTurnsForTesting
        let join = Task {
            try await adapter.performJoin( // keeper-entry: allow the join through the real WebSocketTransport, whose mapping hold this row reads
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
        }
        // The commit tick: stepped until the keeper replied to the join.
        // The fixture's settle, not the keeper's alone: the join's progress also waits on the
        // adapter's core and the writer, and a keeper-only settle let this loop spend its 8 steps
        // before that work landed (#1626 S1, the settle plan's step 1).
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter, webSocket: transport))
        for _ in 0 ..< 8 where !replied.isOpen {
            let settled = await fixture.settle()
            #expect(settled.isSettled, "the fixture never settled: \(settled)")
            if replied.isOpen { break }
            await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
        }
        try #require(await bound.waitForArrivals(1, within: testHangBound), "the join's end never reached its commit")

        // Before the commit.
        #expect(await !adapter.isJoining(session), "the joiner didn't flip in its commit tick")
        #expect(await transport.mappingRecordForTesting(session, for: player).map { $0.holds == 1 && !$0.active } == true, "control: the hold is still pending")
        await adapter.waitForOutboundIdleForTesting()
        // The transport's writer hands frames to the connection on its own task: wait for the
        // first sync after the JoinResponse to land.
        _ = await received.second.waitForArrivals(1)
        let joinFrames = await received.frames
        let slot = try #require(await adapter.getPlayerSlot(for: player))
        let response = try testJoinResponseBuilder(landID: landID)(player, slot)
        #expect(joinFrames.contains(response), "the joiner had no JoinResponse before its mapping committed: \(joinFrames.count) frames")
        #expect(joinFrames.count > 1, "the joiner had no first sync after its JoinResponse")
        await transport.send(Data("to-player-before".utf8), to: .player(player))
        await transport.send(Data("marker".utf8), to: .session(session))
        try #require(await received.marker.waitForArrivals(1, within: testHangBound), "the marker never arrived")
        #expect(await !received.frames.contains(Data("to-player-before".utf8)), "a pending hold took a player send")

        // After the commit.
        bound.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(try await join.value?.playerID == player)
        // The commit is an owed call that runs after the answer (#1588): read it once the fixture
        // settles (the owed calls with the cores and the writer), not after the join's reply.
        let committed = await fixture.settle()
        try #require(committed.isSettled, "the fixture never settled: \(committed)")
        #expect(await transport.mappingRecordForTesting(session, for: player).map { $0.holds == 0 && $0.active } == true)
        await transport.send(Data("to-player-after".utf8), to: .player(player))
        await transport.send(Data("marker".utf8), to: .session(session))
        try #require(await received.marker.waitForArrivals(2, within: testHangBound), "the second marker never arrived")
        #expect(await received.frames.contains(Data("to-player-after".utf8)), "the committed mapping didn't route a player send")
        // r32: no join sync turn ran for the join its commit tick flipped.
        await keeper.waitForInputDrainIdleForTesting()
        #expect(await keeper.joinSyncTurnsForTesting == syncTurnsBefore, "a join sync turn ran for a join its commit tick flipped")
        #expect(requested.arrivalCount == 0, "the end of a join its commit tick flipped requested a sync turn")
        await keeper.forceShutdown()
    }
}

/// The ender of a join that flipped before its end ran (#546 B3-3d 1c-2b).
enum FlippedThenEndedBy: String, Sendable, CustomTestStringConvertible {
    case teardown, finalFrameClose
    var testDescription: String { rawValue }
}

extension JoinFlipBeforeCommitTests {
    /// A join that flipped in its commit tick and then ended before its end ran answers nothing,
    /// uncounted: the flip already answered, and the ender owns the connection's answer. The
    /// other order (the ending before the flip) answers the cause; its rows hold the flip
    /// (`TakeoverRetiresOldSessionTests`: `teardownDuringRegistration` for the land's closing,
    /// `aRetiredSessionIsNotAdmittedAgainByItsReturningJoin` for the supersede).
    @Test("A join that flipped, then ended before its end ran, answers the flip's success and isn't counted stale", arguments: [FlippedThenEndedBy.teardown, .finalFrameClose])
    func flippedThenEndedAnswersNothing(_ ender: FlippedThenEndedBy) async throws {
        let definition = Land("flipped-then-ended", using: FlipBeforeCommitState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(definition, initialState: FlipBeforeCommitState(), transport: transport, landID: "flipped-then-ended")
        let keeper = harness.land.keeper, adapter = harness.adapter
        let session = SessionID("s1"), player = PlayerID("p1")
        let received = FlipBeforeCommitFrames()
        _ = await transport.handleConnection(sessionID: session, connection: FlipBeforeCommitConnection(received: received))
        let generation = try #require(await transport.connectionGeneration(for: session))
        let outcome = TestGate()
        defer { outcome.open() }
        // Parked: the answer stopped here is at rest for the fixture's settle.
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) { await AdapterTestPort(adapter: adapter).parked(on: outcome) }.hook)
        let replied = HarnessGate()
        keeper.testPort.attach(KeeperHarnessSeams(joinReplied: { if $0 == session { replied.open() } }))
        let landID = await adapter.landIDForOutbound
        let join = Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID), joinAttempt: 1)
        }
        // The fixture's settle, not the keeper's alone: the join's progress also waits on the
        // adapter's core and the writer, and a keeper-only settle let this loop spend its 8 steps
        // before that work landed (#1626 S1, the settle plan's step 1).
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter, webSocket: transport))
        for _ in 0 ..< 8 where !replied.isOpen {
            let settled = await fixture.settle()
            #expect(settled.isSettled, "the fixture never settled: \(settled)")
            if replied.isOpen { break }
            await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
        }
        try #require(await outcome.waitForArrivals(1, within: testHangBound), "the keeper's outcome never reached the adapter")
        try #require(await !adapter.isJoining(session), "control: the join flipped in its commit tick")
        let staleBefore = await adapter.staleJoinAttemptsRefused
        switch ender {
        case .teardown:
            await adapter.endSessionTicketsForTeardown()
        case .finalFrameClose:
            await adapter.sendFinalFrameAndClose(Data(), kind: .text, to: session, generation: generation)
        }
        outcome.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The flip's own success, completed in turn (Codex M1 on #1564): nil reads as a denial at
        // the router. The router's in-turn path then reads the flip's outcome.
        let answered = try await join.value
        #expect(answered?.completedInTurn == true && answered?.playerID == player, "the end didn't answer the flip's success: \(String(describing: answered))")
        #expect(await adapter.staleJoinAttemptsRefused == staleBefore, "the flipped join was counted stale against its connection")
        // The hold's settle is an owed call of the join's answer: settle the fixture before
        // reading the transport (the implicit-order sweep's owed-call delay, #1596).
        let ended = await fixture.settle()
        try #require(ended.isSettled, "the fixture never settled: \(ended)")
        #expect(await transport.mappingHoldsTaken == 1)
        #expect(await transport.mappingHoldsSettled + transport.redundantMappingUndos == 1, "the start's hold wasn't settled once")
        #expect(await transport.lateMappingCommits == 0)
        await keeper.forceShutdown()
    }
}

extension JoinFlipBeforeCommitTests {
    /// r32b (§R16.2.4): a join its commit tick's pass didn't flip (here a held flip) keeps its
    /// end's ordered sync request. Held at `.joinSyncRequested` with the flip's hold lifted, the
    /// request's turn and the next tick's sync phase run in both orders; whichever flips the
    /// joiner, its frames are byte-identical.
    @Test("A held flip's sync request and the next tick's sync phase, in either order, give the joiner the same bytes (r32b)")
    func heldFlipRequestOrderGivesTheSameBytes() async throws {
        let requestFirst = try await heldFlipFrames(requestFirst: true)
        let tickFirst = try await heldFlipFrames(requestFirst: false)
        #expect(requestFirst.count >= 2, "the joiner got its JoinResponse and first sync")
        #expect(requestFirst == tickFirst, "the order changed the joiner's bytes")
    }

    private func heldFlipFrames(requestFirst: Bool) async throws -> [Data] {
        let definition = Land("held-flip-order", using: FlipBeforeCommitState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(definition, initialState: FlipBeforeCommitState(), transport: transport, landID: "held-flip-order")
        let keeper = harness.land.keeper, adapter = harness.adapter
        let session = SessionID("s1"), player = PlayerID("p1")
        let received = FlipBeforeCommitFrames()
        _ = await transport.handleConnection(sessionID: session, connection: FlipBeforeCommitConnection(received: received))
        let generation = try #require(await transport.connectionGeneration(for: session))
        await adapter.setJoinFlipHeldForTesting(true)
        let requested = TestGate()
        defer { requested.open() }
        // Parked: the owed sync request stopped here is at rest for the fixture's settle.
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinSyncRequested, arrival: 1) { await AdapterTestPort(adapter: adapter).parked(on: requested) }.hook)
        let landID = await adapter.landIDForOutbound
        let join = Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID), joinAttempt: 1)
        }
        defer { join.cancel() }
        // The fixture's settle, not the keeper's alone: the join's progress also waits on the
        // adapter's core and the writer, and a keeper-only settle let this loop spend its 8 steps
        // before that work landed (#1626 S1, the settle plan's step 1).
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter, webSocket: transport))
        for _ in 0 ..< 8 where requested.arrivalCount == 0 {
            let settled = await fixture.settle()
            #expect(settled.isSettled, "the fixture never settled: \(settled)")
            if requested.arrivalCount > 0 { break }
            await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
        }
        try #require(await requested.waitForArrivals(1), "the held join's end never requested its sync turn")
        try #require(await adapter.isJoining(session), "control: the held join hadn't flipped")
        await adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
        if requestFirst {
            requested.open()
            try #require(await withinHangBound { _ = await join.result }, "the request's turn never flipped the join")
            await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
        } else {
            await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
            #expect(await !adapter.isJoining(session), "the tick's sync phase didn't flip the join")
            requested.open()
            try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        }
        await adapter.waitForOutboundIdleForTesting()
        _ = await received.second.waitForArrivals(1)
        let frames = await received.frames
        await keeper.forceShutdown()
        return frames
    }
}

@StateNodeBuilder
struct AnsweredBeforeCommitState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var actionsBy: [String: Int] = [:]
}

@Payload
struct AnsweredBeforeCommitResponse: ResponsePayload {
    let count: Int
}

@Payload
struct AnsweredBeforeCommitAction: ActionPayload {
    typealias Response = AnsweredBeforeCommitResponse
}

extension JoinFlipBeforeCommitTests {
    /// #546 B3-3d 1c-2c, a probe of the answer-before-owed-calls order (§R5.4, §R5.5): the
    /// join's caller is answered at its answer's decision, and the hold's commit is owed after.
    /// In that window, held at `.registrationBound` (before `commitMapping`), the joiner's first
    /// action is handled as the bound player's: the session's binding and its sender ticket are
    /// written in the admission's step, and an action is routed by the session, never by the
    /// transport's player mapping. Intended: the mapping only routes `.player` sends, which the
    /// row above pins to after the commit.
    @Test("A joiner's first action between its answer and its hold's commit is handled as the bound player's")
    func firstActionBeforeTheHoldsCommit() async throws {
        let definition = Land("answered-before-commit", using: AnsweredBeforeCommitState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                HandleAction(AnsweredBeforeCommitAction.self) { state, _, ctx in
                    state.actionsBy[ctx.playerID.rawValue, default: 0] += 1
                    return AnsweredBeforeCommitResponse(count: state.actionsBy[ctx.playerID.rawValue] ?? 0)
                }
            }
        }
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(definition, initialState: AnsweredBeforeCommitState(), transport: transport, landID: "answered-before-commit")
        let keeper = harness.land.keeper, adapter = harness.adapter
        let session = SessionID("s1"), player = PlayerID("p1")
        let received = FlipBeforeCommitFrames()
        _ = await transport.handleConnection(sessionID: session, connection: FlipBeforeCommitConnection(received: received))
        let generation = try #require(await transport.connectionGeneration(for: session))
        let bound = TestGate()
        defer { bound.open() }
        // Parked: the owed commit stopped here is at rest for the fixture's settle.
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationBound, arrival: 1) { await AdapterTestPort(adapter: adapter).parked(on: bound) }.hook)
        let replied = HarnessGate()
        keeper.testPort.attach(KeeperHarnessSeams(joinReplied: { if $0 == session { replied.open() } }))
        let landID = await adapter.landIDForOutbound
        let join = Task {
            try await adapter.performJoin( // keeper-entry: allow the join through the real WebSocketTransport, whose mapping hold this row reads
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
        }
        // The fixture's settle, not the keeper's alone: the join's progress also waits on the
        // adapter's core and the writer, and a keeper-only settle let this loop spend its 8 steps
        // before that work landed (#1626 S1, the settle plan's step 1).
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter, webSocket: transport))
        for _ in 0 ..< 8 where !replied.isOpen {
            let settled = await fixture.settle()
            #expect(settled.isSettled, "the fixture never settled: \(settled)")
            if replied.isOpen { break }
            await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
        }
        try #require(await bound.waitForArrivals(1, within: testHangBound), "the answer's owed commit never started")
        // The window: answered, the hold not committed.
        try #require(await withinHangBound { _ = await join.result }, "the caller wasn't answered before the hold's commit")
        #expect(try await join.value?.playerID == player)
        #expect(await transport.mappingRecordForTesting(session, for: player).map { $0.holds == 1 && !$0.active } == true, "control: the hold is still pending")
        // The joiner's first action, in the window.
        let envelope = ActionEnvelope(typeIdentifier: String(describing: AnsweredBeforeCommitAction.self), payload: AnyCodable(AnsweredBeforeCommitAction()))
        await adapter.onMessage(try JSONEncoder().encode(TransportMessage.action(requestID: "first", action: envelope)), from: session)
        // The fixture's settle: the action goes through the adapter's core (#1312 M2) before
        // its turn, so a keeper-only settle could step before it arrived (#1626 b).
        for _ in 0 ..< 8 where (await keeper.currentState().actionsBy[player.rawValue] ?? 0) == 0 {
            let settled = await fixture.settle()
            #expect(settled.isSettled, "the fixture never settled: \(settled)")
            await keeper.stepTickOnce() // keeper-entry: allow steps the action's turn by hand
        }
        #expect(await keeper.currentState().actionsBy == [player.rawValue: 1], "the first action wasn't handled as the bound player's")
        #expect(await transport.mappingRecordForTesting(session, for: player).map { $0.holds == 1 && !$0.active } == true, "control: still before the commit")
        bound.open()
        await keeper.forceShutdown()
    }
}

extension JoinFlipBeforeCommitTests {
    /// #1640 F1 (the second track's probe, kept as a row): a hook installed for another point
    /// (`.joinSyncRequested`, open) doesn't make the owed commit at rest. Held at
    /// `.registrationBound` by a hold that doesn't park, the owed work stays busy, and the
    /// fixture's settle says so instead of answering `.settled` while the commit is pending.
    @Test("an owed commit held by a hold that doesn't park stays busy for the fixture's settle (#1640 F1)")
    func registrationPassthroughRemainsBusy() async throws {
        let definition = Land("passthrough-busy", using: FlipBeforeCommitState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let transport = WebSocketTransport()
        let harness = try await AdapterTestHarness(definition, initialState: FlipBeforeCommitState(), transport: transport, landID: "passthrough-busy")
        let keeper = harness.land.keeper, adapter = harness.adapter
        let session = SessionID("s1"), player = PlayerID("p1")
        _ = await transport.handleConnection(sessionID: session, connection: FlipBeforeCommitConnection(received: FlipBeforeCommitFrames()))
        let generation = try #require(await transport.connectionGeneration(for: session))
        let bound = TestGate()
        defer { bound.open() }
        let requested = TestGate()
        requested.open()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinSyncRequested) { await requested.arrive() }
            .on(.registrationBound, arrival: 1) { await bound.arrive() } // not parked
            .hook)
        let landID = await adapter.landIDForOutbound
        let join = Task {
            try await adapter.performJoin( // keeper-entry: allow the join through the real WebSocketTransport, whose mapping hold this row reads
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
        }
        try #require(await bound.waitForArrivals(1, within: testHangBound), "the owed commit never reached its hold")
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter, webSocket: transport))
        // The bound only ends a wait for an event the gate keeps from coming; it orders nothing.
        #expect(await fixture.settle(within: .milliseconds(300)) == .hung(notIdle: ["join answer's work"]))
        bound.open()
        _ = try await join.value
        let after = await fixture.settle()
        #expect(after.isSettled, "\(after)")
    }
}
