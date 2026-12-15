// Tests/SwiftStateTreeTransportTests/TransportAdapterSyncBackPressureTests.swift
//
// Sync back-pressure: while the adapter's outbound writer still holds a sync cycle element from
// an earlier cycle, a new sync phase is deferred before it plans (dirty flags and
// queued events stay), and runs again once the writer drained. A joiner's firstSync, the debug settle
// and action responses are not held back.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct BackPressureState: StateNodeProtocol {
    @Sync(.broadcast) var stamp: String = "bp-000000"
    init() {}
}

@Payload
struct BackPressureSetAction: ActionPayload {
    typealias Response = BackPressureSetResponse
    let stamp: Int
}

@Payload
struct BackPressureSetResponse: ResponsePayload {
    let ok: Bool
}

@Payload
struct BackPressureEvent: ServerEventPayload {
    let message: String
    init(message: String) {
        self.message = message
    }
}

private func bpMarker(_ n: Int) -> String {
    "bp-" + String(format: "%06d", n)
}

/// Tickless (no periodic sync): a skipped cycle is run again once the writer drained.
private func bpLand(_ id: String) -> LandDefinition<BackPressureState> {
    Land(id, using: BackPressureState.self) {
        ServerEvents { Register(BackPressureEvent.self) }
        Rules {
            HandleAction(BackPressureSetAction.self) { state, action, ctx in
                state.stamp = bpMarker(action.stamp)
                // Tickless: the action asks for a sync (runs only when the keeper has a transport).
                ctx.requestSyncNow()
                return BackPressureSetResponse(ok: true)
            }
        }
    }
}

private func bpEnvConfig() -> TransportEnvConfig {
    TransportEnvConfig(
        enableDirtyTracking: true,
        useSnapshotForSync: true,
        syncStrategy: .delta,
        profilingConfig: nil
    )
}

private func has(_ frames: [Data], _ text: String) -> Int {
    frames.filter { $0.range(of: Data(text.utf8)) != nil }.count
}

private struct BPFixture {
    let keeper: LandKeeper<BackPressureState>
    let adapter: TransportAdapter
    let transport: BlockingTransport
    let session: SessionID
    let client: ClientID
    let player: PlayerID
    /// The attached land's harness (#1333), held so the keeper lives as long as the fixture. Nil
    /// for an unattached adapter, which the harness can't build yet (it always attaches).
    var harness: AdapterTestHarness<BackPressureState>? = nil

