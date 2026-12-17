// A closed output gate stops every frame of the land (#696), and a failure found outside a keeper
// turn reaches the keeper's next step before anything of that step goes out (#704). The callers
// of a turn that ends the land get `landClosed` (#704, #716).
//
// Every test forces its interleaving with a hold point (`.failureSubmit` between an adapter's
// note and its submit, `.landFailedTeardown` between `failLand` and `landDidFail`), never timing.

import Foundation
import Testing
import SwiftStateTurns
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

// MARK: - Fixtures

/// Counts one label of the keeper's in-turn probe, so a test waits for that point instead of
/// polling state. The probe runs synchronously on the keeper at the point it names. Backed by an
/// `EventLog`, so a wait ends with `false` at the hang bound on its own instead of hanging past a
/// `withinHangBound` that can't cancel it (Review on #1089, #1090).
final class ClosedGateProbeCounter: @unchecked Sendable {
    private let label: String
    private let log = EventLog()

    init(label: String) { self.label = label }

    var probe: @Sendable (String) -> Void { { [self] seen in if seen == label { log.append(seen) } } }

    /// How many times the label was seen so far.
    var seen: Int { log.events.count }

    /// Returns `true` once the label was seen `count` times, `false` at `testHangBound`.
    func wait(count target: Int) async -> Bool {
        await log.waitFor { $0.count >= target }
    }
}

/// Lets only the first arrival at a hold wait for `gate`; later arrivals pass.
final class FirstArrivalOnly: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived = 0
    func isFirst() -> Bool { lock.withLock { arrived += 1; return arrived == 1 } }
}

/// Thrown by a sync plan that a test expects never to run.
struct ClosedGatePhaseRan: Error {}

@Payload
struct ClosedGateOkAction: ActionPayload {
    typealias Response = ClosedGateOkReply
    let amount: Int
}

@Payload
struct ClosedGateOkReply: ResponsePayload {
    let ok: Bool
}

/// A tickless land with two actions: `UnencodableResponseAction`, whose answer doesn't encode,
/// and `ClosedGateOkAction`, which answers normally and requests a sync.
func makeClosedGateLand() -> LandDefinition<UntypedPayloadState> {
    Land("closed-gate", using: UntypedPayloadState.self) {
        ServerEvents { Register(UntypedPayloadTypedEvent.self) }
        Rules {
            unencodableResponseHandler()
            HandleAction(ClosedGateOkAction.self) {
                state, action, ctx in
                state.round += action.amount
                ctx.requestSyncNow()
                return ClosedGateOkReply(ok: true)
            }
        }
    }
}

/// A one-shot body an action handler runs (S-A), and a count of the sync phases planned.
final class ClosedGateHandlerReentry: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?
    private var phases = 0
    func arm(_ body: @escaping @Sendable () -> Void) { lock.withLock { self.body = body } }
    func fire() {
        let body = lock.withLock { () -> (@Sendable () -> Void)? in defer { self.body = nil }; return self.body }
        body?()
    }
    func notePhase() { lock.withLock { phases += 1 } }
    var phaseCount: Int { lock.withLock { phases } }
}

/// The tickless closed-gate land whose action handler runs `reentry`'s armed body first.
func makeClosedGateReentryLand(_ reentry: ClosedGateHandlerReentry) -> LandDefinition<UntypedPayloadState> {
    Land("closed-gate-reentry", using: UntypedPayloadState.self) {
        Rules {
            HandleAction(ClosedGateOkAction.self) {
                state, action, ctx in
                reentry.fire()
                state.round += action.amount
                ctx.requestSyncNow()
                return ClosedGateOkReply(ok: true)
            }
        }
    }
}

/// The failure another closer notes in a test.
let notedFailure = LandFailure(
    kind: .responseEncode, detail: "another closer", position: LandFailurePosition(stage: .actionResponse))

