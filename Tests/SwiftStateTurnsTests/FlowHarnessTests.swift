import Foundation
// `@testable`: the cases that seed a broken table build a `FlowRecord` and a `FlowSeam`.
@testable import SwiftStateTurns
import SwiftStateTurnsTesting
import Testing

// #954 step 3c (plan §6): `FlowHarness`. One link of a flow run by name against a model, with no
// actor, core or hold; and the invariants a flow host's model satisfies after a run.

private enum HarnessLink: FlowPhase { case intake, takeover, join }
private enum HarnessPause: FlowPhase { case bump, pause }

/// The join's shape: intake validates and takes a reservation under the player's scope, the
/// takeover gate waits for the leave, the commit link files a request and writes its result.
private func harnessJoin(timeout: Duration? = nil) -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    Flow(HarnessLink.self, on: FlowProbeMachine.self, call: Int.self)
        .validate(.intake, yields: Int.self, supersedes: { FlowScope("player \($0)") }, acquires: "reservation") { model, call -> FlowVerdict<Int> in
            call < 0 || model.draining ? .refuse(ProbeRefusal.refused(call)) : .accept(call * 10)
        } apply: { model, call, plan in
            model.reservations += 1
            model.log.append("intake plan \(plan)")
            return call
        }
        .gate(.takeover, yields: Int.self, maxRuns: 2) { _, admitted, wake in
            wake.isFirst ? .wait("leave", timeout: timeout) : .open(admitted)
        }
        .prepare(.join, resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, gated in
            FlowAsk(ProbeRequest(gate: "g\(gated.value)", value: gated.value), resolving: Int.self)
        } validate: { _, resolved -> FlowVerdict<Void> in
            resolved == 0 ? .refuse(ProbeRefusal.refused(0)) : .accept(())
        } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .acquires("reservation")
        .end()
}

private func harnessPause() -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    Flow(HarnessPause.self, on: FlowProbeMachine.self, call: Int.self)
        .apply(.bump, yields: Int.self) { model, call in
            model.committed.append(call)
            return call + 1
        }
        .after(.pause, delay: .seconds(5))
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

private enum HarnessAsk: FlowPhase { case start, ask, check }

