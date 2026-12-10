// `@testable`: the cases read the engine's `retiring` and `inFlight` tables.
@testable import SwiftStateTurns
import Testing

// Q-5b-1, option B (plan rev 0.5.3 §4.3, #954 issuecomment-7570478422): the step that commits a
// newer instance's claim ends the older instance of the same scope, whatever it is parked on.
// Its caller is answered and its reservation released in that step; its request, if any, moves
// to `retiring`; an appended `.inputTurn` result is dropped at its turn (Q-5b-2 = A). Red at ff00872a: the older instance stays parked until its own result or the end.

private func int(_ value: any FlowValue) -> Int { value as! Int }

/// Claims scope "p1" and takes a reservation, as the join's intake does.
private let intake: FlowLink<FlowProbeMachine> = .validate(
    "intake", supersedes: { _ in FlowScope("p1") }, acquires: "reservation",
    decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
        model.reservations += 1
        return value
    }))

/// A request held on the fixture's gate "g<value>", with a deadline the manual clock never reaches.
private let heldRequest: FlowLink<FlowProbeMachine> = .prepare(
    "join", deadline: .seconds(10), runsIn: .completion,
    prepare: { _, value in ProbeRequest(gate: "g\(int(value))", value: int(value)) },
    run: { ask, worker in
        let request = ask as! ProbeRequest
        let fixture = worker.behavior.fixture
        // The walk may cancel the worker: keep the hold independent of that cancellation, so
        // the late result is the one the test releases.
        let hold = Task { await withinTurnHangBound { await fixture.waitUnlessCancelled(request.gate) } }
        fixture.open("at " + request.gate)
        _ = await hold.value
        return request.value
    },
    decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in model.committed.append(int(value)); return value }))

/// A gate that waits once on "leave" with no timeout, then opens.
private let leaveWait: FlowLink<FlowProbeMachine> = .gate("takeover", maxRuns: 2) { _, value, wake in
    wake.isFirst ? .wait("leave", timeout: nil) : .open(value)
}

/// A gate that waits once for a timer, then opens: call 1's at 2 s, every later one's at 10 s.
private let longTimer: FlowLink<FlowProbeMachine> = .gate("delay", maxRuns: 2) { _, value, wake in
    wake.isFirst ? .after(.seconds(int(value) == 1 ? 2 : 10)) : .open(value)
}

/// A request that returns at once, its result appended as the land's input and taken at the
/// next `.tick` (a tick land's join that reached its commit).
private let tickRequest: FlowLink<FlowProbeMachine> = .prepare(
    "join", deadline: .seconds(10), runsIn: .inputTurn,
    prepare: { _, value in ProbeRequest(gate: "t\(int(value))", value: int(value)) },
    run: { ask, _ in (ask as! ProbeRequest).value },
    decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in model.committed.append(int(value)); return value }))

private let finish: FlowLink<FlowProbeMachine> = .validate("insert", supersedes: nil, acquires: nil, decision: FlowDecision(
    validate: { _, value in .accept(value) },
    apply: { model, value, _ in model.committed.append(int(value)); return value }))

private func flow(_ links: [FlowLink<FlowProbeMachine>], failingOn board: ProbeBoard? = nil) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition(
        name: "join", links: links, commitLink: links.count - 1, kind: .flow,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in
            // The land fails from inside the exit body: the step's final check must read it.
            board?.fail("failed in onSuperseded")
            return .refused(ProbeRefusal.superseded)
        },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) })
}

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

/// The call's outcome as text, or "unanswered" when the core still holds its caller (read in
/// one segment with the table, so no step runs between them).
private func answer(_ task: Task<Int, any Error>, pending: Bool) async -> String {
    guard !pending, let result = await raceHangBound(task) else { return "unanswered" }
    return outcome(result)
}

private struct Snapshot {
    let pending: Bool
    let reservations: Int
    let retiring: [RequestID: FlowSeam]
    let inFlight: [FlowSeam]
    let records: Int
}

private extension FlowProbeActor {
    func snapshot(for caller: InputID) -> Snapshot {
        let table = flows
        return Snapshot(
            pending: core.waiters[caller] != nil, reservations: reservations, retiring: table.retiring,
            inFlight: table.inFlight.values.sorted { $0.filing < $1.filing }, records: table.records.count)
    }

    /// Whether the core still holds a barrier registration for `caller`.
    func waitsOn(_ caller: InputID) -> Bool { core.rt.barrierWaiters[caller] != nil }

    func caller(of value: Int) -> InputID? {
        flows.records.first { int($0.value.value) == value }?.value.caller
    }
}

