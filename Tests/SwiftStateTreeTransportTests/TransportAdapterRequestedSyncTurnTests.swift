// Tests/SwiftStateTreeTransportTests/TransportAdapterRequestedSyncTurnTests.swift
//
// Requested sync turns (#546 L2a): on an in-turn adapter, `syncNow()` and the adapter's other
// sync requests are one sync-only turn on the keeper, through the port the keeper is bound to.
// These tests pin the binding (attached transport, or the first requester of a keeper never
// attached), the ticket of a delayed request, the freeze checked before back-pressure, and a
// request on a failed land.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct RequestedSyncTurnState: StateNodeProtocol {
    @Sync(.broadcast) var stamp: Int = 0
    init() {}
}

@Payload
struct RequestedSyncTurnSetAction: ActionPayload {
    typealias Response = RequestedSyncTurnSetResponse
    let stamp: Int
}

@Payload
struct RequestedSyncTurnSetResponse: ResponsePayload {
    let ok: Bool
}

private func requestedSyncTurnLand() -> LandDefinition<RequestedSyncTurnState> {
    Land("requested-sync-turn", using: RequestedSyncTurnState.self) {
        Rules {
            HandleAction(RequestedSyncTurnSetAction.self) { state, action, _ in
                state.stamp = action.stamp
                return RequestedSyncTurnSetResponse(ok: true)
            }
        }
    }
}

private struct RequestedSyncTurnFixture {
    let keeper: LandKeeper<RequestedSyncTurnState>
    let adapter: TransportAdapter
    let transport: BlockingTransport
    let session = SessionID("rst-session")
    let client = ClientID("rst-client")
    let player = PlayerID("rst-player")

    /// `attached`: the keeper gets the adapter as its transport; otherwise it is never attached,
    /// and its first sync request binds it.
    /// `clock`: the adapter core's clock (its flows' delays), the system's unless a test holds it.
    static func make(attached: Bool, clock: any TurnClock = SystemTurnClock()) async throws -> RequestedSyncTurnFixture {
        let transport = BlockingTransport()
        let keeper = LandKeeper<RequestedSyncTurnState>(definition: requestedSyncTurnLand(), initialState: RequestedSyncTurnState())
        let adapter = makeAdapter(keeper: keeper, transport: transport, clock: clock)
        if attached { await keeper.setTransport(adapter) }
        await transport.setDelegate(adapter)
        let f = RequestedSyncTurnFixture(keeper: keeper, adapter: adapter, transport: transport)
        await adapter.onConnect(sessionID: f.session, clientID: f.client)
        try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: f.session, clientID: f.client, playerID: f.player)
        await adapter.waitForOutboundIdleForTesting()
        return f
    }

    static func makeAdapter(
        keeper: LandKeeper<RequestedSyncTurnState>,
        transport: BlockingTransport,
        clock: any TurnClock = SystemTurnClock()
    ) -> TransportAdapter {
        TransportAdapter(
            keeper: keeper,
            transport: transport,
            landID: "requested-sync-turn",
            transportEnvConfig: TransportEnvConfig(
                enableDirtyTracking: true,
                useSnapshotForSync: true,
                syncStrategy: .delta,
                profilingConfig: nil
            ),
            encodingConfig: .json,
            // As the convenience init does: this land's joins don't come through a router.
            joinsThroughRouter: false,
            clock: clock
        )
    }

    func set(_ stamp: Int) async throws {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: RequestedSyncTurnSetAction.self),
            payload: AnyCodable(RequestedSyncTurnSetAction(stamp: stamp))
        )
        _ = try await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
    }
}

@Suite("Requested sync turns (#546 L2a)", .timeLimit(.minutes(1)))
struct TransportAdapterRequestedSyncTurnTests {
    // MARK: The binding