    /// The backlog retry is the keeper's writer-drain retry. `keeperDrivesSync`: the keeper's
    /// transport is the adapter, through the adapter harness and its in-turn join (#1333).
    static func make(_ id: String, encoding: TransportEncodingConfig, keeperDrivesSync: Bool = false) async throws -> BPFixture {
        let transport = BlockingTransport()
        let session = SessionID("\(id)-session")
        let client = ClientID("\(id)-client")
        let player = PlayerID("\(id)-player")
        if keeperDrivesSync {
            let harness = try await AdapterTestHarness(
                bpLand(id), initialState: BackPressureState(), transport: transport, landID: id,
                transportEnvConfig: bpEnvConfig(), adapterOptions: AdapterTestOptions(encodingConfig: encoding))
            let joined = try #require(try await harness.join(player.rawValue, session: session.rawValue, client: client.rawValue))
            #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
            let adapter = harness.adapter
            #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "the writer never went idle")
            return BPFixture(
                keeper: harness.land.keeper, adapter: adapter, transport: transport,
                session: session, client: client, player: player, harness: harness)
        }
        let keeper = LandKeeper<BackPressureState>(definition: bpLand(id), initialState: BackPressureState())
        let adapter = TransportAdapter(
            keeper: keeper,
            transport: transport,
            landID: id,
            transportEnvConfig: bpEnvConfig(),
            encodingConfig: encoding
        )
        await transport.setDelegate(adapter)
        await adapter.onConnect(sessionID: session, clientID: client)
        try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: session, clientID: client, playerID: player)
        await adapter.waitForOutboundIdleForTesting()
        return BPFixture(keeper: keeper, adapter: adapter, transport: transport, session: session, client: client, player: player)
    }

    func set(_ stamp: Int) async throws {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: BackPressureSetAction.self),
            payload: AnyCodable(BackPressureSetAction(stamp: stamp))
        )
        _ = try await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
    }

    /// `blockWithCycleInWriter(stamp: blocked)`, then sets `deferred`: the keeper defers a sync
    /// phase behind the writer's element and starts its writer-drain retry, whose wait registers
    /// from a task it starts, during either step (#807). Waits for that one registration, so it
    /// can't be mistaken for a later wait's, and returns the writer's entry count then, which
    /// stays until the writer drains. It is always 1: `retrySyncOnlyTurnAfterWriterDrain` starts
    /// at most one retry per sync binding (its `inTurnDrainRetryBinding` guard), so a second
    /// deferred phase on the same binding adds no wait.
    func blockWithKeeperDrainRetry(blocked: Int, deferred: Int, writer: OutboundWriter) async throws -> Int {
        let retryRegistered = TestGate()
        retryRegistered.open()
        writer.setOnSyncCycleDrainWaitRegisteredForTesting { Task { await retryRegistered.arrive() } }
        try await blockWithCycleInWriter(stamp: blocked)
        try await set(deferred)
        let registered = await retryRegistered.waitForArrivals(1)
        writer.setOnSyncCycleDrainWaitRegisteredForTesting(nil)
        try #require(registered, "the keeper's writer-drain retry never waited for the writer")
        let entries = writer.syncCycleDrainWaitEntriesForTesting
        #expect(entries == 1, "only the keeper's retry waits for the writer")
        return entries
    }

    /// Blocks the transport and runs one cycle whose element then stays in the writer.
    func blockWithCycleInWriter(stamp: Int) async throws {
        transport.block()
        try await set(stamp)
        await adapter.syncNow()
        #expect(await adapter.outboundBacklog().syncCycleElements == 1, "the cycle's element waits in the writer")
    }
}

/// Waits for the settle's task to log its end, bounded by `EventLog`'s own timer: an
/// unstructured task, so the suite's time limit (equal to `testHangBound`) can't cancel it. A
/// guard that ran as a sibling of the settle under that limit was cancelled with the test and
/// never released, and a settle wait that ignores cancellation then hung the run (#984's
/// mutant). Only when the settle never ended: releasing the transport drains the writer, so
/// such a wait returns and the test fails by name. A release after the settle ended would
/// drain the writer, and the entry counts checked after it would race that drain (#807).
private func waitForSettleEnd(_ ended: EventLog, transport: BlockingTransport) async -> Bool {
    let freezeEnded = await ended.waitFor("ended")
    if !freezeEnded { transport.release() }
    return freezeEnded
}

