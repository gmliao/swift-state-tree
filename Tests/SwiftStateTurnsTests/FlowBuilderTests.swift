import Foundation
import SwiftStateTurns
import Testing

// #954 step 3: a flow's typed spelling (`Flow`, plan §3.1–§3.3) lowers to the engine's
// `FlowDefinition`, and the engine runs the lowered flow as it runs a hand-built one.

private enum JoinLink: FlowPhase { case intake, takeover, join }
private enum TwoLink: FlowPhase { case first, second }

/// What a test reads back from a link's or an exit's closure.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}

/// The join's shape (plan §3.1) in the typed spelling: intake (a reservation and the scope),
/// the takeover gate, the commit link.
private func typedJoin(_ seen: Seen = Seen(), scope: String? = nil) -> FlowDefinition<FlowProbeMachine> {
    var supersedes: (@Sendable (Int) -> FlowScope)?
    if let scope { supersedes = { _ in FlowScope(scope) } }
    return Flow(JoinLink.self, on: FlowProbeMachine.self, call: Int.self)
        .validate(.intake, yields: Int.self, supersedes: supersedes, takesHold: "reservation") { _, call -> FlowVerdict<Int> in
            .accept(call * 10)
        } apply: { model, call, plan in
            seen.note("intake plan \(plan)")
            model.reservations += 1
            return call
        }
        .gate(.takeover, yields: Int.self, maxRuns: 2) { _, admitted, wake in
            wake.isFirst ? .wait("leave") : .open(admitted)
        }
        .prepare(.join, resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, gated in
            seen.note("gate waited \(gated.waited)")
            return ProbeRequest(gate: "g\(gated.value)", value: gated.value)
        } validate: { _, resolved -> FlowVerdict<Void> in
            .accept(())
        } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, phase in
            seen.note("drain at \(phase.flowName), before the join: \(phase < .join)")
            return .refused(ProbeRefusal.landShuttingDown)
        }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, phase, error in
            seen.note("failure at \(phase.flowName)")
            return .failed(error)
        }
        .holds("reservation")
        .end()
}

private enum PauseLink: FlowPhase { case intake, pause, done }

