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
private func harnessJoin() -> TypedFlow<FlowProbeMachine, FlowCaller, Int> {
    Flow(HarnessLink.self, on: FlowProbeMachine.self, call: Int.self)
        .validate(.intake, yields: Int.self, supersedes: { FlowScope("player \($0)") }, takesHold: "reservation") { model, call -> FlowVerdict<Int> in
            call < 0 || model.draining ? .refuse(ProbeRefusal.refused(call)) : .accept(call * 10)
        } apply: { model, call, plan in
            model.reservations += 1
            model.log.append("intake plan \(plan)")
            return call
        }
        .gate(.takeover, yields: Int.self, maxRuns: 2) { _, admitted, wake in
            wake.isFirst ? .wait("leave") : .open(admitted)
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
        .holds("reservation")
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
        #expect(run.takesHold == "reservation")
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
        #expect(run.takesHold == nil)
    }

    @Test("A validate link reads the model it is given: the same value is refused against a draining model")
    func validateReadsTheModel() {
        var draining = model()
        draining.draining = true
        #expect(text(FlowHarness.run(harnessJoin(), HarnessLink.intake, model: draining, carried: 7).outcome) == "refused \(ProbeRefusal.refused(7))")
    }

    @Test("A carried value of another type than a typed validate link takes is a mismatch, as the engine answers it, not a trap")
    func validateMismatch() {
        let run = FlowHarness.run(harnessJoin(), HarnessLink.intake, model: model(), carried: "seven")
        #expect(text(run.outcome) == "mismatch \(FlowError.mismatch(link: 0, expected: "Int", got: "String"))")
        #expect(run.model.reservations == 0)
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

    private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
        Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .cancelsCall) }
    }

    @Test("After a flow that ran to its end, and after the land's end with one parked, the model has no violation")
    func cleanRuns() async throws {
        let actor = FlowProbeActor([harnessJoin().definition])
        let done = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        // Parked: the instance is on record with its hold and its scope.
        let parked = await actor.read { copy $0 }
        let midway = FlowHarness.violations(after: parked, held: parked.reservations)
        #expect(midway == ["1 instance(s) still on record: [f1]", "1 scope(s) still claimed: [\"player 7\"]", "1 hold(s) not released"])
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        #expect(await raceHangBound(done).map(outcome) == "success 7")
        let finished = await actor.read { copy $0 }
        #expect(FlowHarness.violations(after: finished, held: finished.reservations) == [])

        let waiting = call(actor, 8)
        try #require(await actor.fixture.reach("barrier wait #2"))
        await actor.send(.end)
        #expect(await raceHangBound(waiting).map(outcome) == "\(ProbeRefusal.landShuttingDown)")
        let ended = await actor.read { copy $0 }
        #expect(FlowHarness.violations(after: ended, held: ended.reservations) == [])
    }

    @Test("Each broken invariant is named: an instance left, one ended twice, a request retiring, a hold kept, a lost wait, the domain's own")
    func eachViolationIsNamed() {
        var broken = model()
        #expect(FlowHarness.violations(after: broken) == [])
        broken.flows.endedTwice = 1
        #expect(FlowHarness.violations(after: broken) == ["1 instance(s) ended twice"])
        broken.flows.endedTwice = 0

        broken.flows.records[FlowInstanceID(raw: 3)] = FlowRecord(definition: 0, link: 0, caller: nil, value: 1)
        #expect(FlowHarness.violations(after: broken) == ["1 instance(s) still on record: [f3]"])
        broken.flows.records = [:]

        let seam = FlowSeam(instance: FlowInstanceID(raw: 3), generation: Generation(raw: 1), link: 0, filing: 1)
        broken.flows.retiring = [seam]
        #expect(FlowHarness.violations(after: broken) == ["1 request(s) still retiring: a late result hasn't come"])
        #expect(FlowHarness.violations(after: broken, allowing: [.retiring]) == [])
        broken.flows.retiring = []

        #expect(FlowHarness.violations(after: broken, held: 2) == ["2 hold(s) not released"])

        broken.flows.lostWaits = 1
        broken.flows.strayFlowWaits = 2
        #expect(FlowHarness.violations(after: broken) == ["1 wait(s) lost outside the engine", "2 flow wait(s) ended that were no instance's own"])
        #expect(FlowHarness.violations(after: broken, allowing: [.lostWaits, .strayFlowWaits]) == [])
        broken.flows.lostWaits = 0
        broken.flows.strayFlowWaits = 0

        broken.committed = [1, 1]
        let twice = FlowHarness.violations(after: broken) { model in
            Set(model.committed).count == model.committed.count ? nil : "a value committed twice: \(model.committed)"
        }
        #expect(twice == ["the domain's invariant: a value committed twice: [1, 1]"])
    }
}