@Suite("#954 Q-5b-1 (B): a supersede ends the parked older instance in the claiming step", .timeLimit(.minutes(1)))
struct FlowSupersedeWalkTests {
    @Test("Parked on a request: the older caller is answered, its reservation freed and its request retired before its worker returns")
    func parkedOnARequest() async throws {
        let actor = FlowProbeActor([flow([intake, heldRequest])])
        let fixture = actor.fixture
        defer { fixture.open("g1"); fixture.open("g2") }
        let first = call(actor, 1)
        try #require(await fixture.reach("at g1"))
        try #require(await fixture.reach("registered g1"))
        let firstSeam = try #require(actor.calls.all.first?.0)
        let firstRequest = try #require(await actor.flows.inFlight.first { $0.value == firstSeam }?.key)
        let firstCaller = try #require(await actor.caller(of: 1))

        let second = call(actor, 2)
        try #require(await fixture.reach("at g2"))
        let secondSeam = try #require(actor.calls.all.last?.0)
        let s = try #require(await withinTurnHangBound { await actor.snapshot(for: firstCaller) })
        let firstAnswer = await answer(first, pending: s.pending)
        #expect(firstAnswer == "superseded", "call 1: \(firstAnswer)")
        #expect(s.reservations == 1, "reservations: \(s.reservations)")
        #expect(s.retiring[firstRequest] == firstSeam, "retiring: \(s.retiring)")
        #expect(s.inFlight == [secondSeam], "inFlight: \(s.inFlight)")

        // The late result only retires: no second answer, no commit.
        fixture.open("g1")
        fixture.open("g2")
        #expect(outcome(try #require(await raceHangBound(second))) == "success 2")
        #expect(await actor.committed == [2])
        _ = await withinTurnHangBound { await actor.send(.end) }
        let flows = await actor.flows
        #expect(flows.isEmpty, "\(flows.retiring)")
    }

    @Test("Parked on a gate's wait: the older caller is answered and its reservation freed in the claiming step")
    func parkedOnAWait() async throws {
        let actor = FlowProbeActor([flow([intake, leaveWait, finish])])
        let fixture = actor.fixture
        let first = call(actor, 1)
        try #require(await fixture.reach("barrier wait #1"))
        let firstCaller = try #require(await actor.caller(of: 1))

        let second = call(actor, 2)
        try #require(await fixture.reach("barrier wait #2"))
        let s = try #require(await withinTurnHangBound { await actor.snapshot(for: firstCaller) })
        let firstAnswer = await answer(first, pending: s.pending)
        #expect(firstAnswer == "superseded", "call 1: \(firstAnswer)")
        #expect(s.reservations == 1, "reservations: \(s.reservations)")
        #expect(s.records == 1, "records: \(s.records)")
        // The walk took call 1's own wait: the barrier ended no flow wait it had to find.
        let flows = await actor.flows
        #expect(flows.strayFlowWaits == 0 && flows.waitEndedForAFlow == 0,
                "stray \(flows.strayFlowWaits), wait ended \(flows.waitEndedForAFlow)")
        #expect(await !actor.waitsOn(firstCaller), "call 1's registration is still in the barrier")

