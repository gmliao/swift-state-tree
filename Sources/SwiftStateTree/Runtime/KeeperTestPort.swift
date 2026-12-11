// Sources/SwiftStateTree/Runtime/KeeperTestPort.swift
//
// The keeper's one port for a test harness (#1136): what the harness in SwiftStateTreeTesting
// needs from a live keeper, and nothing else. A harness doesn't call the keeper's other
// `…ForTesting` hooks.

import Foundation
import SwiftStateTurns

/// A live keeper's port for a test harness: a settle wait, the join counts, and the seams the
/// harness attaches (resolver holds, resolver deadlines off).
package struct KeeperTestPort<State: StateNodeProtocol>: Sendable {
    let keeper: LandKeeper<State>

    /// Attaches (or, with nil, detaches) the harness's seams.
    package func attach(_ seams: KeeperHarnessSeams?) {
        keeper.liveTurns?.keeperHolds.attachHarness(seams)
    }

    /// Waits until the land is settled: the `joinsBegun` joins the harness began have arrived,
    /// no input drain is scheduled, no sync work is requested, every untracked effect in flight
    /// is a resolver run parked on a harness hold, and no teardown is pending. One wait,
    /// answered in the step that leaves that true. `ended`: the land's core ended. `frozen`: the
    /// land is in a debug freeze, read in the wait's own step. `hung`: `bound` ran out first.
    package func settle(joinsBegun: Int, within bound: Duration) async -> KeeperSettleOutcome {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a test harness drives a live keeper") }
        let call = Task { await core.settleForHarness(joinsBegun: joinsBegun) }
        let timer = Task { try? await safeTaskSleep(for: bound); call.cancel() }
        defer { timer.cancel() }
        return await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() } ?? .hung
    }

    /// The land has a `Tick`. A join on a tick land commits at the land's next tick (#954 5c),
    /// so a test with its loops off, or with a long interval, steps that tick itself; a tickless
    /// land's join commits in its own step.
    package var isTickLand: Bool {
        guard let behavior = keeper.liveTurns?.keeperBehavior else { return false }
        return behavior.ops.tick != nil
    }

    /// Returns once at least `count` joins wait for the land's next tick (their resolved input
    /// turns are pending, #954 5c), or when `bound` runs out (false). Unlike `settle`, it doesn't
    /// wait for the land's other work: a runner holding another input's resolver can use it. An
    /// ended core answers at once (true): the caller's next check finds the join unanswered.
    package func waitForJoinsAwaitingTick(atLeast count: Int, within bound: Duration) async -> Bool {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a test harness drives a live keeper") }
        let start = ContinuousClock.now
        await core.waitForWaitCountForTesting(.joinsAwaitingTick, atLeast: count, within: bound)
        return ContinuousClock.now - start < bound
    }

    /// Where the land stands, read between steps.
    package func standing() async -> KeeperHarnessStanding {
        guard let core = keeper.liveTurns else { return KeeperHarnessStanding() }
        return await core.standingForHarness()
    }

    /// Tells the keeper, in a step, that resolver runs parked on a harness hold (positive) or
    /// were released from one. False when the core has ended.
    @discardableResult
    package func noteHeldRuns(_ delta: Int) async -> Bool {
        guard let core = keeper.liveTurns else { return false }
        return await core.noteForHarness(.heldRuns(delta))
    }

    /// #954 F: runs a test flow's `command` in a core step, stepped before the send returns
    /// (`KeeperInput.flowForTesting`). The flows are the ones the keeper was built with
    /// (`LandKeeper.init(flowTesting:)`).
    func flow(_ command: KeeperFlowTestCommand) async {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        await Self.send(.flowForTesting(command), on: core)
    }

    /// Starts the core and sends `input` on the core's executor.
    private static func send(_ input: KeeperInput, on core: isolated LiveLandTurns) {
        core.startOwned()
        core.sendNoted(input)
    }

    private static func start(_ core: isolated LiveLandTurns) {
        core.startOwned()
    }

    /// #954 F: begins a test flow with this call as its caller, and returns the flow's answer
    /// when it ends.
    func calledFlow(definition: Int, value: any FlowValue) async throws -> KeeperReply {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        await Self.start(core)
        return try await core.callNoted(.flowForTesting(.beginCalled(definition: definition, value: value)), cancellation: .ignoresCancel)
    }

    /// G1 (#1278): the join flow's attempt marks, read between steps; every attempt's end prunes
    /// them, so a land with no join in flight has none.
    func joinAttemptMarks() async -> [PlayerID: UInt64] {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        return await Self.joinAttemptMarks(core)
    }

    private static func joinAttemptMarks(_ core: isolated LiveLandTurns) -> [PlayerID: UInt64] {
        core.core.read { $0.joinAttemptMarks }
    }

    /// What a join holds while it runs, read between steps: the places reserved for returning
    /// players and the attempt records. A land with no join in flight holds neither.
    func joinHolds() async -> (reservations: Int, attempts: Int) {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        return await Self.joinHolds(core)
    }

    private static func joinHolds(_ core: isolated LiveLandTurns) -> (reservations: Int, attempts: Int) {
        core.core.read { ($0.rejoinReservations.values.reduce(0) { $0 + $1.count }, $0.joinAttempts.count) }
    }

    /// #1278 F-b: the join's answer the keeper gives for `error`, a framework answer at the
    /// labelled link (nil: no place) in `phase`; nil when the keeper passes `error` through.
    func joinLandEndAnswer(failed: Bool, at label: String?, _ phase: FlowPlace.Phase) -> (any Error)? {
        guard let table = keeper.liveTurns?.keeperBehavior.joinLandEndAnswers else {
            preconditionFailure("KeeperTestPort: a .flow keeper builds the join's land-end table")
        }
        let place = label.map { FlowPlace(link: table.links[$0]!, phase: phase) }
        return table.answer(failed ? FlowError.landFailed("test", at: place) : FlowError.landClosed(at: place))
    }

    #if DEBUG
    /// The flow engine's exit log (#1278 F-b, case 2): one line per ended instance, `"<id>
    /// <exit>"`, where `drain` means its `onDrain` body ran. Debug builds only, as the witness.
    func flowExitLog() async -> [String] {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        return await Self.flowExitLog(core)
    }

    private static func flowExitLog(_ core: isolated LiveLandTurns) -> [String] {
        core.core.read { $0.flows.exitLog }
    }
    #endif

    /// #954 F: whether a flow entry has the keeper's frame lent now, read between steps.
    func flowFrameLent() async -> Bool {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        return await Self.flowFrameLent(core)
    }

    private static func flowFrameLent(_ core: isolated LiveLandTurns) -> Bool {
        core.core.read { $0.flowFrameLent }
    }

    /// #954 5b-2a: settles the core (no request in flight, no follow-up such as a tickless
    /// drain due, no untracked effect out), then returns how many callers still wait for their reply. A flow item's
    /// handoff that no driver answered leaves its caller counted here, read without awaiting
    /// the caller.
    func flowCallersWaiting() async -> Int {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        _ = await core.waitForQuiescence([.requests, .followUps, .effects])
        return await Self.callersWaiting(core)
    }

    private static func callersWaiting(_ core: isolated LiveLandTurns) -> Int {
        core.core.stats.pendingWaiters
    }

    /// The core's barrier tables as they are now, with no settle first: its waiters and its
    /// caller-cancel flags (#954 F2: `stepTicks` answers only after its own wait was withdrawn).
    func barrierTables() async -> (waiters: Int, cancelled: Int) {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its waits on its core") }
        return await Self.barrierTables(core)
    }

    private static func barrierTables(_ core: isolated LiveLandTurns) -> (waiters: Int, cancelled: Int) {
        (core.core.barrierWaitersForTesting, core.core.cancelledCallersForTesting)
    }

    /// #954 5b-2a (Review r1 on #1263, MF3): notes `failure` in the transport's mailbox, as a
    /// transport that closes its gate does, without the submit's draining check.
    func noteTransportFailure(_ failure: LandFailure) async {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a live keeper runs its flows on its core") }
        await Self.noteTransportFailure(core, failure)
    }

    private static func noteTransportFailure(_ core: isolated LiveLandTurns, _ failure: LandFailure) {
        core.store.withSide { $0.sharedTransportFailure.note(failure) }
    }

    /// #954 5b-2a: the land's failure as its drain flag holds it (the cause `failLand` set).
    func landFailure() async -> LandFailure? {
        guard let core = keeper.liveTurns else { return nil }
        return await Self.landFailure(core)
    }

    private static func landFailure(_ core: isolated LiveLandTurns) -> LandFailure? {
        core.store.withSide { $0.failure }
    }

    /// Calls `hook` in the step that parks a settle wait (tests of the harness itself).
    package func onSettleWaitParked(_ hook: (@Sendable () -> Void)?) async {
        guard let core = keeper.liveTurns else { return }
        await core.setSettleWaitParkedHook(hook)
    }
}