/// A flow with a delay between two links: intake, five seconds, then the write.
private func pausedFlow() -> FlowDefinition<FlowProbeMachine> {
    Flow(PauseLink.self, on: FlowProbeMachine.self, call: Int.self)
        .apply(.intake, yields: Int.self) { _, call in call + 1 }
        .after(.pause, delay: .seconds(5))
        .apply(.done, yields: Int.self) { model, value in
            model.committed.append(value)
            return value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

private enum GateLink: FlowPhase { case check, done }

/// A gate that checks again after two seconds, then opens.
private func recheckingFlow(_ seen: Seen = Seen()) -> FlowDefinition<FlowProbeMachine> {
    Flow(GateLink.self, on: FlowProbeMachine.self, call: Int.self)
        .gate(.check, yields: Int.self, maxRuns: 2) { _, value, wake in
            seen.note("gate \(value) \(wake)")
            return wake.isFirst ? .after(.seconds(2)) : .open(value)
        }
        .apply(.done, yields: Int.self) { model, gated in
            model.committed.append(gated.value)
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

/// A gate that files a request and opens on its result: the carried value plus what the request
/// resolved to. `fails`: the request fails. `always`: it files a request on every run.
private func requestingFlow(_ seen: Seen = Seen(), fails: Bool = false, always: Bool = false,
                            deadline: Duration? = nil) -> FlowDefinition<FlowProbeMachine> {
    Flow(GateLink.self, on: FlowProbeMachine.self, call: Int.self)
        .gate(.check, resolving: Int.self, yields: Int.self, maxRuns: 2) { _, value, wake in
            seen.note("gate \(value) \(wake)")
            if case .result(let resolved) = wake, !always { return .open(value + resolved) }
            return .request(ProbeRequest(gate: "r\(value)", value: 100, fails: fails), deadline: deadline)
        }
        .apply(.done, yields: Int.self) { model, gated in
            model.committed.append(gated.value)
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, phase, error in
            seen.note("failure at \(phase.flowName)")
            return .failed(error)
        }
        .end()
}

private enum TriggerLink: FlowPhase { case wait, write }

/// A flow with no caller: a delay, then a write.
private func triggeredFlow() -> FlowDefinition<FlowProbeMachine> {
    Flow(TriggerLink.self, on: FlowProbeMachine.self, trigger: Int.self)
        .after(.wait, delay: .seconds(1))
        .apply(.write, yields: Int.self) { model, value in
            model.committed.append(value)
            return value
        }
        .onDrain { _, _ in .done(0) }
        .unsuperseded()
        .uncancellable()
        .onFailure { _, _, error in .failed(error) }
        .end()
}

/// The one instance's record, once it exists.
private func theRecord(_ actor: FlowProbeActor) async -> FlowRecord<FlowProbeMachine>? {
    await actor.flows.records.values.first
}

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

@Suite("#954 step 3: the typed flow builder", .timeLimit(.minutes(1)))
struct FlowBuilderTests {
    @Test("A phase enum is ordered as declared, and a case's name is its link's")
    func phaseOrder() {
        #expect(JoinLink.intake < .takeover)
        #expect(JoinLink.takeover < .join)
        #expect(!(JoinLink.join < .intake))
        #expect(JoinLink.allCases.map(\.flowIndex) == [0, 1, 2])
        #expect(JoinLink.takeover.flowName == "takeover")
    }

    @Test("The chain lowers to the engine's definition: the links in order under their phases' names, the commit link, the holds")
    func lowering() {
        let flow = typedJoin()
        #expect(flow.name == "JoinLink")
        #expect(flow.links.count == 3)
        guard flow.links.count == 3 else { return }
        if case .validate(let name, let supersedes, let takesHold, _) = flow.links[0] {
            #expect(name == "intake")
            #expect(supersedes == nil)
            #expect(takesHold == "reservation")
        } else {
            Issue.record("link 0 isn't a validate link")
        }
        if case .gate(let name, let maxRuns, _) = flow.links[1] {
            #expect(name == "takeover")
            #expect(maxRuns == 2)
        } else {
            Issue.record("link 1 isn't a gate")
        }
        if case .prepare(let name, let deadline, let runsIn, _, _) = flow.links[2] {
            #expect(name == "join")
            #expect(deadline == nil)
            #expect(runsIn == .completion)
        } else {
            Issue.record("link 2 isn't a prepare link")
        }
        #expect(flow.commitLink == 2)
        #expect(flow.holds == ["reservation"])
        #expect(flow.kind == .flow)
    }

    @Test("A link's phase check: every case names one link, in order")
    func phaseCheck() {
        #expect(flowPhaseError([JoinLink.intake, .takeover, .join], flow: "join") == nil)
        #expect(flowPhaseError([JoinLink.intake, .join], flow: "join") != nil, "a phase with no link passed")
        #expect(flowPhaseError([JoinLink.intake, .join, .takeover], flow: "join") != nil, "links out of the declared order passed")
        #expect(flowPhaseError([JoinLink.intake, .takeover, .join, .join], flow: "join") != nil, "a phase naming two links passed")
        let message = flowPhaseError([TwoLink.second], flow: "two") ?? ""
        #expect(message.contains("second") && message.contains("first"), "\(message)")
    }

    @Test("The engine runs a typed flow to its end: each seam gets its typed value, the plan reaches apply, and the gate hands on that it waited")
    func runsToTheEnd() async {
        let seen = Seen()
        let actor = FlowProbeActor([typedJoin(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        #expect(await actor.reservations == 1)
        await actor.send(.release("leave"))
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7])
        #expect(await actor.reservations == 0, "the hold wasn't released at the end")
        #expect(await actor.flows.isEmpty)
        #expect(seen.all == ["intake plan 70", "gate waited true"])
        await actor.send(.end)
    }

    @Test("An exit gets the phase the instance stopped at: a drain while the gate waits answers from onDrain with .takeover")
    func exitGetsThePhase() async {
        let seen = Seen()
        let actor = FlowProbeActor([typedJoin(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await actor.send(.drain)
        await actor.send(.release("leave"))
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(seen.all.contains("drain at takeover, before the join: true"), "\(seen.all)")
        #expect(await actor.committed == [])
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("A typed link's scope: a second call of the same scope supersedes the first at its next seam")
    func typedScopeSupersedes() async {
        let actor = FlowProbeActor([typedJoin(scope: "alice")])
        let first = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let second = call(actor, 8)
        guard await actor.fixture.reach("barrier wait #2") else { return }
        await actor.send(.release("leave"))
        #expect(await answer(first) == "\(ProbeRefusal.superseded)")
        guard await actor.fixture.reach("at g8") else { return }
        actor.fixture.open("g8")
        #expect(await answer(second) == "success 8")
        #expect(await actor.committed == [8])
        await actor.send(.end)
    }

    // MARK: Delays, a gate's request and timer, flows with no caller

    @Test("An .after link: the instance parks on its timer, and the next link runs in the timer's step with the same value")
    func afterLink() async {
        let actor = FlowProbeActor([pausedFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        let parked = await theRecord(actor)
        #expect(parked?.link == 1)
        #expect(parked?.timerAt == TurnInstant(nanoseconds: 5_000_000_000))
        #expect(await actor.committed == [])
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "success 8")
        #expect(await actor.committed == [8])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A resume input that steps before the timer's instant isn't the timer's: the instance stays parked")
    func earlyResumeIsIgnored() async throws {
        let actor = FlowProbeActor([pausedFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        let id = try #require(await actor.flows.records.keys.first)
        actor.clock.advance(to: 4)
        await actor.send(.resume(id))
        guard await actor.fixture.reach("resumed #1") else { return }
        #expect(await theRecord(actor)?.timerAt != nil)
        #expect(await actor.committed == [])
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "success 8")
        await actor.send(.end)
    }

    @Test("The end while an instance is parked on an .after timer: the walk answers onDrain and leaves no record")
    func endWhileParkedOnATimer() async {
        let actor = FlowProbeActor([pausedFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await theRecord(actor)?.timerAt != nil)
        await actor.send(.end)
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(await actor.committed == [])
        #expect(await actor.flows.isEmpty)
    }

    @Test("MF-3 for a timer: a timer's step whose final check fails takes the timer off the record, which waits for the end")
    func failedCheckInATimerStep() async {
        let actor = FlowProbeActor([pausedFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        actor.board.fail("timer closed")
        actor.clock.advance(to: 5)
        guard await actor.fixture.reach("resumed #1") else { return }
        let record = await theRecord(actor)
        #expect(record?.timerAt == nil, "the record names a timer that already fired")
        #expect(record?.awaitingEnd == true)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("timer closed"))")
        #expect(await actor.flows.isEmpty)
    }

    @Test("A gate's .after: the gate runs again in the timer's step, told it was the timer, and hands on that it waited")
    func gateAfter() async {
        let seen = Seen()
        let actor = FlowProbeActor([recheckingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await theRecord(actor)?.timerAt == TurnInstant(nanoseconds: 2_000_000_000))
        #expect(seen.all == ["gate 7 first"], "the gate ran again in the step that ran it")
        actor.clock.advance(to: 2)
        #expect(await answer(task) == "success 7")
        #expect(seen.all == ["gate 7 first", "gate 7 timer"])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A gate's .request: the gate runs again with the result as its wake, and the carried value is still the previous link's")
    func gateRequest() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        #expect(await theRecord(actor)?.inFlight != nil)
        actor.fixture.open("r7")
        #expect(await answer(task) == "success 107")
        #expect(seen.all == ["gate 7 first", "gate 7 result(100)"])
        #expect(await actor.committed == [107])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A gate's request, (i): the seam checks run in the result's step before the body runs again: a drain that began meanwhile answers onDrain")
    func gateRequestSeamFirst() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        await actor.send(.drain)
        actor.fixture.open("r7")
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(seen.all == ["gate 7 first"], "the body ran again past the drain")
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A gate's request, (ii): a failed request takes onFailure with the gate's phase, and the body doesn't see it")
    func gateRequestFailure() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen, fails: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        actor.fixture.open("r7")
        #expect(await answer(task) == "\(ProbeFailure(value: 100))")
        #expect(seen.all == ["gate 7 first", "failure at check"])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A gate's request, (ii): one past its deadline takes onFailure with the deadline, and its late result only retires it")
    func gateRequestDeadline() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen, deadline: .seconds(5))])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
        #expect(seen.all == ["gate 7 first", "failure at check"])
        actor.fixture.open("r7")
        guard await actor.fixture.reach("late #1") else { return }
        #expect(await actor.flows.isEmpty)
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    @Test("A gate's request, (iii): each run counts toward maxRuns, a run woken by a result included")
    func gateRequestCountsRuns() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen, always: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        actor.fixture.open("r7")
        #expect(await answer(task) == "\(FlowError.gateBound(link: 0))")
        #expect(seen.all == ["gate 7 first", "gate 7 result(100)", "failure at check"])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A gate's request, (iv): the end while it is in flight answers onDrain, and its late result only retires it")
    func endWhileAGateRequestIsInFlight() async {
        let actor = FlowProbeActor([requestingFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        await actor.send(.end)
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(await actor.flows.records.isEmpty)
        actor.fixture.open("r7")
        guard await actor.fixture.reach("late #1") else { return }
        #expect(await actor.flows.isEmpty)
        #expect(await actor.committed == [])
    }

    @Test("A flow with no caller: a trigger begins it, its timer and its write run, and nobody is answered")
    func triggeredFlowRuns() async {
        let actor = FlowProbeActor([triggeredFlow()])
        await actor.send(.trigger(definition: 0, value: 3))
        #expect(await theRecord(actor)?.caller == nil)
        #expect(await theRecord(actor)?.timerAt != nil)
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("resumed #1") else { return }
        #expect(await actor.committed == [3])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }
}