/// A tick land (hourly) with `HooksPingAction`, whose resolver makes each ping a pending job:
/// the adapter answers it from a response task, through `.actionResponse`.
func makeClosedGatePendingLand() -> LandDefinition<UntypedPayloadState> {
    Land("closed-gate-pending", using: UntypedPayloadState.self) {
        Rules {
            HandleAction(HooksPingAction.self).prepare { _, _, _ in HooksPingResolver() } apply: {
                _, action, _, _ in
                HooksPingResponse(tag: action.tag)
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

/// A tick land (hourly, so its loop never fires in a test) whose tick handler emits an event and
/// writes the state, so a test can see whether that tick's handler ran.
func makeClosedGateTickLand() -> LandDefinition<UntypedPayloadState> {
    Land("closed-gate-tick", using: UntypedPayloadState.self) {
        ServerEvents { Register(UntypedPayloadTypedEvent.self) }
        Rules {}
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                if isJoinTick(ctx) { return }
                state.round += 1
                ctx.emitEvent(UntypedPayloadTypedEvent(hp: 9), to: .all)
            }
        }
    }
}

extension UntypedPayloadLand {
    /// Sends one `ClosedGateOkAction` from the session, as a client frame.
    func sendOkAction(requestID: String, amount: Int = 1) async throws {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: ClosedGateOkAction.self),
            payload: AnyCodable(ClosedGateOkAction(amount: amount))
        )
        let frame = try encoding.config.makeCodec().encode(TransportMessage.action(requestID: requestID, action: envelope))
        await adapter.onMessage(frame, from: Self.session)
    }

    /// Calls the keeper with one `ClosedGateOkAction` directly, so the test sees its caller's outcome.
    func okActionThroughKeeper(amount: Int = 1) async throws -> AnyCodable {
        try await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: String(describing: ClosedGateOkAction.self),
                           payload: AnyCodable(ClosedGateOkAction(amount: amount))),
            playerID: Self.player, clientID: ClientID("c1"), sessionID: Self.session
        )
    }
}

/// Starts `fail` and returns once it holds at `.failureSubmit`: the adapter has closed the gate
/// and noted the failure, and the keeper hasn't been sent it yet. `submit.open()` releases it.
/// `holds`: other adapter holds to install with it.
func holdAtFailureSubmit(
    _ land: UntypedPayloadLand,
    _ label: String,
    holds: HoldRegistry<TransportAdapterHoldPoint> = HoldRegistry(),
    fail: @escaping @Sendable () async throws -> Void
) async throws -> (TestGate, Task<Void, any Error>) {
    let submit = TestGate()
    await land.adapter.installHolds(holds.on(.failureSubmit) { await submit.arrive() }.hook)
    let failing = Task { try await fail() }
    guard await submit.waitForArrivals(1) else {
        submit.open()
        throw HeldFailureNeverArrived(label: label)
    }
    #expect(land.adapter.outputGate.isClosed, "\(label): the gate closed")
    #expect(land.keeper.pendingFailureForTesting != nil, "\(label): the failure is noted on the keeper")
    return (submit, failing)
}

/// The failure never reached its submit hold.
struct HeldFailureNeverArrived: Error, CustomStringConvertible {
    let label: String
    var description: String { "\(label): the failure never held before its submit" }
}

/// Holds the keeper's own check of a noted failure (`.landFailureCheck`, #1498). The note posts
/// mail whose check ends an idle land by itself, with no submit and no other step (#1610): a row
/// that needs the land not yet failed while it acts holds the check, and hands the gate to
/// `releaseAndDrain`, which opens it once the submit has returned.
func holdTheNotedFailureCheck(_ land: UntypedPayloadLand) async -> TestGate {
    let check = TestGate()
    await land.keeper.installHolds { point in if point == .landFailureCheck { await check.arrive() } }
    return check
}

/// Releases the hold and waits for the land to end. `check`: the keeper's held check
/// (`holdTheNotedFailureCheck`), opened once the submit has returned, so the submit ends the land.
func releaseAndDrain(_ land: UntypedPayloadLand, _ submit: TestGate, _ failing: Task<Void, any Error>, check: TestGate? = nil) async throws {
    submit.open()
    // Bounded (Review r2 on #1092): a drain that never ends fails here, not at the suite limit.
    try #require(await withinHangBound { _ = await failing.result }, "the held failure never returned")
    check?.open()
    try await failing.value
    await land.adapter.installHolds(nil)
    try #require(await land.keeper.waitForFailureForTesting(), "the land never failed")
    try #require(await withinHangBound { await land.keeper.waitUntilDrained() }, "the land never drained")
}

// MARK: - Tests