@Suite("TransportAdapter sync back-pressure", .timeLimit(.minutes(2)))
struct TransportAdapterSyncBackPressureTests {
    @Test("a cycle is skipped while an earlier cycle's element is in the writer; flags and events are kept and delivered after the drain")
    func skipsWhileWriterHoldsCycleAndDeliversAfterDrain() async throws {
        let f = try await BPFixture.make("bp-skip", encoding: .messagepack)
        try await f.blockWithCycleInWriter(stamp: 1)

        try await f.set(2)
        await f.adapter.sendEvent(AnyServerEvent(BackPressureEvent(message: "bp-kept-broadcast")), to: .all)
        await f.adapter.sendEvent(AnyServerEvent(BackPressureEvent(message: "bp-kept-targeted")), to: .player(f.player))
        let skippedBefore = await f.adapter.syncSkipCounts().outboundBacklog
        await f.adapter.syncNow()
        await f.adapter.syncNow()
        #expect(await f.adapter.syncSkipCounts().outboundBacklog == skippedBefore + 2, "syncNow and broadcast-only are skipped")
        #expect(await f.adapter.outboundBacklog().syncCycleElements == 1, "a skipped cycle enqueues nothing")
        let pending = await f.adapter.pendingEventCounts()
        #expect(pending.broadcast == 1 && pending.targeted == 1, "queued events stay for the next cycle: \(pending)")
        #expect(has(f.transport.frames(for: f.session), bpMarker(2)) == 0, "stamp 2 is not sent while skipped")

        // The land has no periodic sync: the skipped cycle runs once the writer drained.
        f.transport.release()
        // The deferred cycle is the keeper's requested sync work behind the writer-drain retry:
        // quiescence waits for it, then for the writer's drain.
        #expect(await f.adapter.waitForSyncQuiescenceForTesting(timeout: testHangBound), "the deferred cycle ran")
        let frames = f.transport.frames(for: f.session)
        #expect(has(frames, bpMarker(2)) > 0 && has(frames, "bp-kept-broadcast") > 0 && has(frames, "bp-kept-targeted") > 0, "the deferred cycle delivered stamp 2 and the events")
        #expect(has(frames, bpMarker(1)) >= 1)
        #expect(has(frames, "bp-kept-broadcast") == 1, "the broadcast event is delivered once")
        #expect(has(frames, "bp-kept-targeted") == 1, "the targeted event is delivered once")
        #expect(await f.adapter.pendingEventCounts() == (0, 0))

        // Client == server: the next cycle has nothing left to send (the stamp 2 diff went out).
        let before = f.transport.frames(for: f.session).count
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(f.transport.frames(for: f.session).count == before, "no diff left after the deferred cycle")
        #expect(await f.keeper.currentState().stamp == bpMarker(2))
    }

    @Test("event and response elements in the writer never hold back a state cycle")
    func eventBacklogDoesNotSuppressStateSyncs() async throws {
        let f = try await BPFixture.make("bp-events", encoding: .json)
        // json sends events when emitted: each is its own (non-state) writer element.
        f.transport.block()
        for n in 0..<50 {
            await f.adapter.sendEvent(AnyServerEvent(BackPressureEvent(message: "bp-ev-\(n)")), to: .all)
        }
        #expect(await f.adapter.outboundBacklog().elements > 1)
        #expect(await f.adapter.hasPendingStateElement == false, "only event elements are queued")
        // The keeper runs the action's sync phase in its own turn (in-turn, #1333: the fixture's
        // keeper is bound): that state cycle is queued behind the events, not skipped. A
        // `syncNow` here would find it still queued and skip as redundant, so the row doesn't
        // ask for one.
        let skipsBefore = await f.adapter.syncSkipCounts()
        try await f.set(1)
        #expect(await f.adapter.syncSkipCounts() == skipsBefore, "the state cycle is not skipped")
        #expect(await f.adapter.hasPendingStateElement, "the cycle's element is queued behind the events")
        f.transport.release()
        await f.adapter.waitForOutboundIdleForTesting()

        // A land that emits an event with every state change still gets every state cycle.
        for n in 2...21 {
            await f.adapter.sendEvent(AnyServerEvent(BackPressureEvent(message: "bp-tick-ev-\(n)")), to: .all)
            try await f.set(n)
            await f.adapter.syncNow()
            await f.adapter.waitForOutboundIdleForTesting()
        }
        #expect(await f.adapter.syncSkipCounts() == skipsBefore)
        let frames = f.transport.frames(for: f.session)
        for n in 1...21 {
            #expect(has(frames, bpMarker(n)) >= 1, "stamp \(n) delivered")
        }
    }

