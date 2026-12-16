// Tests/SwiftStateTreeTransportTests/TransportAdapterRequestedSyncTurnTests.swift
//
// Requested sync turns (#546 L2a): on an in-turn adapter, `syncNow()` and the adapter's other
// sync requests are one sync-only turn on the keeper, through the port the keeper is bound to.
// These tests pin the binding to the attached transport, the ticket of a delayed request, the freeze checked before back-pressure, and a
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
    /// and refuses its sync requests (#1522).
    /// `clock`: the adapter core's clock (its flows' delays), the system's unless a test holds it.
    static func make(attached: Bool, clock: any TurnClock = SystemTurnClock()) async throws -> RequestedSyncTurnFixture {
        let transport = BlockingTransport()
        let keeper = LandKeeper<RequestedSyncTurnState>(definition: requestedSyncTurnLand(), initialState: RequestedSyncTurnState())
        let adapter = makeAdapter(keeper: keeper, transport: transport, clock: clock)
        if attached { _ = await keeper.attachTransport(adapter) }
        await transport.setDelegate(adapter)
        let f = RequestedSyncTurnFixture(keeper: keeper, adapter: adapter, transport: transport)
        await adapter.onConnect(sessionID: f.session, clientID: f.client)
        if attached {
            try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: f.session, clientID: f.client, playerID: f.player)
        } else {
            _ = try await keeper.join( // keeper-entry: allow the sync request requires an unattached keeper
                session: PlayerSession(playerID: f.player.rawValue, isVerified: true),
                clientID: f.client, sessionID: f.session, services: LandServices()
            )
        }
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

@Suite("Requested sync turns (#546 L2a)", .timeLimit(.minutes(2)))
struct TransportAdapterRequestedSyncTurnTests {
    // MARK: The binding