@Suite("A closed gate stops every frame, and the keeper sees a failure noted outside a turn (#696, #704)", .serialized, .timeLimit(.minutes(2)))
struct ClosedGatePendingFailureTests {
    /// Which of two legal orders the row stages (#1610): the noted failure's own keeper check
    /// ends the land and closes its sessions (`closeSessionsForLandFailure`) whether or not B
    /// has arrived, so B's frame meets either the gate (its error is dropped there) or the
    /// adapter's intake after the close (the frame is dropped there). Either way nothing of B's
    /// goes out. The close is held at `.landFailureClose` so each order is the one the row says.
    enum BArrives: String, CaseIterable, CustomTestStringConvertible, Sendable {
        case beforeTheClose, afterTheClose
        var testDescription: String { rawValue }
    }

    @Test("an answer completed after another answer's failure closed the gate doesn't reach the transport (#696, #1610)", arguments: UntypedPayloadEncoding.allCases, BArrives.allCases)
    func replyAfterAdapterCloseIsDropped(encoding: UntypedPayloadEncoding, order: BArrives) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: encoding)
        await land.adapter.waitForOutboundIdleForTesting()
        let close = TestGate()
        let (submit, failing) = try await holdAtFailureSubmit(
            land, "\(encoding)", holds: HoldRegistry().on(.landFailureClose) { await close.arrive() }
        ) {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so neither hold outlives the test.
        defer { submit.open(); close.open() }
        if order == .afterTheClose {
            // The failure's check ends the land on its own; let its close run to the end.
            #expect(await close.waitForArrivals(1), "\(encoding): the land failure's close never started")
            close.open()
            try #require(await withinHangBound { await land.keeper.waitUntilDrained() }, "\(encoding): the land never drained")
            #expect(await land.transport.closes == [SessionClose.Code.landFailed], "\(encoding): the 4016 close before B")
        }
        let sentBefore = await land.transport.sends
        let droppedBefore = await land.adapter.framesDroppedLandFailed
        let intakeDroppedBefore = await land.adapter.inboundDroppedForJoiningSessions
        try await land.sendOkAction(requestID: "b")
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore, "\(encoding), \(order): B's reply doesn't go out")
        switch order {
        case .beforeTheClose:
            #expect(await land.adapter.framesDroppedLandFailed == droppedBefore + 1, "\(encoding): the gate counted the drop")
            #expect(await land.adapter.inboundDroppedForJoiningSessions == intakeDroppedBefore, "\(encoding): B reached the gate, not a closed intake")
            #expect(await land.transport.closes.isEmpty, "\(encoding): the close is still held")
            close.open()
        case .afterTheClose:
            #expect(await land.adapter.inboundDroppedForJoiningSessions == intakeDroppedBefore + 1, "\(encoding): the closed intake dropped B's frame")
            #expect(await land.adapter.framesDroppedLandFailed == droppedBefore, "\(encoding): nothing of B's reached the gate")
        }
        try await releaseAndDrain(land, submit, failing)
        #expect(land.keeper.failure?.kind == .responseEncode, "\(encoding): A's failure is the cause")
        #expect(await land.transport.closes == [SessionClose.Code.landFailed], "\(encoding): the 4016 close still goes out")
    }

    @Test("an action sent between the keeper's failLand and its teardown gets no error reply (#696)")
    func errorReplyInTheTeardownWindowIsDropped() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let teardown = TestGate()
        await land.keeper.installHolds(HoldRegistry.at(.landFailedTeardown) { await teardown.arrive() })
        await land.keeper.failLandForTesting(LandFailure(
            kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        try #require(await teardown.waitForArrivals(1), "the teardown holds")
        let sentBefore = await land.transport.sends
        try await land.sendOkAction(requestID: "late")
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore, "the refusal's error reply doesn't go out")
        teardown.open()
        await land.keeper.installHolds(nil)
        await land.keeper.waitUntilDrained()
        #expect(await land.transport.closes == [SessionClose.Code.landFailed], "the 4016 close still goes out")
    }

    @Test("a turn after a noted answer failure ends the land with it: its caller gets landClosed and no sync phase runs (#704)", arguments: UntypedPayloadEncoding.allCases)
    func turnAfterTheNoteEndsTheLand(encoding: UntypedPayloadEncoding) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: encoding)
        await land.adapter.waitForOutboundIdleForTesting()
        // A sync phase that ran would throw, and report `syncPlan` as the first cause.
        await land.adapter.setSyncPlanFaultForTesting { throw ClosedGatePhaseRan() }
        let (submit, failing) = try await holdAtFailureSubmit(land, "\(encoding)") {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so the held failure never outlives the test.
        defer { submit.open() }
        // B's step takes A's noted failure in its prologue (#1425), before B's handler: the land
        // fails between passes, and B's caller gets landClosed.
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.okActionThroughKeeper() }
        #expect(land.keeper.failure?.kind == .responseEncode, "\(encoding): A's failure, not a sync phase's: \(String(describing: land.keeper.failure))")
        #expect(land.keeper.failure?.position.stage == .actionResponse, "\(encoding)")
        // Between passes, the failure ended no pass's inputs: replay runs the last committed pass
        // whole and stops after it (#535 D9).
        // This land doesn't count passes (it doesn't record), so the position names none.
        #expect(land.keeper.failure?.position.endsInputs == nil, "\(encoding): the land failed between passes")
        #expect(land.keeper.failure?.position.pass == nil, "\(encoding)")
        #expect(land.keeper.failure?.position.tickId == nil, "\(encoding)")
        // A's handler wrote 1; B's would have made it 2.
        #expect(await land.keeper.currentState().round == 1, "\(encoding): B's handler never ran")
        try await releaseAndDrain(land, submit, failing)
        #expect(land.keeper.failure?.kind == .responseEncode, "\(encoding): the first cause stays after the submit")
    }

    @Test("a sendEvent whose event doesn't encode notes its failure: the next turn ends the land with eventEncode (#704)")
    func sendEventNotesItsFailure() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        await land.adapter.setSyncPlanFaultForTesting { throw ClosedGatePhaseRan() }
        let event = AnyServerEvent(type: "Untyped", payload: UntypedPayloadKind.dictionary.payload)
        let (submit, failing) = try await holdAtFailureSubmit(land, "sendEvent") {
            await land.adapter.sendEvent(event, to: .all)
        }
        // Released on an early exit too, so the held failure never outlives the test.
        defer { submit.open() }
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.okActionThroughKeeper() }
        #expect(land.keeper.failure?.kind == .eventEncode, "\(String(describing: land.keeper.failure))")
        try await releaseAndDrain(land, submit, failing)
    }

    /// #1563, the gate's out-of-turn close site (`closeAndNoteOutsideTurn`): the failure is held
    /// before its submit, so the land hasn't failed and no close set was read. A session that
    /// connects now is closed with 4016 at once; the land's own closes later close the joined
    /// session only.
    @Test("#1563: while a noted answer failure is held before its submit, a late connect is closed once with 4016 when it connects")
    func lateConnectWhileANotedFailureIsHeld() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        // The land isn't failed while the row acts: the note's own check is held (#1610).
        let check = await holdTheNotedFailureCheck(land)
        let (submit, failing) = try await holdAtFailureSubmit(land, "late connect") {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so neither hold outlives the test.
        defer { submit.open(); check.open() }
        #expect(land.adapter.outputGate.failure?.kind == .responseEncode, "not the out-of-turn site")
        let late = SessionID("late")
        await land.adapter.onConnect(sessionID: late, clientID: ClientID("late-c"))
        #expect(await !land.adapter.isConnected(sessionID: late), "the closed adapter took the late session")
        #expect(await land.transport.closes == [SessionClose.Code.landFailed], "not closed when it connected")
        try await releaseAndDrain(land, submit, failing, check: check)
        // The joined session's close, and no second close of the late one.
        #expect(await land.transport.closes == [SessionClose.Code.landFailed, SessionClose.Code.landFailed])
    }

    @Test("with no turn due, the awaited submit ends the land with the noted failure (#704)")
    func submitEndsALandWithNoTurnDue() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        // The land isn't failed while the row acts: the note's own check is held (#1610).
        let check = await holdTheNotedFailureCheck(land)
        let (submit, failing) = try await holdAtFailureSubmit(land, "no turn") {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so neither hold outlives the test.
        defer { submit.open(); check.open() }
        #expect(land.keeper.failure == nil, "no keeper step ran during the hold")
        try await releaseAndDrain(land, submit, failing, check: check)
        #expect(land.keeper.failure?.kind == .responseEncode)
        #expect(await land.transport.closes == [SessionClose.Code.landFailed])
    }

    @Test("on a tick land, a tick after a noted failure ends the land before its handler: no event of that tick goes out (#704)")
    func tickAfterTheNoteSkipsTheHandler() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateTickLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        await land.adapter.setSyncPlanFaultForTesting { throw ClosedGatePhaseRan() }
        let event = AnyServerEvent(type: "Untyped", payload: UntypedPayloadKind.dictionary.payload)
        let (submit, failing) = try await holdAtFailureSubmit(land, "tick") {
            await land.adapter.sendEvent(event, to: .all)
        }
        // Released on an early exit too, so the held failure never outlives the test.
        defer { submit.open() }
        let sentBefore = await land.transport.sends
        // The tick's step takes the noted failure in its prologue (#1425), before the tick's
        // inputs and handler: the land fails at the last committed frame, the join's tick 0,
        // and the failure ended no frame's inputs. Replay runs tick 0 whole and stops after it.
        await land.keeper.stepTickOnce()
        #expect(land.keeper.failure?.kind == .eventEncode, "\(String(describing: land.keeper.failure))")
        #expect(land.keeper.failure?.position.tickId == 0, "\(String(describing: land.keeper.failure))")
        #expect(land.keeper.failure?.position.endsInputs == nil, "the land failed between ticks")
        #expect(await land.keeper.currentState().round == 0, "the tick handler didn't run")
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore, "no frame of that tick goes out")
        try await releaseAndDrain(land, submit, failing)
    }

    @Test("the sync loop's sync-only turn after a noted failure ends the land before its phase (#704)")
    func syncOnlyTurnAfterTheNoteRunsNoPhase() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateTickLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let core = try #require(land.keeper.liveTurns)
        // Control: with nothing noted, the same sync-only turn enters the phase.
        let controlBefore = await land.adapter.syncPhasesEnteredForTesting
        await core.driveSyncDueForTesting(now: nil, tickDeadline: nil)
        #expect(await land.adapter.syncPhasesEnteredForTesting == controlBefore + 1, "control: a sync-only turn enters the phase")
        await land.adapter.setSyncPlanFaultForTesting { throw ClosedGatePhaseRan() }
        let event = AnyServerEvent(type: "Untyped", payload: UntypedPayloadKind.dictionary.payload)
        let (submit, failing) = try await holdAtFailureSubmit(land, "sync-only") {
            await land.adapter.sendEvent(event, to: .all)
        }
        // Released on an early exit too, so the held failure never outlives the test.
        defer { submit.open() }
        let phasesBefore = await land.adapter.syncPhasesEnteredForTesting
        // One iteration of the sync loop on the core, with no tick near: a sync-only turn.
        await core.driveSyncDueForTesting(now: nil, tickDeadline: nil)
        #expect(land.keeper.failure?.kind == .eventEncode, "the noted failure, not the phase's: \(String(describing: land.keeper.failure))")
        #expect(await land.adapter.syncPhasesEnteredForTesting == phasesBefore, "the sync-only turn entered the phase")
        try await releaseAndDrain(land, submit, failing)
    }

    @Test("a tickless action handler that calls the facade ends the land before the input turn's output step: the caller gets landClosed, no sync phase (Review r2 on #1089, S-A)")
    func actionHandlerReentryEndsTheLandBeforeTheOutputStep() async throws {
        let reentry = ClosedGateHandlerReentry()
        let land = try await UntypedPayloadLand.make(makeClosedGateReentryLand(reentry), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        // Counts the phases planned from here on, without failing them.
        await land.adapter.setSyncPlanFaultForTesting { reentry.notePhase() }
        let keeper = land.keeper
        reentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: an action handler calls the facade during its step, which refuses it
        let violationsBefore = await land.keeper.reentryViolationsForTesting
        let lateBefore = await land.keeper.lateReentriesAppliedForTesting
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.okActionThroughKeeper(amount: 10) }
        #expect(land.keeper.failure?.kind == .keeperReentry, "\(String(describing: land.keeper.failure))")
        // One refusal, applied at the start of the output step, not by the frame's backstop.
        #expect(await land.keeper.reentryViolationsForTesting - violationsBefore == 1)
        #expect(await land.keeper.lateReentriesAppliedForTesting == lateBefore)
        #expect(reentry.phaseCount == 0, "a sync phase was planned after the refusal")
        await land.keeper.waitUntilDrained()
    }

    @Test("with no port attached, a tickless action handler that calls the facade still ends the land in the input turn: the caller gets landClosed, the backstop applies nothing (#1090)")
    func portlessActionHandlerReentryEndsTheLandInTheTurn() async throws {
        let reentry = ClosedGateHandlerReentry()
        let land = try await UntypedPayloadLand.make(makeClosedGateReentryLand(reentry), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let keeper = land.keeper
        // No output step follows the handler now.
        await keeper.setTransport(nil)
        reentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: an action handler calls the facade during its step, which refuses it
        let violationsBefore = await keeper.reentryViolationsForTesting
        let lateBefore = await keeper.lateReentriesAppliedForTesting
        await #expect(throws: LandInputRejection.landClosed) { _ = try await land.okActionThroughKeeper(amount: 10) }
        #expect(keeper.failure?.kind == .keeperReentry, "\(String(describing: keeper.failure))")
        #expect(await keeper.reentryViolationsForTesting - violationsBefore == 1)
        #expect(await keeper.lateReentriesAppliedForTesting == lateBefore, "failure: the frame's backstop applied the refusal, after the caller's outcome was chosen")
        await keeper.waitUntilDrained()
    }

    @Test("the keeper's failure mailbox keeps the first failure noted")
    func mailboxKeepsTheFirstFailure() {
        let mailbox = KeeperNotedFailure()
        #expect(mailbox.failure == nil)
        mailbox.note(LandFailure(kind: .responseEncode, detail: "first", position: LandFailurePosition(stage: .actionResponse)))
        mailbox.note(LandFailure(kind: .eventEncode, detail: "second", position: LandFailurePosition(stage: .eventFlush)))
        #expect(mailbox.failure?.detail == "first")
    }

    @Test("with the gate closed, a join gets no reply, and a router frame through the adapter is dropped (#696, plan test 3)")
    func joinAndRouterFramesAfterTheClose() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let (submit, failing) = try await holdAtFailureSubmit(land, "join") {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so the held failure never outlives the test.
        defer { submit.open() }
        let sentBefore = await land.transport.sends
        let droppedBefore = await land.adapter.framesDroppedLandFailed
        // The router reaches a joined session through `enqueueOutbound` (its JoinResponse, its
        // later errors).
        await land.adapter.enqueueOutbound(Data("router frame".utf8), to: UntypedPayloadLand.session)
        // A second session's join: its turn ends the land with the noted failure, so neither a
        // JoinResponse nor a join error goes out.
        let s2 = SessionID("s2"), c2 = ClientID("c2")
        await land.adapter.onConnect(sessionID: s2, clientID: c2)
        _ = try? await joinSteppingTicksOnTickLand(land.keeper) { try await land.adapter.performJoin(
            playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
            clientID: c2, sessionID: s2, authInfo: nil,
            joinResponse: { _, _ in Data("join response".utf8) }
        ) }
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore, "no router frame, JoinResponse or join error goes out")
        #expect(await land.adapter.framesDroppedLandFailed > droppedBefore, "the gate counted the drops")
        try await releaseAndDrain(land, submit, failing)
    }

    @Test("with the gate closed, a session's final frame and its close still go out (#696, plan test 4)")
    func finalFrameStillGoesOut() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        // The land isn't failed while the row acts: the note's own check is held (#1610).
        let check = await holdTheNotedFailureCheck(land)
        let (submit, failing) = try await holdAtFailureSubmit(land, "final frame") {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so neither hold outlives the test.
        defer { submit.open(); check.open() }
        let sentBefore = await land.transport.sends
        // The door a join ended before its admission, an inbound overflow after the join and the
        // router's join failure use (`endJoinBeforeAdmission`, TA:1789 and :2390, LR:1420).
        await land.adapter.sendFinalFrameAndClose(Data("final".utf8), kind: .binary, to: UntypedPayloadLand.session)
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore + 1, "the final frame goes out")
        #expect(await land.transport.plainCloses == [UntypedPayloadLand.session], "the close behind it goes out")
        try await releaseAndDrain(land, submit, failing, check: check)
    }

    @Test("a second closer's submit that reaches the keeper first doesn't replace the noted first cause (#704)")
    func laterSubmitKeepsTheNotedFirstCause() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        // A notes and holds before its submit; B, the second closer, notes (the mailbox keeps A)
        // and submits at once, so B's failure item reaches the keeper first.
        let submit = TestGate(), first = FirstArrivalOnly()
        await land.adapter.installHolds(HoldRegistry.at(.failureSubmit) { if first.isFirst() { await submit.arrive() } })
        let a = Task { try await land.sendUnencodableAction(requestID: "a") }
        try #require(await submit.waitForArrivals(1), "A holds before its submit")
        let b = LandFailure(kind: .eventEncode, detail: "the second closer", position: LandFailurePosition(stage: .eventFlush))
        await land.adapter.failOutsideTurn(b)
        _ = await land.keeper.waitForFailureForTesting()
        #expect(land.keeper.failure?.kind == .responseEncode, "A's noted failure stays the cause: \(String(describing: land.keeper.failure))")
        submit.open()
        try await a.value
        await land.adapter.installHolds(nil)
        await land.keeper.waitUntilDrained()
        #expect(land.keeper.failure?.kind == .responseEncode)
    }

    @Test("a completed response cannot escape a closed gate on either side of session closure (#696)",
          arguments: BArrives.allCases)
    func completedResponseMeetsTheClosedGate(order: BArrives) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGatePendingLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        // B, a pending job (its action has a resolver, on a tick land): its answer holds after
        // its turn, before its ticket check and enqueue.
        // Release B on each side of the failure's session close to distinguish the two drops.
        let answer = TestGate(), close = TestGate()
        defer { answer.open(); close.open() }
        await land.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.actionResponse) { await answer.arrive() }
            .on(.landFailureClose) { await close.arrive() }.hook)
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: HooksPingAction.self),
            payload: AnyCodable(HooksPingAction(tag: "b"))
        )
        let frame = try land.encoding.config.makeCodec().encode(TransportMessage.action(requestID: "b", action: envelope))
        await land.adapter.onMessage(frame, from: UntypedPayloadLand.session)
        await land.keeper.stepTickOnce()
        try #require(await answer.waitForArrivals(1), "B's answer holds before its enqueue")
        // Another closer closes the gate.
        await land.adapter.failOutsideTurn(notedFailure)
        await land.adapter.waitForOutboundIdleForTesting()
        let sentBefore = await land.transport.sends
        let droppedBefore = await land.adapter.framesDroppedLandFailed
        let staleBefore = await land.adapter.staleActionAnswersDropped
        if order == .afterTheClose {
            close.open()
            try #require(await withinHangBound { await land.keeper.waitUntilDrained() })
            #expect(await land.transport.closes == [SessionClose.Code.landFailed])
        }
        answer.open()
        #expect(await withinHangBound { await land.adapter.waitForActionResponsesFinishedForTesting(1) }, "B's answer finished")
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore, "B's completed response doesn't go out")
        switch order {
        case .beforeTheClose:
            #expect(await land.adapter.framesDroppedLandFailed > droppedBefore, "the gate counted it")
            #expect(await land.adapter.staleActionAnswersDropped == staleBefore)
            close.open()
        case .afterTheClose:
            #expect(await land.adapter.staleActionAnswersDropped == staleBefore + 1)
            #expect(await land.adapter.framesDroppedLandFailed == droppedBefore, "the session fence dropped B before enqueue")
        }
        await land.adapter.installHolds(nil)
        await land.keeper.stepTickOnce()
        #expect(land.keeper.failure?.kind == .responseEncode)
        await land.keeper.waitUntilDrained()
    }

    @Test("a freeze's settle after a noted failure ends the land with it before its phase (#704, #546 L2d-1)")
    func settleAfterTheNoteEndsTheLand() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let (submit, failing) = try await holdAtFailureSubmit(land, "settle") {
            try await land.sendUnencodableAction(requestID: "a")
        }
        // Released on an early exit too, so the held failure never outlives the test.
        defer { submit.open() }
        // The settle's keeper turn reads the mailbox first: the land ends with A's failure while
        // A's submit is still held, and the settle doesn't freeze.
        let froze = (try? await land.adapter.debugFreeze()) != nil
        #expect(!froze, "the settle doesn't freeze a land that ended")
        #expect(land.keeper.failure?.kind == .responseEncode,
                "the noted failure, in the settle's turn: \(String(describing: land.keeper.failure))")
        try await releaseAndDrain(land, submit, failing)
    }

    /// The core's version of `failureItemInTheBatchClosesEveryCaller` (K2-3): one pass holds A,
    /// the failure and B, in that order. An earlier action's turn is held at its record, so the
    /// drain stays scheduled and A queues behind it with its sequence (a freeze can't build this
    /// batch on the core: a frozen action has no sequence yet). Then the failure is submitted,
    /// then B: B queues behind the failure item (the test waits for its third queued input). The next pass
    /// applies A and ends at the failure, so B never applies; both callers get landClosed, and
    /// nothing of the failing pass goes out (#1089 r1, S-2). The earlier action's turn committed
    /// its own sync before A was queued, and that frame is legitimate output; the baseline is
    /// read only once the writer has handed it over, so the count covers the failing pass alone
    /// (#1612).
    @Test("A failure queued between two actions applies the first, drops the second, and closes both callers; no frame of the failing pass goes out (core)")
    func failureBetweenQueuedActionsClosesEveryCaller() async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        await land.adapter.waitForOutboundIdleForTesting()
        let queued = ClosedGateProbeCounter(label: "action-queued")
        await land.keeper.setInTurnProbeForTesting(queued.probe)
        // Only the first record to arrive is held: the earlier action's.
        let record = TestGate(), first = FirstArrivalOnly()
        defer { record.open() }
        await land.keeper.installHolds(HoldRegistry.at(.turnRecord) { if first.isFirst() { await record.arrive() } })
        let earlier = Task { try await land.okActionThroughKeeper(amount: 1) }
        try #require(await record.waitForArrivals(1), "the earlier action's record is held")
        let a = Task { try await land.okActionThroughKeeper(amount: 10) }
        try #require(await queued.wait(count: 2), "A is queued behind the held turn")
        // The earlier turn's committed sync may still be in the writer (#1612).
        await land.adapter.waitForOutboundIdleForTesting()
        let sentBefore = await land.transport.sends
        await land.keeper.submitLandFailure(LandFailure(
            kind: .responseEncode, detail: "test", position: LandFailurePosition(stage: .actionResponse)))
        let b = Task { try await land.okActionThroughKeeper(amount: 100) }
        // B is queued behind the failure, in the same batch, before the record is released
        // (Review r2 on #1089, S-D): not refused at intake.
        try #require(await queued.wait(count: 3), "B is queued behind the failure")
        await land.keeper.setInTurnProbeForTesting(nil)
        record.open()
        _ = try await earlier.value
        await #expect(throws: LandInputRejection.landClosed) { _ = try await a.value }
        await #expect(throws: LandInputRejection.landClosed) { _ = try await b.value }
        #expect(land.keeper.failure?.kind == .responseEncode)
        await land.keeper.installHolds(nil)
        await land.keeper.waitUntilDrained()
        // The earlier action and A applied; B, behind the failure, didn't.
        let round = await land.keeper.currentState().round
        #expect(round == 11, "the earlier action and A applied, B didn't: \(round)")
        // A frame that escaped the gate would still be in the writer here: count after it is idle.
        await land.adapter.waitForOutboundIdleForTesting()
        #expect(await land.transport.sends == sentBefore, "no frame of the failing pass goes out")
    }
}

