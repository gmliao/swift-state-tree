import Foundation
import SwiftStateTurns
import Testing

// #954 step 3: a flow's typed spelling (`Flow`, plan §3.1–§3.3) lowers to the engine's
// `FlowDefinition`, and the engine runs the lowered flow as it runs a hand-built one.


/// What a test reads back from a link's or an exit's closure.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}

/// The probe's ask: its worker (`probeWork`) returns `value`, an `Int`.
private func ask(_ gate: String, _ value: Int, fails: Bool = false) -> ProbeRequest {
    ProbeRequest(gate: gate, value: value, fails: fails)
}

private func typedJoin(_ seen: Seen = Seen(), scope: String? = nil) -> FlowDefinition<FlowProbeMachine> {
    typedJoinFlow(seen, scope: scope).definition
}

/// The join's shape (plan §3.1) in the typed spelling: intake (a reservation and the scope),
/// the takeover gate, the commit link.
private func typedJoinFlow(_ seen: Seen = Seen(), scope: String? = nil) -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    var supersedes: (@Sendable (Int) -> FlowScope)?
    if let scope { supersedes = { _ in FlowScope(scope) } }
    return FlowProbeMachine.flow("JoinLink", call: Int.self)
        .validate("intake", yields: Int.self, supersedes: supersedes, acquires: "reservation") { _, call -> FlowVerdict<Int> in
            .accept(call * 10)
        } apply: { model, call, plan in
            seen.note("intake plan \(plan)")
            model.reservations += 1
            return call
        }
        .gate("takeover", yields: Int.self, maxRuns: 2) { _, admitted, wake in
            wake.isFirst ? .wait("leave") : .open(admitted)
        }
        .prepare("join", resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, gated in
            seen.note("gate waited \(gated.waited)")
            return ask("g\(gated.value)", gated.value)
        } run: { try await probeWork($0, $1) } validate: { _, resolved -> FlowVerdict<Void> in
            .accept(())
        } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, label in
            seen.note("drain at \(label), before the join: \(label != "join")")
            return .refused(ProbeRefusal.landShuttingDown)
        }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, label, error in
            seen.note("failure at \(label)")
            return .failed(error)
        }
        .acquires("reservation")
        .end()
}