    @Test("a keeper never attached syncs through its first requester only")
    func firstRequesterBindsAnUnattachedKeeper() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: false)
        try await f.set(1)
        #expect(await f.adapter.syncNowReportingOutcome() == .committed(clearDirtyFlags: true))
        // A second in-turn adapter of the same keeper is not its port.
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        #expect(await other.syncNowReportingOutcome() == .skipped)
        #expect(await f.keeper.syncTurnTicket(via: other) == nil)
        // The first one still is.
        #expect(await f.keeper.syncTurnTicket(via: f.adapter) != nil)
    }

    @Test("an attached keeper syncs through its transport only")
    func attachedKeeperRejectsAnotherAdapter() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        #expect(await other.syncNowReportingOutcome() == .skipped)
        try await f.set(1)
        #expect(await f.adapter.syncNowReportingOutcome() == .committed(clearDirtyFlags: true))
    }

    @Test("a ticket taken before the binding changed is stale, also after A → B → A")
    func ticketIsStaleAcrossARebind() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        let ticket = try #require(await f.keeper.syncTurnTicket(via: f.adapter))
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        await f.keeper.setTransport(other)
        await f.keeper.setTransport(f.adapter)
        try await f.set(1)
        #expect(await f.keeper.syncTurnNow(via: f.adapter, reason: .lagTimer, ticket: ticket) == .skipped)
        let fresh = try #require(await f.keeper.syncTurnTicket(via: f.adapter))
        #expect(await f.keeper.syncTurnNow(via: f.adapter, reason: .lagTimer, ticket: fresh) == .committed(clearDirtyFlags: true))
    }

    /// The adapter core's clock is held, so the rebind happens inside the repair's delay: after
    /// its ticket link and before its delay ends. A ticket taken anywhere after the delay (at the
    /// sync link's start, or after its hold: #1229's M5) is current and runs a phase.
    @Test("a behind-commit repair takes its ticket before its delay: a rebind during the delay retires it without a sync phase (#546 B2-1)")
    func repairArmedBeforeARebindRunsNoPhase() async throws {
        let clock = HeldTurnClock()
        let f = try await RequestedSyncTurnFixture.make(attached: true, clock: clock)
        // A change for a sync to carry; the keeper's own requested work for it settles first.
        try await f.set(1)
        await f.adapter.waitForKeeperRequestedSyncWorkForTesting()
        let delayEnds = clock.now + TransportAdapter.syncFailedPlanFollowUpDelay
        await f.adapter.beginBackgroundSyncForTesting()
        // The ticket link returned and the delay's timer is armed: the core sleeps until it ends.
        #expect(await clock.waitForSleep(until: delayEnds), "the repair's delay was never armed")
        // A → B → A inside the delay: the repair's ticket is stale; a ticket taken now is current.
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        await f.keeper.setTransport(other)
        await f.keeper.setTransport(f.adapter)
        try await f.set(2)
        await f.adapter.waitForKeeperRequestedSyncWorkForTesting()
        let phasesBefore = await f.adapter.syncPhasesEnteredForTesting
        clock.advance(to: delayEnds)
        await f.adapter.waitForBackgroundSyncsForTesting()
        #expect(await f.adapter.hasLiveBackgroundSyncs == false, "the repair didn't retire")
        #expect(await f.adapter.syncPhasesEnteredForTesting == phasesBefore, "the repair ran a phase under a ticket taken after the rebind")
    }

    @Test("attaching another port abandons the older binding's writer-drain retry, and the current binding's own retry delivers its sync")
    func rebindAbandonsTheOlderBindingsRetry() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        // A defers with its writer held: its retry waits on A's writer.
        await f.adapter.setWriterBackPressureOverrideForTesting { true }
        try await f.set(1)
        #expect(await f.adapter.syncNowReportingOutcome() == .deferredBackPressure)
        let bindingA = await f.keeper.syncBindingForTesting
        #expect(await f.keeper.inTurnDrainRetryBindingForTesting == bindingA)

        // B is bound and joins a player of its own.
        let transportB = BlockingTransport()
        let b = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: transportB)
        await transportB.setDelegate(b)
        await f.keeper.setTransport(b)
        // The attach rebinds, and the core abandons A's retry that waits on A's writer (K2-2
        // commit 3c): it retires without a turn while A's writer is still held.
        let keeper = f.keeper
        #expect(await withinHangBound { await keeper.waitForRequestedSyncTurnsForTesting(atMost: 0) }, "A's retry outlived the rebind")
        #expect(await f.keeper.inTurnDrainRetryBindingForTesting == nil)
        let sessionB = SessionID("rst-session-b")
        await b.onConnect(sessionID: sessionB, clientID: ClientID("rst-client-b"))
        try await simulateRouterJoin(
            adapter: b, keeper: f.keeper, sessionID: sessionB, clientID: ClientID("rst-client-b"), playerID: PlayerID("rst-player-b")
        )
        await b.waitForOutboundIdleForTesting()

        // B defers too: B arms its own retry.
        await b.setWriterBackPressureOverrideForTesting { true }
        try await f.set(2)
        #expect(await b.syncNowReportingOutcome() == .deferredBackPressure)
        let bindingB = await f.keeper.syncBindingForTesting
        #expect(bindingB != bindingA)
        #expect(await f.keeper.inTurnDrainRetryBindingForTesting == bindingB, "B's retry is armed")

        // B's writer drains while A's is still held: B's retry runs, delivers stamp 2 and retires.
        // The count starts above zero, so the wait below sees B's retry retire, not an empty start.
        #expect(await f.keeper.hasRequestedSyncWorkForTesting, "B's retry is open before the drain")
        await b.setWriterBackPressureOverrideForTesting(nil)
        let bRetired = await withinHangBound { await keeper.waitForRequestedSyncTurnsForTesting(atMost: 0) }
        #expect(bRetired, "B's retry never retired")
        guard bRetired else {
            await f.adapter.setWriterBackPressureOverrideForTesting(nil)
            return
        }
        await b.waitForOutboundIdleForTesting()
        #expect(
            transportB.frames(for: sessionB).contains { String(decoding: $0, as: UTF8.self).contains(#"stamp","value":2"#) },
            "B's deferred sync was delivered by B's retry: \(transportB.frames(for: sessionB).map { String(decoding: $0, as: UTF8.self) })"
        )

        // Then A's writer drains: nothing is left to retire, and no retry is armed.
        await f.adapter.setWriterBackPressureOverrideForTesting(nil)
        #expect(await !f.adapter.keeperHasRequestedSyncWorkForTesting())
        #expect(await f.keeper.inTurnDrainRetryBindingForTesting == nil)
    }

    // MARK: The freeze before back-pressure

    @Test("frozen with the writer backed up: the phase leaves its sync to the resume, not to the drain retry")
    func freezeIsCheckedBeforeBackPressure() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        // Inputs wait while frozen: the change goes in first (the settle then sends it).
        try await f.set(1)
        let token = try await f.adapter.debugFreeze().freezeToken
        await f.adapter.setWriterBackPressureOverrideForTesting { true }
        let backlogBefore = await f.adapter.syncSkipCounts().outboundBacklog
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped)
        #expect(await f.adapter.syncSkipCounts().outboundBacklog == backlogBefore, "not counted as a backlog skip")
        #expect(await f.adapter.debugFreezeState.deferredSyncNow, "the resume owns the sync")
        #expect(await !f.adapter.keeperHasRequestedSyncWorkForTesting(), "no writer-drain retry was armed")

        await f.adapter.setWriterBackPressureOverrideForTesting(nil)
        let resumesBefore = await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0]
        _ = await f.adapter.debugResume(freezeToken: token)
        let resumeAdapter = f.adapter
        #expect(await withinHangBound { await resumeAdapter.waitForBackgroundSyncsForTesting() }, "the resume's sync never finished")
        #expect(await f.adapter.debugFreezeState.deferredSyncNow == false, "the resume ran the deferred sync")
        // The resume requested its turn: the flag alone is cleared before it requests. (The
        // settle already sent stamp 1, and inputs wait while frozen, so no frame tells them apart.)
        #expect(await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0] == resumesBefore + 1)
    }

    // MARK: A failed land

    @Test("a land that fails with a writer-drain retry armed ends the retry's wait and retires it")
    func teardownEndsAnArmedRetry() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        // A real held sync element: the transport's send blocks, so the writer can't drain it.
        f.transport.block()
        defer { f.transport.release() }
        try await f.set(1)
        #expect(await f.adapter.syncNowReportingOutcome() == .committed(clearDirtyFlags: true), "its frame is the held element")
        try await f.set(2)
        #expect(await f.adapter.syncNowReportingOutcome() == .deferredBackPressure)
        #expect(await f.adapter.keeperHasRequestedSyncWorkForTesting(), "the retry is armed")
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        // The send is still held: only the teardown, which gives up on the writer's consumer and
        // releases its drain waiters, can end the retry's wait. It then retires without a turn.
        let adapter = f.adapter
        #expect(await withinHangBound { await adapter.waitForKeeperRequestedSyncWorkForTesting() }, "the teardown didn't end the retry's wait")
        #expect(await !f.adapter.keeperHasRequestedSyncWorkForTesting())
        #expect(await f.keeper.inTurnDrainRetryBindingForTesting == nil)
    }

    @Test("a keeper never attached closes its bound adapter's output when the land fails; later requests retire")
    func failureReachesTheBoundRequester() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: false)
        #expect(await f.adapter.syncNowReportingOutcome() != .skipped, "the first request binds the keeper")
        #expect(!f.adapter.outputGate.isClosed)
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        #expect(f.adapter.outputGate.isClosed, "the failure closed the bound adapter's output")
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped)
        let failedAdapter = f.adapter
        #expect(await withinHangBound { await failedAdapter.waitForBackgroundSyncsForTesting() }, "a background sync never finished")
        #expect(await !f.adapter.keeperHasRequestedSyncWorkForTesting())
    }
}