    @Test("#1522 R9: an unattached keeper refuses sync requests; after the attach only the attachment's holder is accepted")
    func unattachedKeeperRefusesSyncRequests() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: false)
        try await f.set(1)
        let phasesBefore = await f.adapter.syncPhasesEnteredForTesting
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped, "an unattached keeper refuses")
        #expect(await f.adapter.keeperSyncTurnTicket() == nil)
        #expect(await f.adapter.syncPhasesEnteredForTesting == phasesBefore, "no phase ran")
        #expect(await f.adapter.keeperAttachment == nil)
        // The attach hands the adapter its attachment; its requests run from then on.
        let attached = await f.keeper.attachTransport(f.adapter)
        guard case .success = attached else { Issue.record("the attach: \(attached)"); return }
        let session = SessionID("attached-session"), client = ClientID("attached-client")
        await f.adapter.onConnect(sessionID: session, clientID: client)
        try await simulateRouterJoin(
            adapter: f.adapter, keeper: f.keeper, sessionID: session, clientID: client, playerID: PlayerID("attached-player")
        )
        await f.adapter.waitForOutboundIdleForTesting()
        // The first sync may have cleared stamp 1. Only the requested turn can clear stamp 2.
        try await f.set(2)
        #expect(await f.keeper.currentState().getDirtyFields().contains("stamp"))
        let phases = await f.adapter.syncPhasesEnteredForTesting
        #expect(await f.adapter.syncNowReportingOutcome() == .committed(clearDirtyFlags: true))
        #expect(await f.adapter.syncPhasesEnteredForTesting == phases + 1)
        #expect(await !f.keeper.currentState().getDirtyFields().contains("stamp"))
        // A second adapter of the same keeper holds no attachment: still refused.
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        #expect(await other.syncNowReportingOutcome() == .skipped)
        #expect(await other.keeperSyncTurnTicket() == nil)
    }

    @Test("#1522 R5: right after the attach the adapter holds a current attachment and its request runs; after a detach its next request is skipped with no phase")
    func attachmentReachesTheAdapter() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        let held = try #require(await f.adapter.keeperAttachment, "stored before attachTransport returned")
        #expect(await f.keeper.attachmentForTesting == held, "the adapter's attachment is the keeper's current one")
        try await f.set(1)
        #expect(await f.adapter.syncNowReportingOutcome() == .committed(clearDirtyFlags: true))
        await f.keeper.detachTransport()
        try await f.set(2)
        let phasesBefore = await f.adapter.syncPhasesEnteredForTesting
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped, "the detach retired the attachment")
        #expect(await f.adapter.syncPhasesEnteredForTesting == phasesBefore, "no phase after the detach")
    }

    @Test("an attached keeper syncs through its transport only")
    func attachedKeeperRejectsAnotherAdapter() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        #expect(await other.syncNowReportingOutcome() == .skipped)
        try await f.set(1)
        #expect(await f.adapter.syncNowReportingOutcome() == .committed(clearDirtyFlags: true))
    }

    @Test("#1522 §5.1: a second adapter's attach is refused .alreadyAttached; A's ticket stays current")
    func ticketSurvivesARefusedAttach() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        let ticket = try #require(await f.keeper.syncTurnTicket(attachment: f.keeper.attachmentForTesting))
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        let refused = await f.keeper.attachTransport(other)
        guard case .failure(.alreadyAttached) = refused else { Issue.record("B's attach: \(refused)"); return }
        #expect(await other.keeperAttachment == nil, "the refused adapter got no attachment")
        try await f.set(1)
        #expect(await f.keeper.syncTurnNow(attachment: f.keeper.attachmentForTesting, reason: .lagTimer, ticket: ticket) == .committed(clearDirtyFlags: true))
    }

    /// The adapter core's clock is held, so the rebind happens inside the repair's delay: after
    /// its ticket link and before its delay ends. A ticket taken anywhere after the delay (at the
    /// sync link's start, or after its hold: #1229's M5) is current and runs a phase.
    @Test("a behind-commit repair takes its ticket before its delay: an attach refused during the delay changes nothing, and the repair runs its phase through A (#546 B2-1; #1522 §5.1)")
    func repairArmedBeforeARefusedAttachRunsItsPhase() async throws {
        let clock = HeldTurnClock()
        let f = try await RequestedSyncTurnFixture.make(attached: true, clock: clock)
        // A change for a sync to carry; the keeper's own requested work for it settles first.
        try await f.set(1)
        #expect(await withinHangBound { await f.adapter.waitForKeeperRequestedSyncWorkForTesting() }, "the keeper's requested sync work never settled")
        let delayEnds = clock.now + TransportAdapter.syncFailedPlanFollowUpDelay
        await f.adapter.beginBackgroundSyncForTesting()
        // The ticket link returned and the delay's timer is armed: the core sleeps until it ends.
        #expect(await clock.waitForSleep(until: delayEnds), "the repair's delay was never armed")
        // B's attach inside the delay is refused: the binding doesn't move, so the repair's
        // ticket stays current.
        let other = RequestedSyncTurnFixture.makeAdapter(keeper: f.keeper, transport: BlockingTransport())
        let refused = await f.keeper.attachTransport(other)
        guard case .failure(.alreadyAttached) = refused else { Issue.record("B's attach: \(refused)"); return }
        try await f.set(2)
        #expect(await withinHangBound { await f.adapter.waitForKeeperRequestedSyncWorkForTesting() }, "the keeper's requested sync work never settled")
        let phasesBefore = await f.adapter.syncPhasesEnteredForTesting
        clock.advance(to: delayEnds)
        #expect(await withinHangBound { await f.adapter.waitForBackgroundSyncsForTesting() }, "the repair's background sync never finished")
        #expect(await f.adapter.hasLiveBackgroundSyncs == false, "the repair didn't retire")
        #expect(await f.adapter.syncPhasesEnteredForTesting > phasesBefore, "the repair ran its phase through A")
    }

    /// f6 (#1312 M4): the repair path of P3's four. The repair's delay is held on the core's
    /// clock while the land freezes; when it ends, the repair's phase runs while frozen.
    @Test("f6 (#1312 M4): a behind-commit repair whose phase runs while frozen leaves its sync to the resume and ends nothing; the resume runs it")
    func repairWhileFrozenDefersToTheResume() async throws {
        let clock = HeldTurnClock()
        let f = try await RequestedSyncTurnFixture.make(attached: true, clock: clock)
        try await f.set(1)
        #expect(await withinHangBound { await f.adapter.waitForKeeperRequestedSyncWorkForTesting() }, "the keeper's requested sync work never settled")
        let delayEnds = clock.now + TransportAdapter.syncFailedPlanFollowUpDelay
        await f.adapter.beginBackgroundSyncForTesting()
        #expect(await clock.waitForSleep(until: delayEnds), "the repair's delay was never armed")
        let token = try await f.adapter.debugFreeze().freezeToken
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow != true, "a sync was deferred before the repair's phase")
        let repairsBefore = await f.keeper.requestedSyncTurnsForTesting[.behindCommitRepair, default: 0]

        clock.advance(to: delayEnds)
        #expect(await withinHangBound { await f.adapter.waitForBackgroundSyncsForTesting() }, "the repair's background sync never finished")
        #expect(await f.keeper.requestedSyncTurnsForTesting[.behindCommitRepair, default: 0] == repairsBefore + 1, "the repair didn't request its phase")
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the repair's phase didn't leave its sync to the resume")
        #expect(f.keeper.failure == nil, "the repair's deferral ended the land")

        let resumesBefore = await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0]
        _ = await f.adapter.debugResume(freezeToken: token)
        let resumeAdapter = f.adapter
        #expect(await withinHangBound { await resumeAdapter.waitForBackgroundSyncsForTesting() }, "the resume's sync never finished")
        #expect(await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0] == resumesBefore + 1, "the resume didn't run the deferred sync")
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
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the resume owns the sync")
        #expect(await !f.adapter.keeperHasRequestedSyncWorkForTesting(), "no writer-drain retry was armed")

        await f.adapter.setWriterBackPressureOverrideForTesting(nil)
        let resumesBefore = await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0]
        _ = await f.adapter.debugResume(freezeToken: token)
        let resumeAdapter = f.adapter
        #expect(await withinHangBound { await resumeAdapter.waitForBackgroundSyncsForTesting() }, "the resume's sync never finished")
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow != true, "the resume ran the deferred sync")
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

    @Test("a land failure closes the attached adapter's output; later requests retire (#1522 §5.1: the fixture attaches)")
    func failureReachesTheAttachedAdapter() async throws {
        let f = try await RequestedSyncTurnFixture.make(attached: true)
        #expect(await f.adapter.syncNowReportingOutcome() != .skipped, "the attached adapter syncs")
        #expect(!f.adapter.outputGate.isClosed)
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        #expect(f.adapter.outputGate.isClosed, "the failure closed the attached adapter's output")
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped)
        let failedAdapter = f.adapter
        #expect(await withinHangBound { await failedAdapter.waitForBackgroundSyncsForTesting() }, "a background sync never finished")
        #expect(await !f.adapter.keeperHasRequestedSyncWorkForTesting())
    }
}