/// A flow with a delay between two links: intake, five seconds, then the write.
private func pausedFlow() -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("PauseLink", call: Int.self)
        .apply("intake", yields: Int.self) { _, call in call + 1 }
        .after("pause", delay: .seconds(5))
        .apply("done", yields: Int.self) { model, value in
            model.committed.append(value)
            return value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

/// Where the gate sits after the `.after` link.
enum GatePlacement: String, CaseIterable, Sendable {
    case direct, throughAnApply, throughAValidate
    var bumps: Bool { self != .direct }
}

private func gateAfterADelay(_ seen: Seen, waits: Bool, _ placement: GatePlacement) -> FlowDefinition<FlowProbeMachine> {
    switch placement {
    case .direct: gateAfterADelay(seen, waits: waits)
    case .throughAnApply: gateAfterADelayAndALink(seen, waits: waits, validates: false)
    case .throughAValidate: gateAfterADelayAndALink(seen, waits: waits, validates: true)
    }
}


/// A gate right after an `.after` link. `waits`: the gate waits on "leave" on its first run;
/// otherwise it opens at once.
private func gateAfterADelay(_ seen: Seen, waits: Bool) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("AfterGateLink", call: Int.self)
        .after("pause", delay: .seconds(5))
        .gate("check", yields: Int.self, maxRuns: 2) { _, value, wake in
            seen.note("gate \(wake)")
            return wake.isFirst && waits ? .wait("leave") : .open(value)
        }
        .apply("done", yields: Int.self) { _, gated in
            seen.note("waited \(gated.waited)")
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

/// A `.wait` on "leave" as the flow's first link, with a timeout (5d-pre item 5).
private func waitingFlow(_ seen: Seen) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("WaitLink", call: Int.self)
        .wait("leave", key: { _, _ in "leave" }, timeout: .seconds(5))
        .apply("done", yields: Int.self) { _, gated in
            seen.note("waited \(gated.waited)")
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, label, error in
            seen.note("failure at \(label)")
            return .failed(error)
        }
        .end().definition
}

/// The same with a synchronous link between the `.after` link and the gate: an `.apply`, or a
/// `.validate`.
private func gateAfterADelayAndALink(_ seen: Seen, waits: Bool, validates: Bool) -> FlowDefinition<FlowProbeMachine> {
    let paused = FlowProbeMachine.flow("AfterApplyGateLink", call: Int.self)
        .after("pause", delay: .seconds(5))
    let bumped = validates
        ? paused.validate("bump", yields: Int.self) { _, _ -> FlowVerdict<Int> in .accept(1) } apply: { _, value, plan in value + plan }
        : paused.apply("bump", yields: Int.self) { _, value in value + 1 }
    return bumped
        .gate("check", yields: Int.self, maxRuns: 2) { _, value, wake in
            seen.note("gate \(wake)")
            return wake.isFirst && waits ? .wait("leave") : .open(value)
        }
        .apply("done", yields: Int.self) { _, gated in
            seen.note("waited \(gated.waited)")
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}


/// One request link that commits: its worker (`probeWork`) waits at "a<value>", then returns it.
private func askingFlow(_ name: String) -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    FlowProbeMachine.flow(name, call: Int.self)
        .prepare("ask", resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, value in
            ProbeRequest(gate: "a\(value)", value: value)
        } run: { try await probeWork($0, $1) } validate: { _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, resolved, _ in resolved }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

/// A gate that checks again after two seconds, then opens.
private func recheckingFlow(_ seen: Seen = Seen()) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("GateLink", call: Int.self)
        .gate("check", yields: Int.self, maxRuns: 2) { _, value, wake in
            seen.note("gate \(value) \(wake)")
            return wake.isFirst ? .after(.seconds(2)) : .open(value)
        }
        .apply("done", yields: Int.self) { model, gated in
            seen.note("waited \(gated.waited)")
            model.committed.append(gated.value)
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

/// A gate that files a request and opens on its result: the carried value plus what the request
/// resolved to. `fails`: the request fails. `always`: it files a request on every run, each at a
/// gate of its own ("r7", then "r100", "r101", …), so a run that shouldn't happen parks.
/// `delayFirst`: its first run arms a two-second timer, and the timer's run files the request.
private func requestingFlow(_ seen: Seen = Seen(), fails: Bool = false, always: Bool = false,
                            deadline: Duration? = nil, delayFirst: Bool = false) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("GateLink", call: Int.self)
        .gate("check", resolving: Int.self, yields: Int.self, maxRuns: delayFirst ? 3 : 2, run: { try await probeWork($0, $1) }) { _, value, wake in
            seen.note("gate \(value) \(wake)")
            if delayFirst, wake.isFirst { return .after(.seconds(2)) }
            if case .result(let resolved) = wake {
                return always ? .request(ask("r\(resolved)", resolved + 1), deadline: deadline) : .open(value + resolved)
            }
            return .request(ask("r\(value)", 100, fails: fails), deadline: deadline)
        }
        .apply("done", yields: Int.self) { model, gated in
            model.committed.append(gated.value)
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, label, error in
            seen.note("failure at \(label)")
            return .failed(error)
        }
        .end().definition
}


private func triggeredFlow() -> FlowDefinition<FlowProbeMachine> { triggeredTypedFlow().definition }

/// A flow with no caller: a delay, then a write.
private func triggeredTypedFlow() -> TypedFlow<FlowProbeMachine, FlowTrigger, Int> {
    FlowProbeMachine.flow("TriggerLink", trigger: Int.self)
        .after("wait", delay: .seconds(1))
        .apply("write", yields: Int.self) { model, value in
            model.committed.append(value)
            return value
        }
        .onDrain { _, _ in .done(0) }
        .unsuperseded()
        .uncancellable()
        .onFailure { _, _, error in .failed(error) }
        .end()
}


/// A flow that begins with a `String`: the probe's begin hands it an `Int`.
private func stringCallFlow(_ seen: Seen) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("OneLink", call: String.self)
        .apply("only", yields: Int.self) { _, text in
            seen.note("link ran")
            return text.count
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in
            seen.note("onFailure ran")
            return .failed(error)
        }
        .end().definition
}

/// A `.prepare` link that resolves a `String`: the probe's worker returns an `Int`.
private func stringResultFlow(_ seen: Seen, runsIn: FlowRunsIn = .completion) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("OneLink", call: Int.self)
        .prepare("only", resolving: String.self, yields: Int.self, runsIn: runsIn) { _, value in
            ProbeRequest(gate: "s\(value)", value: value, hostAnswers: true)
        } run: { _, _ in "unused: the host answers" } validate: { _, text -> FlowVerdict<Void> in
            seen.note("link ran")
            return .accept(())
        } apply: { _, text, _ in text.count }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in
            seen.note("onFailure ran")
            return .failed(error)
        }
        .end().definition
}