    @Test("the debug settle is not skipped: it waits for the writer to drain, then syncs")
    func settleWaitsForDrain() async throws {
        // The settle runs only through the keeper's attached transport (#546 L2d-1): the
        // harness attaches it, before the join.
        let f = try await BPFixture.make("bp-settle", encoding: .json, keeperDrivesSync: true)
        try await f.blockWithCycleInWriter(stamp: 1)
        try await f.set(2)
        // The settle waits behind the held writer: no deadline may fire inside the hold (#928).
        await f.adapter.setDebugFreezeSettleDeadline(freezeWithoutDeadline)
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        let registered = TestGate()
        registered.open()
        let writer = await f.adapter.outboundWriter
        writer.setOnSyncCycleDrainWaitRegisteredForTesting { Task { await registered.arrive() } }
        defer { writer.setOnSyncCycleDrainWaitRegisteredForTesting(nil) }

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await registered.waitForArrivals(1), "the settle never waited for the writer")
        #expect(has(f.transport.frames(for: f.session), bpMarker(2)) == 0, "the settle waits behind the queued cycle")
        let skippedBefore = await f.adapter.syncSkipCounts().outboundBacklog

        f.transport.release()
        let response = try await freeze.value
        #expect(await f.adapter.syncSkipCounts().outboundBacklog == skippedBefore, "the settle is not counted as skipped")
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(has(f.transport.frames(for: f.session), bpMarker(2)) > 0, "the settle cycle delivered stamp 2")
        #expect(await f.adapter.debugResume(freezeToken: response.freezeToken).resumed)
    }

    @Test("the debug settle behind a writer that never drains times out at its deadline and leaves no wait behind")
    func settleTimesOutBehindAStuckWriter() async throws {
        // The settle runs only through the keeper's attached transport (#546 L2d-1): the
        // harness attaches it, before the join.
        let f = try await BPFixture.make("bp-settle-stuck", encoding: .json, keeperDrivesSync: true)
        defer { f.transport.release() }
        let writer = await f.adapter.outboundWriter
        let keeperRetry = try await f.blockWithKeeperDrainRetry(blocked: 1, deferred: 2, writer: writer)
        // The settle's own deadline is what ends the wait; the writer never drains before it.
        await f.adapter.setDebugFreezeSettleDeadline(.milliseconds(100))

        let adapter = f.adapter
        let ended = EventLog()
        let freeze = Task { defer { ended.append("ended") }; return try await adapter.debugFreeze() }
        let freezeEnded = await waitForSettleEnd(ended, transport: f.transport)
        try #require(freezeEnded, "the settle didn't end at its deadline")
        await #expect(throws: DebugFreezeError.settleTimedOut) { _ = try await freeze.value }
        // The writer is still blocked, so the keeper's retry still waits: only the settle's
        // own entry must be gone.
        #expect(writer.syncCycleDrainWaitEntriesForTesting == keeperRetry, "the timed-out wait left its waiter")
        #expect(await f.adapter.isDebugFrozen() == false, "the timed-out freeze was released")
    }

    /// The shared join binds the keeper once (`bindKeeperOnce`): a binding to the adapter it
    /// already has leaves a pending writer-drain retry alone. A repeat attach is refused
    /// (#1522 §5.1): it changes nothing, so the retry stays armed too.
    @Test("the shared join's binding keeps a pending writer-drain retry; a repeat attach is refused and keeps it too", arguments: [false, true])
    func sharedJoinBindingKeepsTheDrainRetry(rebind: Bool) async throws {
        let f = try await BPFixture.make("bp-bind-once", encoding: .json, keeperDrivesSync: true)
        defer { f.transport.release() }
        let writer = await f.adapter.outboundWriter
        _ = try await f.blockWithKeeperDrainRetry(blocked: 1, deferred: 2, writer: writer)
        #expect(await f.adapter.keeperHasRequestedSyncWorkForTesting(), "the retry is armed")
        if rebind {
            let refused = await f.keeper.attachTransport(f.adapter)
            guard case .failure(.alreadyAttached) = refused else {
                Issue.record("the repeat attach wasn't refused: \(refused)"); return
            }
        } else {
            await bindKeeperOnce(f.keeper, to: f.adapter)
        }
        f.transport.release()
        #expect(await f.adapter.waitForSyncQuiescenceForTesting(timeout: testHangBound))
        let delivered = has(f.transport.frames(for: f.session), bpMarker(2)) > 0
        #expect(delivered, "the retry ran after the drain: stamp 2 was sent")
    }

    @Test("a release ends a debug settle waiting behind a writer that never drains: released, at once, and no wait is left behind")
    func releaseEndsTheSettlesWriterWait() async throws {
        // The settle runs only through the keeper's attached transport (#546 L2d-1): the
        // harness attaches it, before the join.
        let f = try await BPFixture.make("bp-settle-released", encoding: .json, keeperDrivesSync: true)
        defer { f.transport.release() }
        let writer = await f.adapter.outboundWriter
        let keeperRetry = try await f.blockWithKeeperDrainRetry(blocked: 1, deferred: 2, writer: writer)
        // Far past the hang bound: only the release can end the wait in time.
        await f.adapter.setDebugFreezeSettleDeadline(.seconds(3600))
        await f.adapter.setDebugFreezeAutoResumeTimeout(.seconds(3600))
        let registered = TestGate()
        registered.open()
        writer.setOnSyncCycleDrainWaitRegisteredForTesting { Task { await registered.arrive() } }
        defer { writer.setOnSyncCycleDrainWaitRegisteredForTesting(nil) }

        let adapter = f.adapter
        let ended = EventLog()
        let freeze = Task { defer { ended.append("ended") }; return try await adapter.debugFreeze() }
        // The keeper's retry registered before the hook was set, so this arrival is the settle's.
        try #require(await registered.waitForArrivals(1), "the settle never waited for the writer")
        let token = await f.adapter.freezeForTesting()?.token ?? ""
        #expect(await f.adapter.debugResume(freezeToken: token).resumed)

        let freezeEnded = await waitForSettleEnd(ended, transport: f.transport)
        try #require(freezeEnded, "the released settle kept waiting for the writer")
        await #expect(throws: DebugFreezeError.released) { _ = try await freeze.value }
        // The writer is still blocked, so the keeper's retry still waits: only the settle's
        // own entry must be gone.
        #expect(writer.syncCycleDrainWaitEntriesForTesting == keeperRetry, "the cancelled wait left its waiter")
        #expect(await f.adapter.isDebugFrozen() == false)
    }

    @Test("tickless land: an action during the backlog gets its response, and its state reaches the client")
    func actionDuringBacklogGetsResponse() async throws {
        let f = try await BPFixture.make("bp-action", encoding: .json, keeperDrivesSync: true)
        f.transport.block()
        try await f.set(1)  // the action requests syncNow: its cycle's element blocks the writer
        // The writer's consumer is inside the transport's held send, with the first cycle's frame.
        await f.transport.awaitHeldSend()
        #expect(has(f.transport.frames(for: f.session), bpMarker(1)) > 0, "the first cycle is in the writer")

        let request = TransportMessage.action(
            requestID: "bp-action-req",
            action: ActionEnvelope(
                typeIdentifier: String(describing: BackPressureSetAction.self),
                payload: AnyCodable(BackPressureSetAction(stamp: 2))
            )
        )
        await f.adapter.onMessage(try JSONEncoder().encode(request), from: f.session)
        #expect(await f.adapter.syncSkipCounts().outboundBacklog >= 1, "the action's sync cycle was skipped")

        f.transport.release()
        // The skipped cycle is the keeper's requested sync work: quiescence waits for it and the drain.
        #expect(await f.adapter.waitForSyncQuiescenceForTesting(timeout: testHangBound), "the deferred cycle ran")
        let delivered = f.transport.frames(for: f.session)
        #expect(has(delivered, "bp-action-req") > 0 && has(delivered, bpMarker(2)) > 0, "the action response and stamp 2 arrived")
        #expect(has(f.transport.frames(for: f.session), "bp-action-req") == 1, "one response")
    }
}