#if DEBUG
private extension LiveLandTurns {
    func observeReverseTake(_ log: EventLog) {
        core.hooks.onMailboxCheckForTesting = { log.append("before admission") }
    }
}

private extension TransportAdapter {
    func reverseTicket(_ owner: LandKeeper<UntypedPayloadState>, live: LiveLandTurns, note: String, log: EventLog) {
        let attachment = keeperAttachment
        flowBehavior.setNestedEntryProbe {
            owner.assumeIsolated { keeper in // lint-allow: turns-isolated: a real adapter write calls the keeper's admission synchronously (#1625 S2)
                if note == "before" { _ = live.post(.landFailure(notedFailure)) }
                let admitted = keeper.syncTurnTicket(attachment: attachment) != nil
                log.append(admitted ? "accepted" : "refused")
                if note == "after" {
                    _ = live.post(.landFailure(notedFailure))
                    let again = keeper.syncTurnTicket(attachment: attachment)
                    log.append(again == nil ? "refused" : "accepted")
                }
            }
        }
        defer { flowBehavior.setNestedEntryProbe(nil) }
        send(.nestedEntryProbe(emits: false))
    }
}

extension ClosedGatePendingFailureTests {
    @Test("S2 reverse admission explicitly receives failure before the keeper gate",
          arguments: ["before", "none", "after"])
    func reverseAdmission(_ note: String) async throws {
        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
        let live = try #require(land.keeper.liveTurns)
        let log = EventLog()
        await live.observeReverseTake(log)
        await land.adapter.reverseTicket(land.keeper, live: live, note: note, log: log)
        let accepted = note == "before" ? [] : ["accepted"]
        let refusal = note == "none" ? [] : ["before admission", "refused"]
        #expect(log.events == accepted + refusal)
        await land.keeper.forceShutdown()
    }
}
#endif
