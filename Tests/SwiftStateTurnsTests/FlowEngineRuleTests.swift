import Foundation
import SwiftStateTurns
import Testing

// #954 step 1 (probe): the engine's precedence and settlement rules, one or more cases per
// finding of Review's second NOT GO (issuecomment-7453124757). Each case runs with every rule on
// (`FlowRules.all`); with its rule off the engine is plan rev 0.3.3's, and the case fails: that
// run is the case's failing-first record (see the PR), and the switch is its mutant.

// MARK: - Definitions

/// The probe's exits: the join's answers (plan §3.1).
private struct ProbeExits {
    let onDrain: @Sendable (FlowProbeMachine, Int) -> FlowExit<Int> = { _, _ in .refused(ProbeRefusal.landShuttingDown) }
    let onSuperseded: @Sendable (FlowProbeMachine, Int) -> FlowExit<Int> = { _, _ in .refused(ProbeRefusal.superseded) }
    let onCancelled: @Sendable (FlowProbeMachine, Int) -> FlowExit<Int> = { _, _ in .failed(CancellationError()) }
    let onFailure: @Sendable (FlowProbeMachine, Int, any Error) -> FlowExit<Int> = { _, _, error in .failed(error) }
}

private func exits(_ order: FlowResultOrder = .cancelFirst) -> ProbeExits { ProbeExits() }

private func intake(scope: String? = nil) -> FlowLink<FlowProbeMachine> {
    var supersedes: (@Sendable (Int) -> FlowScope)?
    if let scope { supersedes = { _ in FlowScope(scope) } }
    let validate: @Sendable (FlowProbeMachine, Int) -> FlowVerdict<Int> = { _, value in .accept(value) }
    let apply: @Sendable (inout FlowProbeMachine, Int, Int) -> Int = { model, value, _ in
        model.reservations += 1
        return value
    }
    return .validate("intake", supersedes: supersedes, takesHold: "reservation", validate: validate, apply: apply)
}

/// The takeover's gate: waits once on "leave", then opens.
private let takeover: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, waited in
    waited ? .open(value) : .wait("leave", timeout: nil)
}

private func join(runsIn: FlowRunsIn = .completion, deadline: Duration? = nil, fails: Bool = false, acts: Bool = false) -> FlowLink<FlowProbeMachine> {
    .prepare("join", deadline: deadline, runsIn: runsIn,
             prepare: { _, value in ProbeRequest(gate: "g\(value)", value: value, fails: fails, acts: acts) },
             validate: { _, value in .accept(value) },
             apply: { model, value, _ in model.committed.append(value); return value })
}

/// The join's shape (plan §3.1): intake (a reservation), the takeover gate, the commit link.
private func joinFlow(runsIn: FlowRunsIn = .completion, deadline: Duration? = nil, fails: Bool = false,
                      gate: Bool = true, scope: String? = nil, acts: Bool = false,
                      order: FlowResultOrder = .cancelFirst) -> FlowDefinition<FlowProbeMachine> {
    let e = exits(order)
    let links = [intake(scope: scope)] + (gate ? [takeover] : []) + [join(runsIn: runsIn, deadline: deadline, fails: fails, acts: acts)]
    return FlowDefinition(name: "join", links: links, commitLink: links.count - 1, resultOrder: order,
                          onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
}

/// The join with a synchronous commit link right after the gate: the resume's step runs both.
private func syncCommitFlow() -> FlowDefinition<FlowProbeMachine> {
    let e = exits()
    let commit: FlowLink<FlowProbeMachine> = .validate("insert", supersedes: nil, takesHold: nil,
                                                       validate: { _, value in .accept(value) },
                                                       apply: { model, value, _ in model.committed.append(value); return value })
    return FlowDefinition(name: "join-sync", links: [intake(), takeover, commit], commitLink: 2,
                          onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
}

/// A handler (an action with a resolver) as a one-link chain: today's action order (MF-5).
private func handler(runsIn: FlowRunsIn, fails: Bool) -> FlowDefinition<FlowProbeMachine> {
    let e = exits(.failureFirst)
    return FlowDefinition(name: "action", links: [join(runsIn: runsIn, fails: fails)], commitLink: 0, resultOrder: .failureFirst,
                          onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
}

// MARK: - Helpers

private func call(_ actor: FlowProbeActor, _ value: Int, definition: Int = 0,
                  _ cancellation: CallerCancellation = .ignoresCancel) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: definition, value: value), cancellation: cancellation) }
}

/// The call's outcome as text, or "hung" when the hang bound runs out first.
private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

/// The caller of the instance that `value` began.
private func caller(of value: Int, _ actor: FlowProbeActor) async -> InputID? {
    await actor.flows.records.values.first { $0.value == value }?.caller
}

private func cancelIgnoringCaller(of value: Int, _ actor: FlowProbeActor) async -> Bool {
    guard let id = await caller(of: value, actor) else { return false }
    actor.board.cancel(id)
    await actor.send(.wake(id))
    return true
}

