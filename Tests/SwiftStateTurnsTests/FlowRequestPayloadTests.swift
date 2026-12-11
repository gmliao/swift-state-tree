import Foundation
@testable import SwiftStateTurns
import Testing

// #1321: a `.prepare` link that carries its worker's input by value (`carrying:`, `FlowAsk`).
// The payload rides in the filed request (`FlowCall.payload`) and the worker's handle, never in
// the record or the model, so a step that ends the instance before its worker starts can't take
// it away. The cases are the plan's R1–R5 (Notes/plans/2026-12-11-flow-request-payload.md §4).

/// The payload: a class, so its release is observable. Its deinit opens "freed <value>".
private final class PayloadBox: Sendable {
    let value: Int
    let fixture: Fixture

    init(_ value: Int, _ fixture: Fixture) {
        self.value = value
        self.fixture = fixture
    }

    deinit { fixture.open("freed \(value)") }
}

/// What the workers saw, in order.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ entry: String) { lock.withLock { values.append(entry) } }
    var all: [String] { lock.withLock { values } }
}

/// intake (supersedes its value's scope, `value % 10`) → work (carries a `PayloadBox` with the
/// value; its worker waits at "c<value>", reads its cancel first, and runs its body only if not
/// cancelled) → commit. `deadline`: the work request's.
private func carryingFlow(_ fixture: Fixture, _ seen: Seen, deadline: Duration? = nil,
                          hostAnswers: Bool = false) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("Carry", call: Int.self)
        .validate("intake", yields: Int.self, supersedes: { value in FlowScope("p\(value % 10)") }) { _, value -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, value, _ in value }
        .prepare("work", resolving: Int.self, yields: Int.self, carrying: PayloadBox.self, commits: .cancelContract,
                 deadline: deadline) { _, value in
            FlowAsk(ProbeRequest(gate: "c\(value)", value: value, hostAnswers: hostAnswers), payload: PayloadBox(value, fixture))
        } run: { request, box, worker in
            let fixture = worker.behavior.fixture
            fixture.open("at " + request.gate)
            _ = await fixture.waitUnlessCancelled(request.gate)
            // The first check a resolver makes: an ended instance's worker runs no body.
            let cancelled = Task.isCancelled
            seen.note("run \(request.value) payload \(box.value) cancelled \(cancelled)")
            if cancelled { throw CancellationError() }
            seen.note("body \(request.value)")
            return box.value
        } validate: { _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

private let supersededAnswer = outcome(.failure(ProbeRefusal.superseded))

/// Whether `value`'s mirror holds a `PayloadBox` anywhere below it.
private func holdsPayload(_ value: Any) -> Bool {
    if value is PayloadBox { return true }
    return Mirror(reflecting: value).children.contains { holdsPayload($0.value) }
}

@Suite("#1321: a flow request carries its worker's input by value", .timeLimit(.minutes(1)))
struct FlowRequestPayloadTests {
    @Test("R1: a worker whose instance was superseded before its run gets its payload, reads its cancel, runs no body")
    func supersededBeforeTheRun() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen)], fixture: fixture)
        let first = call(actor, 1)
        guard await fixture.reach("at c1") else { return }
        // A newer call in the same scope supersedes the first at intake; its prune runs.
        let second = call(actor, 11)
        #expect(await answer(first) == supersededAnswer)
        guard await fixture.reach("at c11") else { return }
        fixture.open("c1")
        fixture.open("c11")
        #expect(await answer(second) == "success 11")
        #expect(seen.all.contains("run 1 payload 1 cancelled true"), "\(seen.all)")
        #expect(!seen.all.contains("body 1"), "an ended instance's worker ran its body: \(seen.all)")
        #expect(seen.all.contains("body 11"), "\(seen.all)")
        #expect(await actor.read { $0.committed } == [11])
    }

    @Test("R1: a worker whose instance ended in the step that filed it starts cancelled, gets its payload, runs no body")
    func endedBeforeTheLaunch() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen)], fixture: fixture)
        // One step files the request and ends the instance: `launch` finds the request closed
        // and cancels the worker before it starts (TurnActor's launch).
        // The flow has a caller (a nil caller is refused before link 0, `.noCaller`): the step's
        // own input stands in. It must wait for its answer (`sendAndWait`): a caller with no
        // waiter reads as cancelled, and the begin ends before link 0 (`callerCancelled`).
        let ended = Task { try await actor.sendAndWait(.hostStep { model, turn in
            _ = model.flowBegin(0, caller: turn.input, value: 2, &turn)
            model.log.append("filed \(model.flows.records.values.contains { $0.inFlight != nil })")
            _ = model.flowEnd(where: { _, _ in true }, &turn)
        }, cancellation: .ignoresCancel) }
        // The ended instance's caller is answered (the end's exit), not with a success.
        #expect(await answer(ended) != "hung")
        #expect(await answer(ended) != "success 2")
        // Fails at once, by name, if the step filed nothing.
        let log = await actor.read { $0.log }
        #expect(log == ["filed true"], "\(log)")
        guard log == ["filed true"] else { return }
        guard await fixture.reach("at c2") else { return }
        // The test host's call log keeps a copy of the call (`perform` appends it before `run`).
        actor.calls.removeAll()
        guard await fixture.reach("freed 2") else { return }
        #expect(seen.all == ["run 2 payload 2 cancelled true"], "\(seen.all)")
        #expect(await actor.read { $0.committed } == [])
    }

    @Test("R2: the payload is released after its worker's result")
    func releasedAfterTheResult() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([carryingFlow(fixture, Seen())], fixture: fixture)
        let task = call(actor, 3)
        guard await fixture.reach("at c3") else { return }
        fixture.open("c3")
        #expect(await answer(task) == "success 3")
        actor.calls.removeAll()
        await fixture.reach("freed 3")
    }

    @Test("R2: the payload is released after its request's deadline abandons it")
    func releasedAfterTheDeadline() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen, deadline: .seconds(5))], fixture: fixture)
        let task = call(actor, 4)
        guard await fixture.reach("at c4") else { return }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
        actor.calls.removeAll()
        await fixture.reach("freed 4")
        #expect(!seen.all.contains("body 4"), "\(seen.all)")
    }

    @Test("R2: the payload is released when the host answers in place of the link's run (the worker never gets it)")
    func releasedWhenTheHostAnswers() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen, hostAnswers: true)], fixture: fixture)
        let task = call(actor, 5)
        guard await fixture.reach("at c5") else { return }
        fixture.open("c5")
        #expect(await answer(task) == "success 5")
        actor.calls.removeAll()
        await fixture.reach("freed 5")
        #expect(seen.all.isEmpty, "\(seen.all)")
    }

    @Test("R2: the payload is released when the core ends with the worker parked")
    func releasedAtTheCoresEnd() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen)], fixture: fixture)
        let task = call(actor, 6)
        guard await fixture.reach("at c6") else { return }
        await actor.send(.end)
        _ = await answer(task)
        actor.calls.removeAll()
        await fixture.reach("freed 6")
        #expect(!seen.all.contains("body 6"), "\(seen.all)")
    }

    @Test("R3: two filings carry one payload each; each worker sees its own")
    func onePayloadPerFiling() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen)], fixture: fixture)
        let first = call(actor, 7)
        let second = call(actor, 8)
        guard await fixture.reach("at c7"), await fixture.reach("at c8") else { return }
        fixture.open("c8")
        fixture.open("c7")
        #expect(await answer(first) == "success 7")
        #expect(await answer(second) == "success 8")
        #expect(Set(seen.all.filter { $0.hasPrefix("run") }) == ["run 7 payload 7 cancelled false", "run 8 payload 8 cancelled false"])
    }

    @Test("R4/R5: while the worker holds its payload, the record and the model hold none, and the filed ask is the plain ask")
    func theRecordAndTheAskStayPlain() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([carryingFlow(fixture, Seen())], fixture: fixture)
        let task = call(actor, 9)
        guard await fixture.reach("at c9") else { return }
        let model = await actor.read { $0 }
        #expect(!holdsPayload(model), "the model holds the payload")
        #expect(model.flows.records.count == 1)
        let filed = actor.calls.all.last?.1
        #expect((filed?.ask as? ProbeRequest)?.value == 9)
        #expect(!holdsPayload(filed?.ask as Any), "the ask holds the payload")
        #expect((filed?.payload as? PayloadBox)?.value == 9)
        fixture.open("c9")
        #expect(await answer(task) == "success 9")
    }
}
