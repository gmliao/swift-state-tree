import Foundation
@testable import SwiftStateTurns
import Testing

// #1321: a `.prepare` link that carries its worker's input by value (`carrying:`, `FlowAsk`).
// The payload rides in the filed request (`FlowCall.payload`), never in the record or the model,
// so a step that ends the instance before its worker starts can't take it away; it lives as
// long as the run's own reference to it, not a kept worker's. The cases are the plan's R1–R5
// (Notes/plans/2026-12-11-flow-request-payload.md §4).
//
// The probe's `perform` logs every call it is handed (`ProbeCallLog`), payload included: a
// lifetime case clears the log before it waits for "freed <n>".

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

/// The work link's worker side, shared by the carrying flow and its plain twin: it keeps its
/// worker (when asked), waits at its gate, reads its cancel first, notes what it saw and opens
/// "noted <value>", and runs its body only if not cancelled.
private func work(_ request: ProbeRequest, payload: Int?, _ worker: FlowWorker<FlowProbeMachine>,
                  _ seen: Seen, _ kept: ProbeKeptWorker?) async throws -> Int {
    kept?.keep(worker)
    let fixture = worker.behavior.fixture
    fixture.open("at " + request.gate)
    _ = await fixture.waitUnlessCancelled(request.gate)
    // The first check a resolver makes: an ended instance's worker runs no body.
    let cancelled = Task.isCancelled
    seen.note("run \(request.value) payload \(payload.map(String.init) ?? "none") cancelled \(cancelled)")
    fixture.open("noted \(request.value)")
    if cancelled { throw CancellationError() }
    seen.note("body \(request.value)")
    return payload ?? request.value
}

private func intake<Origin, Waits, Signals>(_ flow: Flow<FlowProbeMachine, Origin, Int, Int, Waits, Signals>)
    -> Flow<FlowProbeMachine, Origin, Int, Int, Waits, Signals> {
    flow.validate("intake", yields: Int.self, supersedes: { value in FlowScope("p\(value % 10)") }) { _, _ -> FlowVerdict<Void> in
        .accept(())
    } apply: { _, value, _ in value }
}