/// A gate that resolves a `String`: the probe's worker returns an `Int`.
private func stringGateFlow(_ seen: Seen) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("GateLink", call: Int.self)
        .gate("check", resolving: String.self, yields: Int.self, maxRuns: 2, run: { (_: ProbeRequest, _) in "unused: the host answers" }) { _, value, wake in
            if case .result(let text) = wake {
                seen.note("link ran")
                return .open(text.count)
            }
            return .request(ProbeRequest(gate: "s\(value)", value: value, hostAnswers: true))
        }
        .apply("done", yields: Int.self) { _, gated in gated.value }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in
            seen.note("onFailure ran")
            return .failed(error)
        }
        .end().definition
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
    @Test("The chain lowers to the engine's definition: the links in order under their labels, the commit link, the acquires")
    func lowering() {
        let flow = typedJoin()
        #expect(flow.name == "JoinLink")
        #expect(flow.links.count == 3)
        guard flow.links.count == 3 else { return }
        if case .validate(let name, let supersedes, let acquires, _) = flow.links[0] {
            #expect(name == "intake")
            #expect(supersedes == nil)
            #expect(acquires == "reservation")
        } else {
            Issue.record("link 0 isn't a validate link")
        }
        if case .gate(let name, let maxRuns, _, _, _) = flow.links[1] {
            #expect(name == "takeover")
            #expect(maxRuns == 2)
        } else {
            Issue.record("link 1 isn't a gate")
        }
        if case .prepare(let name, let deadline, let runsIn, _, _, _) = flow.links[2] {
            #expect(name == "join")
            #expect(deadline == nil)
            #expect(runsIn == .completion)
        } else {
            Issue.record("link 2 isn't a prepare link")
        }
        #expect(flow.commitLink == 2)
        #expect(flow.call?.name == "Int")
        #expect(flow.acquires == ["reservation"])
        #expect(flow.kind == .flow)
    }

    @Test("runsDuringDrain() declares the flow runs during a drain; without it the engine's default stands (#1208)")
    func runsDuringDrainLowersToTheDefinition() {
        #expect(triggeredFlow().refusesDuringDrain == nil)
        let runs = FlowProbeMachine.flow("TriggerLink", trigger: Int.self)
            .after("wait", delay: .seconds(1))
            .apply("write", yields: Int.self) { _, value in value }
            .onDrain { _, _ in .done(0) }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .runsDuringDrain()
            .end()
        #expect(runs.definition.refusesDuringDrain == false)
        #expect(!runs.definition.passesDrainSeams, "the begin-only form passed a later seam")
        let everySeam = FlowProbeMachine.flow("TriggerLink", trigger: Int.self)
            .after("wait", delay: .seconds(1))
            .apply("write", yields: Int.self) { _, value in value }
            .onDrain { _, _ in .done(0) }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .runsDuringDrain(.everySeam)
            .end()
        #expect(everySeam.definition.refusesDuringDrain == false)
        #expect(everySeam.definition.passesDrainSeams)
    }

    @Test("A flow's label check: each label names one link")
    func labelCheck() {
        #expect(flowLabelError(["intake", "takeover", "join"], flow: "join") == nil)
        let message = flowLabelError(["intake", "join", "takeover", "join"], flow: "join") ?? ""
        #expect(message.contains("[\"join\"] label more than one"), "\(message)")
    }

    @Test("A duplicate label stops the process at end(), naming the flow")
    func aDuplicateLabelStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowProbeMachine.flow("twice", call: Int.self)
                .apply("same", yields: Int.self) { _, call in call }
                .apply("same", yields: Int.self) { _, call in call }
                .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
                .unsuperseded()
                .onCancelled { _, _ in .failed(CancellationError()) }
                .onFailure { _, _, error in .failed(error) }
                .end()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow twice") && text.contains("label more than one"), "\(text)")
    }

    @Test("A flow's scope check: .unsuperseded() is refused on a flow with a link that claims a scope")
    func scopeCheck() {
        #expect(flowScopeError(unsuperseded: true, claimsScope: false, flow: "join") == nil)
        #expect(flowScopeError(unsuperseded: false, claimsScope: true, flow: "join") == nil)
        let message = flowScopeError(unsuperseded: true, claimsScope: true, flow: "join") ?? ""
        #expect(message.contains("join") && message.contains("supersedes"), "\(message)")
    }

    @Test("A flow's holds check: each hold a link takes is declared, and each declared hold is taken")
    func holdsCheck() {
        #expect(flowAcquiresError(declared: [], taken: [], flow: "join") == nil)
        #expect(flowAcquiresError(declared: ["reservation"], taken: ["reservation"], flow: "join") == nil)
        #expect(flowAcquiresError(declared: [], taken: ["reservation"], flow: "join") != nil, "an undeclared hold passed")
        #expect(flowAcquiresError(declared: ["reservation"], taken: [], flow: "join") != nil, "a hold no link takes passed")
        #expect(flowAcquiresError(declared: ["seat"], taken: ["reservation"], flow: "join") != nil, "a hold under another name passed")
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

    @Test("An exit gets the label of the link the instance stopped at: a drain while the gate waits answers from onDrain with takeover")
    func exitGetsTheLabel() async {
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
        // D27: the instant came from part 1's sample; the commit only armed it.
        #expect(await actor.flows.commitClockReads == 0)
        actor.clock.advance(to: 5)
        guard await actor.fixture.reach("timer #1") else { return }
        // The timer's step ran the next link and ended the instance.
        let ended = await actor.flows.isEmpty
        #expect(await actor.committed == [8])
        #expect(ended)
        guard ended else {
            await actor.send(.end)
            return
        }
        #expect(await answer(task) == "success 8")
        await actor.send(.end)
    }

    @Test("A timer is told by its instant: a timer input for another instant and a resume input leave the instance parked, and the armed one fires with no clock read")
    func timerIdentity() async throws {
        let actor = FlowProbeActor([pausedFlow()])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        let id = try #require(await actor.flows.records.keys.first)
        let armed = TurnInstant(nanoseconds: 5_000_000_000)
        await actor.send(.timer(id, at: TurnInstant(nanoseconds: 4_000_000_000)))
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(await theRecord(actor)?.timerAt == armed, "a stale timer's input fired the timer")
        // The clock moves first: a resume that got through would run the `.after` link again and
        // arm a later instant, in a commit of its own.
        actor.clock.advance(to: 1)
        let commits = await actor.flows.commits
        await actor.send(.resume(id))
        guard await actor.fixture.reach("resumed #1") else { return }
        #expect(await theRecord(actor)?.timerAt == armed, "a resume input the engine didn't queue ran the link again")
        #expect(await actor.flows.commits == commits, "a resume input the engine didn't queue stepped the instance")
        #expect(await actor.committed == [])
        #expect(await actor.flows.staleTimers == 1)
        // The clock is short of the instant: the engine takes the input's instant, and reads no
        // clock in the timer's step (D27).
        let clockReads = actor.fixture.count(of: "clock read")
        await actor.send(.timer(id, at: armed))
        guard await actor.fixture.reach("timer #2") else { return }
        #expect(actor.fixture.count(of: "clock read") == clockReads, "the timer's step read the clock")
        #expect(await actor.flows.commitClockReads == 0)
        #expect(await actor.committed == [8])
        #expect(await answer(task) == "success 8")
        await actor.send(.end)
    }

    @Test("A gate after an .after link runs for the first time: the link's timer isn't the gate's wake", arguments: GatePlacement.allCases)
    func gateAfterAnAfterLink(_ placement: GatePlacement) async {
        let seen = Seen()
        let actor = FlowProbeActor([gateAfterADelay(seen, waits: true, placement)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        actor.clock.advance(to: 5)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(seen.all == ["gate first"])
        #expect(await theRecord(actor)?.waitKey == "leave", "the gate opened without waiting")
        await actor.send(.release("leave"))
        #expect(await answer(task) == "success \(placement.bumps ? 8 : 7)")
        #expect(seen.all == ["gate first", "gate released", "waited true"])
        await actor.send(.end)
    }

    @Test(".wait parks the caller on its key and opens with the same value when the wait is released")
    func aWaitOpensOnRelease() async {
        let seen = Seen()
        let actor = FlowProbeActor([waitingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await theRecord(actor)?.waitKey == "leave", "the wait didn't park")
        await actor.send(.release("leave"))
        #expect(await answer(task) == "success 7")
        #expect(seen.all == ["waited true"])
        await actor.send(.end)
    }

    @Test(".wait's timeout doesn't open it: the instance ends with .deadline through onFailure, as any gate's wait")
    func aWaitTimesOut() async {
        let seen = Seen()
        let actor = FlowProbeActor([waitingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
        #expect(seen.all == ["failure at leave"])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A gate after an .after link that opens on its first run hands on that it didn't wait", arguments: GatePlacement.allCases)
    func gateAfterAnAfterLinkDidNotWait(_ placement: GatePlacement) async {
        let seen = Seen()
        let actor = FlowProbeActor([gateAfterADelay(seen, waits: false, placement)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        actor.clock.advance(to: 5)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(seen.all == ["gate first", "waited false"])
        #expect(await answer(task) == "success \(placement.bumps ? 8 : 7)")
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
        guard await actor.fixture.reach("timer #1") else { return }
        let record = await theRecord(actor)
        #expect(record?.timerAt == nil, "the record names a timer that already fired")
        #expect(record?.awaitingEnd == true)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("timer closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.flows.isEmpty)
    }

    @Test("A gate's .after: the gate runs again in the timer's step, told it was the timer, and hands on that it waited")
    func gateAfter() async {
        let seen = Seen()
        let actor = FlowProbeActor([recheckingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await theRecord(actor)?.timerAt == TurnInstant(nanoseconds: 2_000_000_000))
        #expect(await actor.flows.commitClockReads == 0)
        #expect(seen.all == ["gate 7 first"], "the gate ran again in the step that ran it")
        actor.clock.advance(to: 2)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(seen.all == ["gate 7 first", "gate 7 timer", "waited true"])
        #expect(await actor.flows.isEmpty)
        #expect(await answer(task) == "success 7")
        await actor.send(.end)
    }

    @Test("The end while an instance is parked on a gate's .after: the walk answers onDrain and leaves no record")
    func endWhileParkedOnAGatesTimer() async {
        let seen = Seen()
        let actor = FlowProbeActor([recheckingFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        #expect(await theRecord(actor)?.timerAt != nil)
        await actor.send(.end)
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(seen.all == ["gate 7 first"])
        #expect(await actor.committed == [])
        #expect(await actor.flows.isEmpty)
    }

    @Test("A timer that fired is off the record: an instance that parks again after its timer names no timer")
    func firedTimerLeavesTheRecord() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen, delayFirst: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("begun #1") else { return }
        actor.clock.advance(to: 2)
        guard await actor.fixture.reach("at r7") else { return }
        let parked = await theRecord(actor)
        #expect(parked?.timerAt == nil, "the record names a timer that already fired")
        #expect(parked?.inFlight != nil)
        #expect(parked?.runs == 2)
        actor.fixture.open("r7")
        #expect(await answer(task) == "success 107")
        #expect(seen.all == ["gate 7 first", "gate 7 timer", "gate 7 result(100)"])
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

    @Test("A gate's request, (ii): a failed request takes onFailure with the gate's label, and the body doesn't see it")
    func gateRequestFailure() async {
        let seen = Seen()
        let actor = FlowProbeActor([requestingFlow(seen, fails: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at r7") else { return }
        actor.fixture.open("r7")
        guard await actor.fixture.reach("result #1") else { return }
        // The result's step ended the instance.
        let ended = await actor.flows.isEmpty
        #expect(ended)
        guard ended else {
            await actor.send(.end)
            return
        }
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
        #expect(await theRecord(actor)?.runs == 1)
        actor.fixture.open("r7")
        // The second run filed a request at a gate of its own, and is parked there.
        guard await actor.fixture.reach("at r100") else { return }
        let runs = await theRecord(actor)?.runs
        #expect(runs == 2, "a run woken by a result wasn't counted")
        guard runs == 2 else {
            await actor.send(.end)
            return
        }
        actor.fixture.open("r100")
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
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(await actor.committed == [3])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    // MARK: The host's side of a typed flow: its start, and the values the host fills

    @Test("A typed start begins its flow: a caller's with the call's caller, a trigger's with none")
    func typedStarts() async {
        var set = FlowSet<FlowProbeMachine>()
        let join = set.add(typedJoinFlow())
        let trigger = set.add(triggeredTypedFlow())
        let actor = FlowProbeActor(set.definitions)
        let task = Task { try await actor.sendAndWait(.call(join, value: 7), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await actor.send(.release("leave"))
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        await actor.send(.fire(trigger, value: 3))
        #expect(await theRecord(actor)?.definition == 1)
        #expect(await theRecord(actor)?.caller == nil)
        actor.clock.advance(to: 1)
        guard await actor.fixture.reach("timer #1") else { return }
        #expect(await actor.committed == [7, 3])
        await actor.send(.end)
    }

    @Test("A flow begun with a value of another type than its call ends with the framework's answer: no link and no exit body runs, and the land goes on")
    func beginMismatch() async {
        let seen = Seen()
        let actor = FlowProbeActor([stringCallFlow(seen), pausedFlow()])
        let task = call(actor, 7)
        #expect(await answer(task) == "\(FlowError.mismatch(link: 0, expected: "String", got: "Int"))")
        #expect(seen.all == [])
        #expect(await actor.flows.isEmpty)
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 framework(mismatch(link: 0, expected: \"String\", got: \"Int\"))"])
        #endif
        #expect(await actor.flows.mismatches == 1)
        #expect(await actor.flows.landFailure == nil)
        // The land goes on: another flow begins.
        let next = Task { try await actor.sendAndWait(.begin(definition: 1, value: 1), cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("begun #2") else { return }
        #expect(await theRecord(actor)?.timerAt != nil)
        await actor.send(.end)
        _ = await answer(next)
    }

    @Test("A .prepare link's result of another type than it resolves ends the instance with the framework's answer, before validate runs")
    func prepareResultMismatch() async {
        let seen = Seen()
        let actor = FlowProbeActor([stringResultFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at s7") else { return }
        actor.fixture.open("s7")
        guard await actor.fixture.reach("result #1") else { return }
        #expect(await actor.flows.isEmpty)
        #expect(await answer(task) == "\(FlowError.mismatch(link: 0, expected: "String", got: "Int"))")
        #expect(seen.all == [])
        #expect(await actor.flows.mismatches == 1)
        #expect(await actor.flows.landFailure == nil)
        await actor.send(.end)
    }

    @Test("The result's check comes after the seam checks: a mismatched result with a drain pending answers onDrain")
    func resultMismatchAfterTheSeam() async {
        let seen = Seen()
        let actor = FlowProbeActor([stringResultFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at s7") else { return }
        await actor.send(.drain)
        actor.fixture.open("s7")
        guard await actor.fixture.reach("result #1") else { return }
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(await actor.flows.mismatches == 0)
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("A mismatched result of a runsIn: .inputTurn link ends the instance in the completion's step: nothing is appended as the land's input")
    func inputTurnResultMismatch() async {
        let seen = Seen()
        let actor = FlowProbeActor([stringResultFlow(seen, runsIn: .inputTurn)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at s7") else { return }
        actor.fixture.open("s7")
        guard await actor.fixture.reach("result #1") else { return }
        let flows = await actor.flows
        #expect(flows.nextInputTurn == 0, "the mismatched result became a land input")
        #expect(flows.inputTurns.isEmpty)
        #expect(flows.isEmpty)
        #expect(await answer(task) == "\(FlowError.mismatch(link: 0, expected: "String", got: "Int"))")
        #expect(seen.all == [])
        await actor.send(.end)
    }

    @Test("A gate's result of another type than it resolves ends the instance with the framework's answer, before the body runs again")
    func gateResultMismatch() async {
        let seen = Seen()
        let actor = FlowProbeActor([stringGateFlow(seen)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at s7") else { return }
        actor.fixture.open("s7")
        guard await actor.fixture.reach("result #1") else { return }
        #expect(await actor.flows.isEmpty)
        #expect(await answer(task) == "\(FlowError.mismatch(link: 0, expected: "String", got: "Int"))")
        #expect(seen.all == [])
        await actor.send(.end)
    }

    @Test("A caller's flow begun with no caller is refused at the begin: the framework's answer, and no link runs")
    func callersFlowBegunWithNoCaller() async {
        let seen = Seen()
        let actor = FlowProbeActor([typedJoin(seen)])
        await actor.send(.trigger(definition: 0, value: 7))
        #expect(await actor.flows.isEmpty)
        #expect(seen.all == [], "a link ran before the origin was checked")
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 framework(noCaller(link: 0))"])
        #endif
        #expect(await actor.flows.mismatches == 1)
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.landFailure == nil)
        await actor.send(.end)
    }

    @Test("A trigger's flow begun with a caller is refused at the begin: the caller gets the framework's answer, not the flow's value")
    func triggersFlowBegunWithACaller() async {
        let actor = FlowProbeActor([triggeredFlow()])
        let task = call(actor, 3)
        guard await actor.fixture.reach("begun #1") else { return }
        // Read the begin's step first: a caller that was let in parks on the flow's timer, and
        // its answer would only come at the hang bound.
        let refused = await actor.flows.isEmpty
        #expect(refused, "the trigger's flow began with a caller")
        #expect(await actor.flows.mismatches == 1)
        guard refused else {
            await actor.send(.end)
            return
        }
        #expect(await answer(task) == "\(FlowError.callerOfATrigger)")
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    @Test("A hand-built definition states no origin: begun with no caller, it ends where its gate would park one")
    func handBuiltGateWithNoCaller() async {
        let seen = Seen()
        let gate: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
            seen.note("gate ran")
            return wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
        }
        let definition = FlowDefinition<FlowProbeMachine>(
            name: "handBuilt", links: [gate],
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in
                seen.note("onFailure ran")
                return .failed(error)
            })
        let actor = FlowProbeActor([definition])
        await actor.send(.trigger(definition: 0, value: 7))
        #expect(await actor.flows.isEmpty)
        #expect(seen.all == ["gate ran"])
        #expect(await actor.flows.mismatches == 1)
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 framework(noCaller(link: 0))"])
        #endif
        await actor.send(.end)
    }

    @Test("The builder counts each link that claims a scope, which is what end() checks")
    func claimsCount() {
        let none = FlowProbeMachine.flow("TwoLink", call: Int.self)
            .validate("first", yields: Int.self) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, call, _ in call }
        let one = FlowProbeMachine.flow("TwoLink", call: Int.self)
            .validate("first", yields: Int.self, supersedes: { FlowScope("item-\($0)") }) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, call, _ in call }
        // D46's shape: one scope per item, then one for the group.
        let two = one
            .validate("second", yields: Int.self, supersedes: { _ in FlowScope("group") }) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, call, _ in call }
        #expect(none.claimingLinks == 0)
        #expect(one.claimingLinks == 1)
        #expect(two.claimingLinks == 2)
        #expect(flowClaimsError(claims: two.claimingLinks, flow: "two") != nil, "a flow with two claiming links would build")
    }

    @Test("A flow's claims check: at most one link claims a scope")
    func claimsCheck() {
        #expect(flowClaimsError(claims: 0, flow: "join") == nil)
        #expect(flowClaimsError(claims: 1, flow: "join") == nil)
        let message = flowClaimsError(claims: 2, flow: "join") ?? ""
        #expect(message.contains("join") && message.contains("2 links"), "\(message)")
    }

    @Test("A request's call run on another host's flows stops the process, naming both flows (Review S1 on #1223)")
    func aCallOfAnotherSetStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            var mine = FlowSet<FlowProbeMachine>()
            let start = mine.add(askingFlow("Asks"))
            var other = FlowSet<FlowProbeMachine>()
            _ = other.add(askingFlow("Others"))
            let filing = FlowProbeActor(mine.definitions)
            let foreign = FlowProbeActor(other.definitions)
            let task = Task { try await filing.sendAndWait(.call(start, value: 7), cancellation: .ignoresCancel) }
            guard await filing.fixture.reach("at a7"), let (seam, call) = filing.calls.all.first else { return }
            // The call goes to a host whose flow at the same index and link is another add's.
            _ = await foreign.flowRun(seam, call, behavior: foreign.behavior)
            task.cancel()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow Asks's request") && text.contains("flow Others at index 0"), "\(text)")
    }

    @Test("A request's call run on another set's flow of the same name at the same index stops the process: the owner token decides (Review M4 on #1223)")
    func aCallOfAnotherSetWithTheSameNameStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            // Both sets add `askingFlow("Asks")` first, so index, link and name all match and
            // only the owner token tells the two registrations apart.
            var mine = FlowSet<FlowProbeMachine>()
            let start = mine.add(askingFlow("Asks"))
            var other = FlowSet<FlowProbeMachine>()
            _ = other.add(askingFlow("Asks"))
            let filing = FlowProbeActor(mine.definitions)
            let foreign = FlowProbeActor(other.definitions)
            let task = Task { try await filing.sendAndWait(.call(start, value: 7), cancellation: .ignoresCancel) }
            guard await filing.fixture.reach("at a7"), let (seam, call) = filing.calls.all.first else { return }
            // Open the foreign host's gate first: without the token check the run completes and
            // the process exits cleanly (a red result), instead of parking on the gate forever.
            foreign.fixture.open("a7")
            _ = await foreign.flowRun(seam, call, behavior: foreign.behavior)
            task.cancel()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow Asks's request") && text.contains("flow Asks at index 0"), "\(text)")
    }

    @Test("end() stops on a flow with no link, naming it (Review S4 on #1223)")
    func anEmptyChainStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowProbeMachine.flow("empty", trigger: Int.self)
                .onDrain { _, _ in .done(0) }
                .unsuperseded()
                .uncancellable()
                .onFailure { _, _, error in .failed(error) }
                .end()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow empty") && text.contains("no link"), "\(text)")
    }

    @Test("A teardown needs .unsuperseded() and acquires nothing (#1380)")
    func teardownCheck() {
        #expect(flowTeardownError(isTeardown: false, unsuperseded: false, acquires: ["r"], flow: "plain") == nil)
        #expect(flowTeardownError(isTeardown: true, unsuperseded: true, acquires: [], flow: "td") == nil)
        let loose = flowTeardownError(isTeardown: true, unsuperseded: false, acquires: [], flow: "td") ?? ""
        #expect(loose.contains("flow td") && loose.contains("unsuperseded"), "\(loose)")
        let holding = flowTeardownError(isTeardown: true, unsuperseded: true, acquires: ["r"], flow: "td") ?? ""
        #expect(holding.contains("flow td") && holding.contains("acquires"), "\(holding)")
    }

    @Test("end() stops on a .teardown() flow that isn't .unsuperseded(), naming it (#1380)")
    func aSupersedableTeardownStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowProbeMachine.flow("td", trigger: Int.self)
                .apply("done", yields: Int.self) { _, value in value }
                .onDrain { _, _ in .done(0) }
                .onSuperseded { _, _ in .done(0) }
                .uncancellable()
                .onFailure { _, _, error in .failed(error) }
                .teardown()
                .end()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow td") && text.contains(".teardown() needs .unsuperseded()"), "\(text)")
    }

    @Test("end() stops on a .teardown() flow that acquires, naming it (#1380)")
    func anAcquiringTeardownStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowProbeMachine.flow("td", call: Int.self)
                .validate("intake", yields: Int.self, supersedes: nil, acquires: "reservation") { _, call -> FlowVerdict<Int> in .accept(call) }
                    apply: { _, call, _ in call }
                .onDrain { _, _ in .done(0) }
                .unsuperseded()
                .onCancelled { _, _ in .failed(CancellationError()) }
                .onFailure { _, _, error in .failed(error) }
                .acquires("reservation")
                .teardown()
                .end()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow td") && text.contains("acquires nothing"), "\(text)")
    }

    @Test("A start made by another set stops the process, naming its flow and the flow at its index")
    func startOfAnotherSet() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            var mine = FlowSet<FlowProbeMachine>()
            _ = mine.add(typedJoinFlow())
            var other = FlowSet<FlowProbeMachine>()
            let foreign = other.add(triggeredTypedFlow())
            // `foreign` is at index 0 of its own set, where this host has the join.
            let actor = FlowProbeActor(mine.definitions)
            await actor.send(.fire(foreign, value: 3))
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow TriggerLink") && text.contains("flow JoinLink from another add"), "\(text)")
    }

    @Test("end() stops on a flow whose two validate links both claim a scope, one of each spelling, and names the count")
    func twoClaimingLinksStop() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            // D46's shape: one scope per item, then one for the group. The second link is the
            // commit link's spelling, so both `validate` forms are counted.
            _ = FlowProbeMachine.flow("TwoLink", call: Int.self)
                .validate("first", yields: Int.self, supersedes: { FlowScope("item-\($0)") }) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, call, _ in call }
                .validate("second", yields: Int.self, commits: .cancelContract, supersedes: { _ in FlowScope("group") }) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, call, _ in call }
                .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
                .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
                .onCancelled { _, _ in .failed(CancellationError()) }
                .onFailure { _, _, error in .failed(error) }
                .end()
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow TwoLink") && text.contains("2 links claim a scope"), "\(text)")
    }

    @Test("A caller's start made by another set stops the process too, naming both flows")
    func callersStartOfAnotherSet() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            var mine = FlowSet<FlowProbeMachine>()
            _ = mine.add(triggeredTypedFlow())
            var other = FlowSet<FlowProbeMachine>()
            let foreign = other.add(typedJoinFlow())
            // `foreign` is at index 0 of its own set, where this host has the trigger's flow.
            let actor = FlowProbeActor(mine.definitions)
            _ = try? await actor.sendAndWait(.call(foreign, value: 7), cancellation: .ignoresCancel)
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow JoinLink") && text.contains("flow TriggerLink from another add"), "\(text)")
    }

    @Test("A start of a twin set stops the process: the same flow at the same index of another set isn't this host's")
    func startOfATwinSet() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            // Two sets built alike: the same flow, index, origin, call type and name.
            var mine = FlowSet<FlowProbeMachine>()
            _ = mine.add(triggeredTypedFlow())
            var twin = FlowSet<FlowProbeMachine>()
            let foreign = twin.add(triggeredTypedFlow())
            let actor = FlowProbeActor(mine.definitions)
            await actor.send(.fire(foreign, value: 3))
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow TriggerLink from another add"), "\(text)")
    }

    @Test("A start of a diverged copy stops the process: two copies of a set that each added a flow afterwards don't share that start")
    func startOfADivergedCopy() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            var base = FlowSet<FlowProbeMachine>()
            _ = base.add(typedJoinFlow())
            // Two copies, each adding its own flow at index 1.
            var mine = base
            _ = mine.add(triggeredTypedFlow())
            var theirs = base
            let foreign = theirs.add(triggeredTypedFlow())
            let actor = FlowProbeActor(mine.definitions)
            await actor.send(.fire(foreign, value: 3))
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow TriggerLink from another add"), "\(text)")
    }

    @Test("A copy of a set keeps the starts made before it: a flow added to the base begins in a copy that added more")
    func startOfTheBaseInACopy() async {
        var base = FlowSet<FlowProbeMachine>()
        let trigger = base.add(triggeredTypedFlow())
        var copy = base
        _ = copy.add(typedJoinFlow())
        let actor = FlowProbeActor(copy.definitions)
        await actor.send(.fire(trigger, value: 3))
        #expect(await theRecord(actor)?.definition == 0)
        #expect(await theRecord(actor)?.timerAt != nil)
        await actor.send(.end)
    }

    @Test("A start's check: its index is in the host's flows, and the flow there is the start's own")
    func startCheck() {
        let mine = [(name: "join", sameAdd: true), (name: "leave", sameAdd: true)]
        #expect(flowStartError(index: 1, name: "leave", definitions: mine) == nil)
        let outOfRange = flowStartError(index: 2, name: "leave", definitions: mine) ?? ""
        #expect(outOfRange.contains("leave") && outOfRange.contains("2 flows"), "\(outOfRange)")
        // The same index and the same name, in another set: the name doesn't make it this set's.
        let twin = flowStartError(index: 1, name: "leave", definitions: [(name: "join", sameAdd: false), (name: "leave", sameAdd: false)]) ?? ""
        #expect(twin.contains("flow leave from another add"), "\(twin)")
    }
}