/// The adapter core's clock, held: `now` moves only by `advance(to:)`, and a sleep returns once
/// `now` reaches its instant. Each sleep is logged, so a test waits for a timer to be armed
/// instead of timing it.
private final class HeldTurnClock: TurnClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = TurnInstant(nanoseconds: 1_000_000_000)
    private var sleepers: [(instant: TurnInstant, resume: CheckedContinuation<Void, Never>)] = []
    private let sleeps = EventLog()

    var now: TurnInstant { lock.withLock { current } }

    func sleep(until instant: TurnInstant) async {
        sleeps.append("\(instant.nanoseconds)")
        // A cancelled sleep may return at once (`TurnClock`); the core then sleeps again.
        guard !Task.isCancelled else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready: Bool = lock.withLock {
                if current >= instant { return true }
                sleepers.append((instant, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// Moves `now` to `instant` and wakes the sleeps it reached.
    func advance(to instant: TurnInstant) {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            current = instant
            let due = sleepers.filter { $0.instant <= instant }
            sleepers.removeAll { $0.instant <= instant }
            return due.map(\.resume)
        }
        woken.forEach { $0.resume() }
    }

    /// Returns `true` once a sleep until `instant` began, `false` at the hang bound.
    func waitForSleep(until instant: TurnInstant) async -> Bool {
        let wanted = "\(instant.nanoseconds)"
        return await sleeps.waitFor { $0.contains(wanted) }
    }
}