/// A gate that files a request: it asks on its first run (three seconds), opens on a result
/// above zero and looks again in two seconds on any other; then a typed validate past link 0.
private func harnessAsk() -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    Flow(HarnessAsk.self, on: FlowProbeMachine.self, call: Int.self)
        .apply(.start, yields: Int.self) { _, call in call }
        .gate(.ask, resolving: Int.self, yields: Int.self, maxRuns: 3) { _, value, wake in
            switch wake {
            case .first: .request(FlowAsk(ProbeRequest(gate: "ask\(value)", value: value), resolving: Int.self), deadline: .seconds(3))
            case .result(let resolved): resolved > 0 ? .open(resolved) : .after(.seconds(2))
            case .released, .timer: .open(value)
            }
        }
        .validate(.check, yields: Int.self) { _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { model, gated, _ in
            model.committed.append(gated.value)
            return gated.value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

/// Two phases with one description: two links for the builder and the engine.
private enum HarnessTwin: FlowPhase, CustomStringConvertible {
    case one, two
    var description: String { "twin" }
}

private func harnessTwins() -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    Flow(HarnessTwin.self, on: FlowProbeMachine.self, call: Int.self)
        .apply(.one, yields: Int.self) { model, call in
            model.committed.append(1)
            return call
        }
        .apply(.two, yields: Int.self) { model, call in
            model.committed.append(2)
            return call
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

private enum HarnessTurn: FlowPhase { case ask }

/// One link whose result waits for the land's input turn.
private func harnessTurn() -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    Flow(HarnessTurn.self, on: FlowProbeMachine.self, call: Int.self)
        .prepare(.ask, resolving: Int.self, yields: Int.self, commits: .cancelContract, runsIn: .inputTurn) { _, call in
            FlowAsk(ProbeRequest(gate: "t\(call)", value: call), resolving: Int.self)
        } validate: { _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .unsuperseded()
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

private func model() -> FlowProbeMachine { FlowProbeMachine(rules: .all, mutations: []) }

/// A link's outcome as text, for the cases' expectations.
private func text(_ outcome: FlowHarness.LinkOutcome<FlowProbeMachine>) -> String {
    switch outcome {
    case .next(let value): "next \(value)"
    case .refused(let error): "refused \(error)"
    case .wait(let key, let timeout): "wait \(key) \(timeout.map { "\($0)" } ?? "untimed")"
    case .request(let request, let deadline): "request \(request.gate) \(request.value) \(deadline.map { "\($0)" } ?? "no deadline")"
    case .after(let delay): "after \(delay)"
    case .mismatch(let error): "mismatch \(error)"
    }
}

@Suite("#954 step 3c: FlowHarness runs one link by name, and checks a model after a run", .timeLimit(.minutes(1)))
struct FlowHarnessTests {
    // One link, run synchronously against a model: no actor, no core, no instance.

    @Test("A validate link that accepts: its apply's writes are in the returned model, with the scope it claims and the hold it takes")
    func validateAccepted() {
        let before = model()
        let run = FlowHarness.run(harnessJoin(), HarnessLink.intake, model: before, carried: 7)
        #expect(text(run.outcome) == "next 7")
        #expect(run.model.reservations == 1)
        #expect(run.model.log == ["intake plan 70"])
        #expect(run.claims == FlowScope("player 7"))
        #expect(run.acquires == "reservation")
        // The model handed in is a value: the run wrote its own copy.
        #expect(before.reservations == 0)
        // No instance, no record: the harness ran the link, not the engine.
        #expect(run.model.flows.isEmpty && run.model.flows.commits == 0)
    }

    @Test("A validate link that refuses: the refusal, nothing written, no hold")
    func validateRefused() {
        let run = FlowHarness.run(harnessJoin(), HarnessLink.intake, model: model(), carried: -1)
        #expect(text(run.outcome) == "refused \(ProbeRefusal.refused(-1))")
        #expect(run.model.reservations == 0 && run.model.log.isEmpty)
        #expect(run.acquires == nil)
    }

    @Test("A validate link reads the model it is given: the same value is refused against a draining model")
    func validateReadsTheModel() {
        var draining = model()
        draining.draining = true
        #expect(text(FlowHarness.run(harnessJoin(), HarnessLink.intake, model: draining, carried: 7).outcome) == "refused \(ProbeRefusal.refused(7))")
    }

    @Test("The first link's value of another type than the flow begins with is a mismatch at link 0, as the engine answers the begin: a validate link, and an apply link")
    func firstLinkMismatch() {
        let run = FlowHarness.run(harnessJoin(), HarnessLink.intake, model: model(), carried: "seven")
        #expect(text(run.outcome) == "mismatch \(FlowError.mismatch(link: 0, expected: "Int", got: "String"))")
        #expect(run.model.reservations == 0)
        // An `.apply` link has no type check of its own: the flow's declaration is what is read.
        let applied = FlowHarness.run(harnessPause(), HarnessPause.bump, model: model(), carried: "seven")
        #expect(text(applied.outcome) == "mismatch \(FlowError.mismatch(link: 0, expected: "Int", got: "String"))")
        #expect(applied.model.committed.isEmpty)
    }

    @Test("A later typed validate link's value of another type is the harness's own mismatch, at that link: the engine traps there")
    func laterValidateMismatch() {
        let run = FlowHarness.run(harnessAsk(), HarnessAsk.check, model: model(), carried: "seven")
        guard case .mismatch(let error) = run.outcome, case .mismatch(link: 2, expected: _, got: "String") = error else {
            Issue.record("not a mismatch at link 2: \(text(run.outcome))")
            return
        }
        #expect(run.model.committed.isEmpty)
    }

    @Test("Two phases with one description are two links: each phase runs its own")
    func phasesAreSelectedByPosition() {
        #expect(FlowHarness.run(harnessTwins(), HarnessTwin.one, model: model(), carried: 7).model.committed == [1])
        #expect(FlowHarness.run(harnessTwins(), HarnessTwin.two, model: model(), carried: 7).model.committed == [2])
    }

    // The two fatal paths of the selection, as exit tests.

    @Test("A name two links share stops the process in the erased run, naming the count and both positions")
    func anAmbiguousNameStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowHarness.run(harnessTwins().definition, link: "twin", model: model(), carried: 7)
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow HarnessTwin has 2 links named twin (at [0, 1])"), "\(text)")
    }

    @Test("A phase of another flow's enum stops the process in the typed run: one past the flow's links, and one whose position holds a link of another name")
    func aForeignPhaseStops() async {
        // `HarnessLink.join` is the third case; the pause flow has two links.
        let past = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowHarness.run(harnessPause(), HarnessLink.join, model: model(), carried: 7)
        }
        let pastText = String(decoding: past?.standardErrorContent ?? [], as: UTF8.self)
        #expect(pastText.contains("HarnessLink.join isn't a phase of flow HarnessPause") && pastText.contains("[\"bump\", \"pause\"]"), "\(pastText)")
        // `HarnessLink.intake` is the first case, where the pause flow has `bump`.
        let other = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowHarness.run(harnessPause(), HarnessLink.intake, model: model(), carried: 7)
        }
        let otherText = String(decoding: other?.standardErrorContent ?? [], as: UTF8.self)
        #expect(otherText.contains("HarnessLink.intake isn't a phase of flow HarnessPause"), "\(otherText)")
    }

    @Test("A gate that asks: its request and deadline on the first run, open on a result, its delay on another, and a result of another type is a mismatch")
    func gateAsks() {
        let asked = FlowHarness.run(harnessAsk(), HarnessAsk.ask, model: model(), carried: 7)
        #expect(text(asked.outcome) == "request ask7 7 \(Duration.seconds(3))")
        let opened = FlowHarness.run(harnessAsk(), HarnessAsk.ask, model: model(), carried: 7, ctx: .result(9))
        guard case .next(let value) = opened.outcome, let gated = value as? Gated<Int> else {
            Issue.record("the gate didn't open on its result: \(text(opened.outcome))")
            return
        }
        #expect(gated.value == 9)
        let again = FlowHarness.run(harnessAsk(), HarnessAsk.ask, model: model(), carried: 7, ctx: .result(0))
        #expect(text(again.outcome) == "after \(Duration.seconds(2))")
        let wrong = FlowHarness.run(harnessAsk(), HarnessAsk.ask, model: model(), carried: 7, ctx: .result("nine"))
        #expect(text(wrong.outcome) == "mismatch \(FlowError.mismatch(link: 1, expected: "Int", got: "String"))")
    }

    @Test("A gate by its wake: it waits on its first run, and opens when released, handing on that it waited")
    func gate() {
        let first = FlowHarness.run(harnessJoin(), HarnessLink.takeover, model: model(), carried: 7)
        #expect(text(first.outcome) == "wait leave untimed")
        let released = FlowHarness.run(harnessJoin(), HarnessLink.takeover, model: model(), carried: 7, ctx: .released)
        guard case .next(let value) = released.outcome, let gated = value as? Gated<Int> else {
            Issue.record("the released gate didn't open: \(text(released.outcome))")
            return
        }
        #expect(gated.value == 7 && gated.waited)
    }

    @Test("A prepare link: its first run returns the request, and a run with the result validates and applies it")
    func prepare() {
        let carried = Gated(value: 7, waited: true)
        let asked = FlowHarness.run(harnessJoin(), HarnessLink.join, model: model(), carried: carried)
        #expect(text(asked.outcome) == "request g7 7 no deadline")
        #expect(asked.model.committed.isEmpty)
        let resolved = FlowHarness.run(harnessJoin(), HarnessLink.join, model: model(), carried: carried, ctx: .result(9))
        #expect(text(resolved.outcome) == "next 9")
        #expect(resolved.model.committed == [9])
        let refused = FlowHarness.run(harnessJoin(), HarnessLink.join, model: model(), carried: carried, ctx: .result(0))
        #expect(text(refused.outcome) == "refused \(ProbeRefusal.refused(0))")
        #expect(refused.model.committed.isEmpty)
    }

    @Test("A result of another type than a prepare link resolves is a mismatch, and its decision doesn't run")
    func prepareMismatch() {
        let run = FlowHarness.run(harnessJoin(), HarnessLink.join, model: model(), carried: Gated(value: 7, waited: true), ctx: .result("nine"))
        #expect(text(run.outcome) == "mismatch \(FlowError.mismatch(link: 2, expected: "Int", got: "String"))")
        #expect(run.model.committed.isEmpty)
    }

    @Test("An apply link and an .after link, and a link named by its string in the lowered definition")
    func applyAndAfter() {
        let bumped = FlowHarness.run(harnessPause(), HarnessPause.bump, model: model(), carried: 7)
        #expect(text(bumped.outcome) == "next 8")
        #expect(bumped.model.committed == [7])
        #expect(text(FlowHarness.run(harnessPause(), HarnessPause.pause, model: model(), carried: 8).outcome) == "after \(Duration.seconds(5))")
        #expect(text(FlowHarness.run(harnessPause().definition, link: "bump", model: model(), carried: 1).outcome) == "next 2")
    }

    // The invariants after a run.

    private func call(_ actor: FlowProbeActor, _ value: Int, definition: Int = 0) -> Task<Int, any Error> {
        Task { try await actor.sendAndWait(.begin(definition: definition, value: value), cancellation: .cancelsCall) }
    }

    @Test("After a flow that ran to its end, and after the land's end with one parked, the model has no violation")
    func cleanRuns() async throws {
        let actor = FlowProbeActor([harnessJoin().definition])
        let done = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        // Parked: the instance is on record with its hold and its scope.
        let parked = await actor.read { copy $0 }
        let midway = FlowHarness.violations(after: parked, unreleased: parked.reservations)
        #expect(midway == ["1 instance(s) still on record: [f1]", "1 scope(s) still claimed: [\"player 7\"]", "1 acquire(s) not released"])
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        #expect(await raceHangBound(done).map(outcome) == "success 7")
        let finished = await actor.read { copy $0 }
        #expect(FlowHarness.violations(after: finished, unreleased: finished.reservations) == [])

        let waiting = call(actor, 8)
        try #require(await actor.fixture.reach("barrier wait #2"))
        await actor.send(.end)
        #expect(await raceHangBound(waiting).map(outcome) == "\(ProbeRefusal.landShuttingDown)")
        let ended = await actor.read { copy $0 }
        #expect(FlowHarness.violations(after: ended, unreleased: ended.reservations) == [])
    }

    private func violations(_ actor: FlowProbeActor, allowing: Set<FlowHarness.Allowed> = []) async -> [String] {
        let model = await actor.read { copy $0 }
        return FlowHarness.violations(after: model, unreleased: model.reservations, allowing: allowing)
    }

    @Test("Reached on a core: a request in flight, an input turn pending, and a parked caller the host answered itself each have their line")
    func countsReachedOnACore() async throws {
        let actor = FlowProbeActor([harnessJoin().definition, harnessTurn().definition])
        // A request with its worker held.
        let join = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g7"))
        #expect(await violations(actor).contains("1 request(s) still in flight"))
        actor.fixture.open("g7")
        #expect(await raceHangBound(join).map(outcome) == "success 7")
        #expect(await violations(actor) == [])

        // A result delivered before the land's tick takes it.
        let turn = call(actor, 3, definition: 1)
        try #require(await actor.fixture.reach("at t3"))
        actor.fixture.open("t3")
        try #require(await settled(Task { await actor.waitForQuiescence(.requests) }))
        #expect(await violations(actor).contains("1 input turn(s) still pending"))
        await actor.send(.tick)
        #expect(await raceHangBound(turn).map(outcome) == "success 3")
        #expect(await violations(actor) == [])

        // A parked caller the host answers around the engine: its wait ends `.answered`.
        let parked = call(actor, 8)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let caller = try #require(await actor.flows.records.values.first?.caller)
        await actor.send(.answer(caller, 99))
        #expect(await raceHangBound(parked).map(outcome) == "success 99")
        await actor.send(.end)
        let line = "1 flow wait(s) ended by the core's end or a reply, not by the engine"
        #expect(await violations(actor).contains(line))
        #expect(await !violations(actor, allowing: [.waitEndedForAFlow]).contains(line))
    }

    #if DEBUG
    // Debug only: a rule switched off is a debug build's.
    @Test("Reached on a core: a commit that read the clock has its line")
    func aCommitsClockReadIsNamed() async throws {
        var rules = FlowRules.all
        rules.remove(.deadlinesBeforeCheck)
        let actor = FlowProbeActor([harnessJoin(timeout: .seconds(5)).definition], rules: rules, mutations: [])
        let join = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        #expect(await violations(actor).contains("1 commit(s) read the clock"))
        await actor.send(.end)
        #expect(await raceHangBound(join) != nil, "the end never answered the join")
    }
    #endif

    @Test("D43: each hand-off is counted in the step that makes it, before it arrives: a resume queued, a request filed, a timer armed, a timed wait parked, an input turn pending")
    func handOffsAreCountedWhereTheyAreMade() async throws {
        let actor = FlowProbeActor([harnessJoin().definition, harnessPause().definition])
        let join = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        // Parked on a wait: nothing is out.
        #expect(FlowHarness.handOffs(of: await actor.read { copy $0 }).isQuiet)

        // The release's step queues the resume; the instance's key is held, so it hasn't stepped.
        await actor.send(.releaseHeld("leave", gate: "hold"))
        try #require(await actor.fixture.reach("at hold"))
        let queued = FlowHarness.handOffs(of: await actor.read { copy $0 })
        #expect(queued == FlowHarness.HandOffs(timers: 0, waitDeadlines: 0, requests: 0, resumes: 1, inputTurns: 0), "\(queued)")
        #expect(!queued.isQuiet)

        // The resume's step files the request; its worker waits at its gate.
        actor.fixture.open("hold")
        try #require(await actor.fixture.reach("at g7"))
        let filed = FlowHarness.handOffs(of: await actor.read { copy $0 })
        #expect(filed == FlowHarness.HandOffs(timers: 0, waitDeadlines: 0, requests: 1, resumes: 0, inputTurns: 0), "\(filed)")
        #expect(!filed.isQuiet)
        actor.fixture.open("g7")
        #expect(await raceHangBound(join).map(outcome) == "success 7")
        #expect(FlowHarness.handOffs(of: await actor.read { copy $0 }).isQuiet)

        // An `.after` link's timer, armed in the begin's step.
        let pause = call(actor, 1, definition: 1)
        try #require(await actor.fixture.reach("begun #2"))
        let armed = FlowHarness.handOffs(of: await actor.read { copy $0 })
        #expect(armed == FlowHarness.HandOffs(timers: 1, waitDeadlines: 0, requests: 0, resumes: 0, inputTurns: 0), "\(armed)")
        #expect(!armed.isQuiet)
        #expect(armed.description.contains("1 timer(s) armed (FlowTable.records, timerAt)"))
        actor.clock.advance(to: 5)
        #expect(await raceHangBound(pause).map(outcome) == "success 2")
        #expect(FlowHarness.handOffs(of: await actor.read { copy $0 }).isQuiet)
        await actor.send(.end)

        // A gate's timed wait: its barrier deadline steps the flow when it is reached, with no
        // release. Counted from the step that parks it.
        let timed = FlowProbeActor([harnessJoin(timeout: .seconds(5)).definition])
        let timedJoin = call(timed, 7)
        try #require(await timed.fixture.reach("barrier wait #1"))
        let parked = FlowHarness.handOffs(of: await timed.read { copy $0 })
        #expect(parked == FlowHarness.HandOffs(timers: 0, waitDeadlines: 1, requests: 0, resumes: 0, inputTurns: 0), "\(parked)")
        #expect(!parked.isQuiet)
        #expect(parked.description.contains("1 timed wait(s) parked (FlowTable.records, waitDeadline)"))
        // Reached, the deadline ends the wait as the gate's timeout, and the flow fails with it.
        timed.clock.advance(to: 5)
        #expect(await raceHangBound(timedJoin).map(outcome) == "\(FlowError.deadline(link: 1))")
        #expect(FlowHarness.handOffs(of: await timed.read { copy $0 }).isQuiet)
        await timed.send(.end)

        // A result for the land's tick: pending host work, counted from the result's append until
        // the tick takes it.
        let host = FlowProbeActor([harnessTurn().definition])
        let turn = call(host, 3)
        try #require(await host.fixture.reach("at t3"))
        host.fixture.open("t3")
        try #require(await settled(Task { await host.waitForQuiescence(.requests) }))
        let pending = FlowHarness.handOffs(of: await host.read { copy $0 })
        #expect(pending == FlowHarness.HandOffs(timers: 0, waitDeadlines: 0, requests: 0, resumes: 0, inputTurns: 1), "\(pending)")
        #expect(!pending.isQuiet)
        await host.send(.tick)
        #expect(await raceHangBound(turn).map(outcome) == "success 3")
        #expect(FlowHarness.handOffs(of: await host.read { copy $0 }).isQuiet)
        await host.send(.end)
    }

    @Test("Each broken invariant is named: an instance left, one ended twice, a request retiring, a hold kept, a lost wait, the domain's own")
    func eachViolationIsNamed() {
        var broken = model()
        #expect(FlowHarness.violations(after: broken, unreleased: 0) == [])
        broken.flows.endedTwice = 1
        #expect(FlowHarness.violations(after: broken, unreleased: 0) == ["1 instance(s) ended twice"])
        broken.flows.endedTwice = 0

        broken.flows.records[FlowInstanceID(raw: 3)] = FlowRecord(definition: 0, link: 0, caller: nil, value: 1)
        #expect(FlowHarness.violations(after: broken, unreleased: 0) == ["1 instance(s) still on record: [f3]"])
        broken.flows.records = [:]

        let seam = FlowSeam(instance: FlowInstanceID(raw: 3), generation: Generation(raw: 1), link: 0, filing: 1)
        broken.flows.retiring = [RequestID(raw: 1): seam]
        #expect(FlowHarness.violations(after: broken, unreleased: 0) == ["1 request(s) still retiring: a late result hasn't come"])
        #expect(FlowHarness.violations(after: broken, unreleased: 0, allowing: [.retiring]) == [])
        broken.flows.retiring = [:]

        #expect(FlowHarness.violations(after: broken, unreleased: 2) == ["2 acquire(s) not released"])

        broken.flows.lostWaits = 1
        broken.flows.strayFlowWaits = 2
        #expect(FlowHarness.violations(after: broken, unreleased: 0) == ["1 wait(s) lost outside the engine", "2 flow wait(s) ended that were no instance's own"])
        #expect(FlowHarness.violations(after: broken, unreleased: 0, allowing: [.lostWaits, .strayFlowWaits]) == [])
        broken.flows.lostWaits = 0
        broken.flows.strayFlowWaits = 0

        broken.committed = [1, 1]
        let twice = FlowHarness.violations(after: broken, unreleased: 0) { model in
            Set(model.committed).count == model.committed.count ? nil : "a value committed twice: \(model.committed)"
        }
        #expect(twice == ["the domain's invariant: a value committed twice: [1, 1]"])
    }
}