        _ = await withinTurnHangBound { await actor.send(.end) }
        #expect(await answer(second, pending: false) == "landShuttingDown")
    }

    @Test("Parked on a timer: the older caller is answered, its reservation freed and its timer dropped")
    func parkedOnATimer() async throws {
        let actor = FlowProbeActor([flow([intake, longTimer, finish])])
        let first = call(actor, 1)
        // The begin's step parks the instance on its timer (the intake and the gate run in it).
        try #require(await actor.fixture.reach("begun #1"))
        try #require(await actor.flows.records.values.first(where: { int($0.value) == 1 })?.timerAt != nil)
        let firstCaller = try #require(await actor.caller(of: 1))

        let second = call(actor, 2)
        try #require(await actor.fixture.reach("begun #2"))
        try #require(await actor.flows.records.values.first(where: { int($0.value) == 2 })?.timerAt != nil)
        let s = try #require(await withinTurnHangBound { await actor.snapshot(for: firstCaller) })
        let firstAnswer = await answer(first, pending: s.pending)
        #expect(firstAnswer == "superseded", "call 1: \(firstAnswer)")
        #expect(s.reservations == 1, "reservations: \(s.reservations)")
        #expect(s.records == 1, "records: \(s.records)")
        // Call 1's timer (2 s) went with its key: one timer left, call 2's (10 s). Past call 1's
        // instant, no timer input steps.
        let timers = await actor.pendingWork(.timers)
        #expect(timers == 1, "timers: \(timers)")
        actor.clock.advance(to: 3)
        _ = await withinTurnHangBound { await actor.send(.noop) }
        #expect(await actor.flows.staleTimers == 0, "a dropped instance's timer stepped")

        _ = await withinTurnHangBound { await actor.send(.end) }
        #expect(await answer(second, pending: false) == "landShuttingDown")
    }

    // Q-5b-2 = A (the maintainer, 2026-12-10): an older instance whose `.inputTurn` result is
    // appended and not yet taken is ended by the claiming step like every other parked one; its
    // input turn finds no record, so the result is dropped (no reply, no hold) and counted.
    @Test("Appended for its input turn: the older caller is answered and its reservation freed before the tick, which drops its result")
    func appendedForItsInputTurn() async throws {
        let actor = FlowProbeActor([flow([intake, tickRequest])])
        let first = call(actor, 1)
        // The result's step appends it as the land's input, taken at the next `.tick`.
        try #require(await actor.fixture.reach("result #1"))
        try #require(await actor.flows.records.values.first(where: { int($0.value) == 1 })?.inputTurn != nil)
        let firstCaller = try #require(await actor.caller(of: 1))

        let second = call(actor, 2)
        try #require(await actor.fixture.reach("result #2"))
        try #require(await actor.flows.records.values.first(where: { int($0.value) == 2 })?.inputTurn != nil)
        let s = try #require(await withinTurnHangBound { await actor.snapshot(for: firstCaller) })
        let firstAnswer = await answer(first, pending: s.pending)
        #expect(firstAnswer == "superseded", "call 1: \(firstAnswer)")
        #expect(s.reservations == 1, "reservations: \(s.reservations)")
        #expect(s.records == 1, "records: \(s.records)")

        // The tick takes both appended results: call 1's finds no record and is dropped.
        _ = await withinTurnHangBound { await actor.send(.tick) }
        #expect(outcome(try #require(await raceHangBound(second))) == "success 2")
        #expect(await actor.committed == [2])
        let flows = await actor.flows
        #if DEBUG
        // A debug-only witness: the drop is counted.
        #expect(flows.unmatchedInputTurns == 1, "unmatched: \(flows.unmatchedInputTurns)")
        #endif
        #expect(flows.isEmpty && flows.inputTurns.isEmpty, "\(flows.records) \(flows.inputTurns)")
        _ = await withinTurnHangBound { await actor.send(.end) }
    }

    @Test("A failed final check in the claiming step leaves the older instance parked as it was")
    func failedCheckLeavesTheOlderParked() async throws {
        let actor = FlowProbeActor([flow([intake, leaveWait, finish])])
        let fixture = actor.fixture
        let first = call(actor, 1)
        try #require(await fixture.reach("barrier wait #1"))
        let firstCaller = try #require(await actor.caller(of: 1))

        actor.board.fail("gate closed")
        let second = call(actor, 2)
        // The claiming step is the begin's: its final check reads the failure and settles.
        try #require(await actor.fixture.reach("begun #2"))
        let flows = await actor.flows
        #expect(flows.settlements > 0, "the claiming step committed with the land failed")
        let s = try #require(await withinTurnHangBound { await actor.snapshot(for: firstCaller) })
        #expect(s.pending, "call 1 was answered in a step that settled")
        #expect(s.reservations == 1, "reservations: \(s.reservations)")
        let older = try #require(flows.records.values.first { int($0.value) == 1 }, "the older record left: \(flows.records)")
        #expect(older.waitKey != nil, "the older wait was taken")
        #expect(await actor.waitsOn(firstCaller), "the older registration left the core")
        _ = await withinTurnHangBound { await actor.send(.end) }
        _ = await raceHangBound(first)
        _ = await raceHangBound(second)
    }

    @Test("A failure raised by onSuperseded settles the claiming step: the walk's exit body runs before the final check")
    func onSupersededRunsBeforeTheCheck() async throws {
        let board = ProbeBoard()
        let actor = FlowProbeActor([flow([intake, leaveWait, finish], failingOn: board)], board: board)
        let fixture = actor.fixture
        let first = call(actor, 1)
        try #require(await fixture.reach("barrier wait #1"))
        let firstCaller = try #require(await actor.caller(of: 1))

        let second = call(actor, 2)
        // The claiming step is the begin's: it either settles (the check read the failure) or
        // commits, which parks call 2 on its wait.
        try #require(await actor.fixture.reach("begun #2"))
        #expect(await actor.flows.settlements > 0, "the claiming step committed after its exit body failed the land")
        let s = try #require(await withinTurnHangBound { await actor.snapshot(for: firstCaller) })
        #expect(s.pending, "call 1 was answered by a step whose exit body failed the land")
        #expect(s.records == 1, "records: \(s.records)")
        _ = await withinTurnHangBound { await actor.send(.end) }
        _ = await raceHangBound(first)
        _ = await raceHangBound(second)
    }
}