/// intake (supersedes its value's scope, `value % 10`) → work (carries a `PayloadBox` with the
/// value) → commit. `deadline`: the work request's.
private func carryingFlow(_ fixture: Fixture, _ seen: Seen, deadline: Duration? = nil, hostAnswers: Bool = false,
                          holdsBeforeRun: Bool = false, kept: ProbeKeptWorker? = nil) -> FlowDefinition<FlowProbeMachine> {
    intake(FlowProbeMachine.flow("Carry", call: Int.self))
        .prepare("work", resolving: Int.self, yields: Int.self, carrying: PayloadBox.self, commits: .cancelContract,
                 deadline: deadline) { _, value in
            FlowAsk(ProbeRequest(gate: "c\(value)", value: value, hostAnswers: hostAnswers, holdsBeforeRun: holdsBeforeRun),
                    payload: PayloadBox(value, fixture))
        } run: { request, box, worker in
            try await work(request, payload: box.value, worker, seen, kept)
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

/// `carryingFlow`'s twin with no payload: the same links, ask and worker body (R4's differential).
private func plainFlow(_ seen: Seen) -> FlowDefinition<FlowProbeMachine> {
    intake(FlowProbeMachine.flow("Carry", call: Int.self))
        .prepare("work", resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, value in
            ProbeRequest(gate: "c\(value)", value: value)
        } run: { request, worker in
            try await work(request, payload: nil, worker, seen, nil)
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

/// Two carrying links in one instance (R3): "first" carries `value`, "second" (the commit)
/// carries `value + 100`; each worker returns the payload it got.
private func twoCarryingLinks(_ fixture: Fixture, _ seen: Seen) -> FlowDefinition<FlowProbeMachine> {
    intake(FlowProbeMachine.flow("CarryTwice", call: Int.self))
        .prepare("first", resolving: Int.self, yields: Int.self, carrying: PayloadBox.self) { _, value in
            FlowAsk(ProbeRequest(gate: "c\(value)", value: value), payload: PayloadBox(value, fixture))
        } run: { request, box, worker in
            try await work(request, payload: box.value, worker, seen, nil)
        } validate: { _, _ -> FlowVerdict<Void> in
            .accept(())
        } apply: { _, resolved, _ in resolved }
        .prepare("second", resolving: Int.self, yields: Int.self, carrying: PayloadBox.self, commits: .cancelContract) { _, value in
            FlowAsk(ProbeRequest(gate: "c\(value + 100)", value: value + 100), payload: PayloadBox(value + 100, fixture))
        } run: { request, box, worker in
            try await work(request, payload: box.value, worker, seen, nil)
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

/// The core's end, under the hang bound.
private func end(_ actor: FlowProbeActor) async {
    if await withinTurnHangBound({ await actor.send(.end) }) == nil { Issue.record("the end never returned") }
}

private let supersededAnswer = outcome(.failure(ProbeRefusal.superseded))

/// Whether `value`'s mirror holds a `PayloadBox` anywhere below it.
private func holdsPayload(_ value: Any) -> Bool {
    if value is PayloadBox { return true }
    return Mirror(reflecting: value).children.contains { holdsPayload($0.value) }
}

@Suite("#1321: a flow request carries its worker's input by value", .timeLimit(.minutes(2)))
struct FlowRequestPayloadTests {
    @Test("R1: a worker whose instance was superseded between its launch and its run gets its payload, reads its cancel, runs no body")
    func supersededBeforeTheRun() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen, holdsBeforeRun: true)], fixture: fixture)
        defer { for gate in ["before c1", "c1", "before c11", "c11"] { fixture.open(gate) } }
        let first = call(actor, 1)
        // Launched and held in the host's `perform`, before `flowRun`: F1's take window.
        guard await fixture.reach("perform c1") else { return }
        // A newer call in the same scope supersedes the first at intake; its prune runs.
        let second = call(actor, 11)
        #expect(await answer(first) == supersededAnswer)
        // The abandonment cancelled the held worker: it runs, and notes, without its gates opening.
        guard await fixture.reach("noted 1") else { return }
        #expect(seen.all.contains("run 1 payload 1 cancelled true"), "\(seen.all)")
        #expect(!seen.all.contains("body 1"), "an ended instance's worker ran its body: \(seen.all)")
        guard await fixture.reach("perform c11") else { return }
        fixture.open("before c11")
        guard await fixture.reach("at c11") else { return }
        fixture.open("c11")
        #expect(await answer(second) == "success 11")
        #expect(seen.all.contains("body 11"), "\(seen.all)")
        #expect(await actor.read { $0.committed } == [11])
    }

    @Test("R1: a worker whose instance ended in the step that filed it starts cancelled, gets its payload, runs no body")
    func endedBeforeTheLaunch() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen)], fixture: fixture)
        defer { fixture.open("c2") }
        // One step files the request and ends the instance: `launch` finds the request closed
        // and cancels the worker before it starts (TurnActor's launch). The flow has a caller,
        // which must wait for its answer (`sendAndWait`): a nil caller is refused before link 0
        // (`.noCaller`), and a caller with no waiter reads as cancelled (`callerCancelled`).
        let ended = Task { try await actor.sendAndWait(.hostStep { model, turn in
            _ = model.flowBegin(0, caller: turn.input, value: 2, &turn)
            model.log.append("filed \(model.flows.records.values.contains { $0.inFlight != nil })")
            _ = model.flowEnd(where: { _, _ in true }, &turn)
        }, cancellation: .ignoresCancel) }
        let endedAnswer = await answer(ended)
        #expect(endedAnswer != "hung" && endedAnswer != "success 2", "\(endedAnswer)")
        // Fails at once, by name, if the step filed nothing.
        let log = await actor.read { $0.log }
        #expect(log == ["filed true"], "\(log)")
        guard log == ["filed true"] else { return }
        guard await fixture.reach("noted 2") else { return }
        actor.calls.removeAll()
        guard await fixture.reach("freed 2") else { return }
        #expect(seen.all == ["run 2 payload 2 cancelled true"], "\(seen.all)")
        #expect(await actor.read { $0.committed } == [])
    }

    @Test("R2: the payload is released after its worker's result")
    func releasedAfterTheResult() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([carryingFlow(fixture, Seen())], fixture: fixture)
        defer { fixture.open("c3") }
        let task = call(actor, 3)
        guard await fixture.reach("at c3") else { return }
        fixture.open("c3")
        #expect(await answer(task) == "success 3")
        actor.calls.removeAll()
        await fixture.reach("freed 3")
    }

    @Test("R2: a worker kept past its request doesn't keep the payload alive")
    func aKeptWorkerDoesNotKeepThePayload() async throws {
        let fixture = Fixture()
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([carryingFlow(fixture, Seen(), kept: kept)], fixture: fixture)
        defer { fixture.open("c13") }
        let task = call(actor, 13)
        guard await fixture.reach("at c13") else { return }
        fixture.open("c13")
        #expect(await answer(task) == "success 13")
        // Checked first, so a kept worker that carries the payload fails at once, not at the bound.
        let carries = try #require(kept.worker, "the run kept no worker").payload != nil
        #expect(!carries, "the kept worker carries the payload")
        guard !carries else { return }
        actor.calls.removeAll()
        await fixture.reach("freed 13")
        #expect(kept.worker != nil)
    }

    @Test("R2: the payload is released after its request's deadline abandons it")
    func releasedAfterTheDeadline() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen, deadline: .seconds(5))], fixture: fixture)
        defer { fixture.open("c4") }
        let task = call(actor, 4)
        guard await fixture.reach("at c4") else { return }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
        guard await fixture.reach("noted 4") else { return }
        actor.calls.removeAll()
        await fixture.reach("freed 4")
        #expect(!seen.all.contains("body 4"), "\(seen.all)")
    }

    @Test("R2: the payload is released when the host answers in place of the link's run (the worker never gets it)")
    func releasedWhenTheHostAnswers() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen, hostAnswers: true)], fixture: fixture)
        defer { fixture.open("c5") }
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
        defer { fixture.open("c6") }
        let task = call(actor, 6)
        guard await fixture.reach("at c6") else { return }
        await end(actor)
        _ = await answer(task)
        guard await fixture.reach("noted 6") else { return }
        actor.calls.removeAll()
        await fixture.reach("freed 6")
        #expect(!seen.all.contains("body 6"), "\(seen.all)")
    }

    @Test("R2: a request staged in a step whose final check fails is dropped with its payload, and never runs")
    func releasedWhenTheCheckDropsTheFiling() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([carryingFlow(fixture, seen)], fixture: fixture)
        defer { fixture.open("c12") }
        actor.board.fail("check closed")
        let task = call(actor, 12)
        let answered = await answer(task)
        #expect(answered.contains("check closed"), "\(answered)")
        actor.calls.removeAll()
        await fixture.reach("freed 12")
        #expect(!fixture.isOpen("at c12"), "a dropped filing's worker ran")
        #expect(seen.all.isEmpty, "\(seen.all)")
        await end(actor)
    }

    @Test("R3: two carrying links in one instance carry one payload each; each worker sees its own")
    func onePayloadPerLink() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([twoCarryingLinks(fixture, seen)], fixture: fixture)
        defer { for gate in ["c7", "c107"] { fixture.open(gate) } }
        let task = call(actor, 7)
        guard await fixture.reach("at c7") else { return }
        fixture.open("c7")
        guard await fixture.reach("at c107") else { return }
        fixture.open("c107")
        #expect(await answer(task) == "success 107")
        #expect(seen.all.filter { $0.hasPrefix("run") } == ["run 7 payload 7 cancelled false", "run 107 payload 107 cancelled false"],
                "\(seen.all)")
        actor.calls.removeAll()
        guard await fixture.reach("freed 7"), await fixture.reach("freed 107") else { return }
    }

    @Test("R4: the model is the same with and without a payload on the request, mid-flight and after")
    func theModelIsTheSameWithoutThePayload() async {
        let carryingFixture = Fixture()
        let plainFixture = Fixture()
        let carrying = FlowProbeActor([carryingFlow(carryingFixture, Seen())], fixture: carryingFixture)
        let plain = FlowProbeActor([plainFlow(Seen())], fixture: plainFixture)
        defer {
            carryingFixture.open("c9")
            plainFixture.open("c9")
        }
        let carried = call(carrying, 9)
        let bare = call(plain, 9)
        guard await carryingFixture.reach("at c9"), await plainFixture.reach("at c9") else { return }
        let midCarrying = await carrying.read { String(reflecting: $0) }
        let midPlain = await plain.read { String(reflecting: $0) }
        #expect(midCarrying == midPlain)
        #expect(!holdsPayload(await carrying.read { $0 }), "the model holds the payload")
        carryingFixture.open("c9")
        plainFixture.open("c9")
        #expect(await answer(carried) == "success 9")
        #expect(await answer(bare) == "success 9")
        let afterCarrying = await carrying.read { String(reflecting: $0) }
        let afterPlain = await plain.read { String(reflecting: $0) }
        #expect(afterCarrying == afterPlain)
    }

    @Test("R5: the filed ask is the plain ask, and it holds no payload once the payload is freed")
    func theAskStaysPlain() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([carryingFlow(fixture, Seen())], fixture: fixture)
        defer { fixture.open("c10") }
        let task = call(actor, 10)
        guard await fixture.reach("at c10") else { return }
        // The call itself isn't kept: it holds the payload. Only its ask is.
        let (ask, carried): ((any FlowValue)?, Int?) = {
            let filed = actor.calls.all.last?.1
            return (filed?.ask, (filed?.payload as? PayloadBox)?.value)
        }()
        #expect(carried == 10)
        fixture.open("c10")
        #expect(await answer(task) == "success 10")
        actor.calls.removeAll()
        guard await fixture.reach("freed 10") else { return }
        #expect((ask as? ProbeRequest)?.value == 10)
        #expect(!holdsPayload(ask as Any), "the ask holds the payload")
    }
}