/// Where a land stands for a test harness (`KeeperTestPort.standing`).
package struct KeeperHarnessStanding: Sendable, Equatable {
    /// Joins that arrived: their input stepped, or they returned without being taken.
    package var joinsArrived = 0
    /// Joins that ended: answered by a step, or returned without being taken.
    package var joinsFinished = 0
    /// Untracked effects in flight (`TurnWork.effects`).
    package var effectsInFlight = 0
    /// Resolver runs parked on a harness hold, as the keeper was told.
    package var heldRuns = 0
    /// Settle waits that parked, and that left (answered, withdrawn or ended), since the start.
    package var settleWaitParks = 0
    package var settleWaitExits = 0

    package init() {}

    init(joinsArrived: Int, joinsFinished: Int, effectsInFlight: Int, heldRuns: Int, settleWaitParks: Int, settleWaitExits: Int) {
        self.joinsArrived = joinsArrived
        self.joinsFinished = joinsFinished
        self.effectsInFlight = effectsInFlight
        self.heldRuns = heldRuns
        self.settleWaitParks = settleWaitParks
        self.settleWaitExits = settleWaitExits
    }
}

extension LandKeeper {
    /// The keeper's port for a test harness (#1136).
    package nonisolated var testPort: KeeperTestPort<State> { KeeperTestPort(keeper: self) }
}