@Suite("#954 step 1: the engine's rules (probe)", .timeLimit(.minutes(1)))
struct FlowEngineRuleTests {
    // MARK: MF-1: cancellation through the queued resume

    @Test("MF-1: a .cancelsCall caller cancelled after its release, before the resume, ends the flow cancelled: nothing commits")
    func cancelAfterReleaseBeforeResume() async {
        let actor = FlowProbeActor([joinFlow()])
        let task = call(actor, 7, .cancelsCall)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        // The flush between the release's step and the resume's cancels the caller: the release
        // read `cancelled == false`, and the hop finds no barrier entry.
        await actor.cancel(onNextFlush: task)
        await actor.send(.release("leave"))
        #expect(await answer(task) == "cancelled")
        // With the rule off the resume carries the stale `false` and files the join's request.
        if actor.fixture.isOpen("at g7") { actor.fixture.open("g7") }
        await actor.send(.end)
        #expect(await actor.committed == [], "a flow whose caller left committed")
        let exitLog = await actor.flows.exitLog
        #expect(exitLog.contains("f1 cancelled"), "\(exitLog)")
        #expect(await actor.reservations == 0)
    }

    @Test("MF-1: a drain and a cancel through the .ignoresCancel wake: the seam order answers the drain")
    func wakeGoesThroughTheSeamOrder() async {
        let actor = FlowProbeActor([joinFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await actor.send(.drain)
        #expect(await cancelIgnoringCaller(of: 7, actor))
        #expect(await answer(task) == "landShuttingDown")
        #expect(await actor.reservations == 0)
        #expect(await actor.barrierWaiters == 0)
        await actor.send(.end)
    }

    @Test("MF-1: the commit point: a cancel set before the resume's step is read there; one set after it isn't")
    func cancelAtTheCommitPoint() async {
        let before = FlowProbeActor([syncCommitFlow()])
        let early = call(before, 7)
        guard await before.fixture.reach("barrier wait #1"), let id = await caller(of: 7, before) else { return }
        before.board.cancel(id)
        await before.send(.release("leave"))
        #expect(await answer(early) == "cancelled")
        #expect(await before.committed == [])

        let after = FlowProbeActor([syncCommitFlow()])
        let late = call(after, 8)
        guard await after.fixture.reach("barrier wait #1"), let id = await caller(of: 8, after) else { return }
        await after.send(.release("leave"))
        #expect(await answer(late) == "success 8")
        after.board.cancel(id)
        await after.send(.wake(id))
        #expect(await after.committed == [8])
        #expect(await after.flows.records.isEmpty)
        await before.send(.end)
        await after.send(.end)
    }

    // MARK: MF-2: one terminal transition per request

    @Test("MF-2: a deadline serviced first keeps the completion from validate and apply")
    func deadlineFirst() async {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        #expect(await actor.committed == [])
        let flows = await actor.flows
        #expect(flows.isEmpty, "\(flows.retiring)")
        await actor.send(.end)
    }

    @Test("MF-2: a completion serviced first makes the deadline stale")
    func completionFirst() async {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        actor.clock.advance(to: 5)
        await actor.send(.noop)
        #expect(await actor.committed == [7])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("MF-2: a drain that steps between the deadline's close and its abandonment wins the reply")
    func drainBetweenCloseAndAbandonment() async {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        await actor.onDeadlineClosed { _ in _ = actor.post(.drain) }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "landShuttingDown")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("MF-2: the end stepping between the deadline's close and its abandonment: the walk ends the instance, the abandonment is cleanup only")
    func endBetweenCloseAndAbandonment() async {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        await actor.onDeadlineClosed { _ in _ = actor.post(.end) }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "landShuttingDown")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        let flows = await actor.flows
        #expect(flows.endedTwice == 0, "the instance ended twice")
        #expect(flows.isEmpty, "\(flows.retiring) \(flows.inFlight)")
    }

    @Test("MF-2: a gate's timeout after the drain began answers the drain")
    func gateTimeoutAfterDrain() async {
        let e = exits()
        let gate: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, waited in
            waited ? .open(value) : .wait("leave", timeout: .seconds(5))
        }
        let actor = FlowProbeActor([FlowDefinition(name: "join", links: [intake(), gate, join()], commitLink: 2,
                                                   onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await actor.send(.drain)
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "landShuttingDown")
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    // MARK: MF-3: settlement on a failed final check

    @Test("MF-3: a failed final check in the end step settles every instance with the framework's answer; no flow wait ends .ended")
    func failedCheckInTheEndStep() async {
        let actor = FlowProbeActor([joinFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        actor.board.fail("gate closed")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed"))")
        let flows = await actor.flows
        #expect(flows.waitEndedForAFlow == 0, "a flow wait ended .ended")
        #expect(flows.records.isEmpty)
        #expect(await actor.reservations == 0)
    }

    @Test("MF-3: a completion step whose final check fails leaves no request on record; the end answers the caller")
    func failedCheckInACompletionStep() async {
        let actor = FlowProbeActor([joinFlow(gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.board.fail("gate closed")
        actor.fixture.open("g7")
        await actor.waitForQuiescence(.requests)
        #expect(await actor.committed == [7], "apply ran before the check (the land keeps it, #1089)")
        #expect(await actor.flows.inFlight.isEmpty, "a consumed request is still in flight")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed"))")
        let flows = await actor.flows
        #expect(flows.isEmpty, "\(flows.records.keys) \(flows.retiring) \(flows.inFlight)")
        #expect(await actor.reservations == 0)
    }

    @Test("MF-3: a step whose final check fails files nothing it asked for, and its caller gets the framework's answer")
    func failedCheckFilesNothing() async {
        let actor = FlowProbeActor([joinFlow(gate: false)])
        actor.board.fail("gate closed")
        let task = call(actor, 7)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed"))")
        #expect(await actor.flows.inFlight.isEmpty)
        #expect(await actor.pendingWork(.requests) == 0)
        #expect(await actor.reservations == 0, "the provisional hold was released")
        await actor.send(.end)
    }

    @Test("MF-3: a resume step whose final check fails files no request: the instance waits for the end with nothing in flight")
    func failedCheckInAResumeStepFilesNothing() async {
        let actor = FlowProbeActor([joinFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        actor.board.fail("gate closed")
        // The resume's step opens the gate and asks for the join's request in part 1.
        await actor.send(.release("leave"))
        #expect(await actor.pendingWork(.requests) == 0, "a request was filed in a step that didn't commit")
        #expect(await actor.flows.inFlight.isEmpty)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed"))")
        #expect(await actor.reservations == 0)
    }

    // MARK: MF-4: a pending .inputTurn flow when its input drops

    @Test("MF-4: a drain before endAll: the drop step answers landClosed and releases; the walk does no second cleanup")
    func dropStepOwnsTheInputTurn() async {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        await actor.waitForQuiescence(.requests)
        #expect(await actor.read { $0.pendingLand.count } == 1, "the result was appended as the land's input")
        await actor.send(.drain)
        #expect(await actor.flows.records.isEmpty, "the drop step left the instance")
        #expect(await actor.reservations == 0, "the drop step didn't release the hold")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landClosed)")
        let flows = await actor.flows
        #expect(flows.endedTwice == 0)
        #expect(flows.holdsReleased.count == 1, "\(flows.holdsReleased)")
        #expect(await actor.committed == [])
    }

    @Test("MF-4 control: the input's turn takes it and the flow completes")
    func inputTurnTakesIt() async {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        await actor.waitForQuiescence(.requests)
        await actor.send(.tick)
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7])
        await actor.send(.end)
    }

    // MARK: MF-5: the result's precedence

    @Test("MF-5: a handler whose resolver fails and whose caller cancelled answers the failure, as today", arguments: [FlowRunsIn.completion, .inputTurn])
    func handlerFailureBeatsCancel(_ runsIn: FlowRunsIn) async {
        let actor = FlowProbeActor([handler(runsIn: runsIn, fails: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7"), let id = await caller(of: 7, actor) else { return }
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "\(ProbeFailure(value: 7))")
        await actor.send(.end)
    }

    @Test("MF-5 control: a handler whose resolver succeeds and whose caller cancelled answers the cancel (never delivered)", arguments: [FlowRunsIn.completion, .inputTurn])
    func handlerCancelOnSuccess(_ runsIn: FlowRunsIn) async {
        let actor = FlowProbeActor([handler(runsIn: runsIn, fails: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7"), let id = await caller(of: 7, actor) else { return }
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "cancelled")
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    @Test("MF-5 control: a flow (the join) whose resolver fails and whose caller cancelled answers the cancel, as today's KCD:1745")
    func flowCancelBeatsFailure() async {
        let actor = FlowProbeActor([joinFlow(fails: true, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7"), let id = await caller(of: 7, actor) else { return }
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "cancelled")
        await actor.send(.end)
    }

    // MARK: Should 2: the scope's fence at a cross-core act

    @Test("Should 2: an older instance's act after a newer one claimed its scope is refused")
    func supersededActIsRefused() async {
        let actor = FlowProbeActor([joinFlow(gate: false, scope: "p1", acts: true)])
        let older = call(actor, 1)
        guard await actor.fixture.reach("at g1") else { return }
        let newer = call(actor, 2)
        guard await actor.fixture.reach("at g2") else { return }
        actor.fixture.open("g1")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await actor.acts == [false], "the superseded instance acted")
        #expect(await answer(older) == "superseded")
        actor.fixture.open("g2")
        #expect(await answer(newer) == "success 2")
        await actor.send(.end)
    }
}
