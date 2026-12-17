import Foundation
// `@testable`: #1213's cases read the core's mirror of the engine's retiring requests.
@testable import SwiftStateTurns
import SwiftStateTurnsTesting
import Testing

// #954 step 1a: the flow engine's precedence and settlement rules (plan §4.9), one or more cases
// per rule, first written for Review's NOT GOs on plan rev 0.3.3 (issuecomment-7453124757) and
// rev 0.3.4 (PR #1112's review, and its second round). Each case runs with every rule on
// (`FlowRules.all`). Two selective mutations each rule's cases must catch, in a debug build: the
// rule's switch off (`FLOW_PROBE_RULES_OFF`, the engine as rev 0.3.3 wrote it), and one other
// plausible wrong implementation (`FLOW_PROBE_MUTANT`).

// MARK: - Definitions

/// A count a closure can bump from user code (validate and gate bodies can't write the model).
private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// #1295: the instance IDs a host step's `flowEnd` returned.
private final class KeptIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [FlowInstanceID] = []
    func set(_ ids: [FlowInstanceID]) { lock.withLock { stored = ids } }
    var ids: [FlowInstanceID] { lock.withLock { stored } }
}

/// The carried value as the probe's `Int` (the engine holds it erased, plan §4.1).
private func int(_ value: any FlowValue) -> Int { value as! Int }

/// The probe's exits: the join's answers (plan §3.1).
private struct ProbeExits {
    let onDrain: @Sendable (FlowProbeMachine, Int) -> FlowExit<any FlowValue> = { _, _ in .refused(ProbeRefusal.landShuttingDown) }
    let onSuperseded: @Sendable (FlowProbeMachine, Int) -> FlowExit<any FlowValue> = { _, _ in .refused(ProbeRefusal.superseded) }
    let onCancelled: @Sendable (FlowProbeMachine, Int) -> FlowExit<any FlowValue> = { _, _ in .failed(CancellationError()) }
    let onFailure: @Sendable (FlowProbeMachine, Int, any Error) -> FlowExit<any FlowValue> = { _, _, error in .failed(error) }
}

private func intake(scope: String? = nil) -> FlowLink<FlowProbeMachine> {
    var supersedes: (@Sendable (any FlowValue) -> FlowScope)?
    if let scope { supersedes = { _ in FlowScope(scope) } }
    let validate: @Sendable (FlowProbeMachine, any FlowValue) -> FlowVerdict<any FlowValue> = { _, value in .accept(value) }
    let apply: @Sendable (inout FlowProbeMachine, any FlowValue, any FlowValue) -> any FlowValue = { model, value, _ in
        model.reservations += 1
        return value
    }
    return .validate("intake", supersedes: supersedes, acquires: "reservation", decision: FlowDecision(validate: validate, apply: apply))
}

/// The takeover's gate: waits once on "leave" (with `timeout`), then opens. `runs` counts its body.
private func takeover(timeout: Duration? = nil, runs: Count = Count()) -> FlowLink<FlowProbeMachine> {
    .gate("takeover", maxRuns: 2) { _, value, wake in
        runs.bump()
        return wake.isFirst ? .wait("leave", timeout: timeout) : .open(value)
    }
}

private func join(runsIn: FlowRunsIn = .completion, deadline: Duration? = nil, fails: Bool = false, acts: Bool = false,
                  validates: Count = Count()) -> FlowLink<FlowProbeMachine> {
    .prepare("join", deadline: deadline, runsIn: runsIn,
             prepare: { _, value in ProbeRequest(gate: "g\(value)", value: int(value), fails: fails, acts: acts) },
             run: probeRun, decision: FlowDecision(validate: { _, value in
                 validates.bump()
                 return .accept(value)
             }, apply: { model, value, _ in model.committed.append(int(value)); return value }))
}

private func definition(_ links: [FlowLink<FlowProbeMachine>], commitLink: Int? = nil, kind: FlowKind = .flow) -> FlowDefinition<FlowProbeMachine> {
    let e = ProbeExits()
    return FlowDefinition(name: kind == .flow ? "join" : "action", links: links, commitLink: commitLink ?? links.count - 1, kind: kind,
                          onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
}

/// The join's shape (plan §3.1): intake (a reservation), the takeover gate, the commit link.
private func joinFlow(runsIn: FlowRunsIn = .completion, deadline: Duration? = nil, fails: Bool = false,
                      gate: Bool = true, gateTimeout: Duration? = nil, gateRuns: Count = Count(),
                      scope: String? = nil, acts: Bool = false, validates: Count = Count()) -> FlowDefinition<FlowProbeMachine> {
    let links = [intake(scope: scope)] + (gate ? [takeover(timeout: gateTimeout, runs: gateRuns)] : [])
        + [join(runsIn: runsIn, deadline: deadline, fails: fails, acts: acts, validates: validates)]
    return definition(links)
}

private let insert: FlowLink<FlowProbeMachine> = .validate("insert", supersedes: nil, acquires: nil, decision: FlowDecision(
    validate: { _, value in .accept(value) },
    apply: { model, value, _ in model.committed.append(int(value)); return value }))

/// The join with a synchronous commit link right after the gate: the resume's step runs both.
private func syncCommitFlow() -> FlowDefinition<FlowProbeMachine> {
    definition([intake(), takeover(), insert], commitLink: 2)
}

/// A handler (an action with a resolver) as a one-link chain: today's action order (MF-5).
private func handler(runsIn: FlowRunsIn, fails: Bool, deadline: Duration? = nil) -> FlowDefinition<FlowProbeMachine> {
    definition([join(runsIn: runsIn, deadline: deadline, fails: fails)], commitLink: 0, kind: .handler)
}

/// A link whose validate refuses.
private struct LateRefusal: Error {}

/// The flows a begin on an ended core is tried with: a gate's wait, a request, only synchronous
/// links (which would commit), and a refusing link (whose exit would answer its failure).
enum LateFlow: String, CaseIterable, Sendable, CustomStringConvertible {
    case gate, request, synchronous, refusing

    var description: String { rawValue }

    fileprivate var flowDefinition: FlowDefinition<FlowProbeMachine> {
        switch self {
        case .gate: joinFlow()
        case .request: joinFlow(gate: false)
        case .synchronous: definition([intake(), insert], commitLink: 1)
        case .refusing:
            definition([intake(), .validate("refuse", supersedes: nil, acquires: nil, decision: FlowDecision(
                validate: { _, _ in .refuse(LateRefusal()) },
                apply: { _, value, _ in value }))], commitLink: 1)
        }
    }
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

/// The instance that `value` began, and its caller.
private func instance(of value: Int, _ actor: FlowProbeActor) async -> (FlowInstanceID, FlowRecord<FlowProbeMachine>)? {
    await actor.flows.records.first { int($0.value.value) == value }.map { ($0.key, $0.value) }
}

private func caller(of value: Int, _ actor: FlowProbeActor) async -> InputID? {
    await instance(of: value, actor)?.1.caller
}

/// Whether the actor's requests all close within the hang bound.
private func quiesces(_ actor: FlowProbeActor) async -> Bool {
    let wait = Task { await actor.waitForQuiescence(.requests) }
    if case .success(true)? = await raceHangBound(wait) { return true }
    return false
}

private func cancelIgnoringCaller(of value: Int, _ actor: FlowProbeActor) async -> Bool {
    guard let id = await caller(of: value, actor) else { return false }
    actor.board.cancel(id)
    await actor.send(.wake(id))
    return true
}

@Suite("#954 step 1a: the flow engine's rules", .timeLimit(.minutes(2)))
struct FlowEngineRuleTests {
    // MARK: MF-1: cancellation through the queued resume, and the delivery boundary

    @Test("MF-1: a .cancelsCall caller cancelled in the flush after its release, before the resume, ends the flow cancelled")
    func cancelAfterReleaseBeforeResume() async {
        let actor = FlowProbeActor([joinFlow()])
        let task = call(actor, 7, .cancelsCall)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        // The flush between the release's step and the resume's cancels the caller: the release
        // read `cancelled == false`. The resume steps before the cancel's hop.
        await actor.cancel(onNextFlush: task)
        await actor.send(.release("leave"))
        #expect(await answer(task) == "cancelled")
        if actor.fixture.isOpen("at g7") { actor.fixture.open("g7") }
        await actor.send(.end)
        #expect(await actor.committed == [], "the flow advanced past the seam and committed")
        #if DEBUG
        let exitLog = await actor.flows.exitLog
        #expect(exitLog.contains("f1 cancelled"), "\(exitLog)")
        #endif
        #expect(await actor.reservations == 0)
    }

    @Test("MF-1: the cancel's hop lands before the resume (it clears the core's flag): the resume still ends the flow, and files nothing")
    func cancelHopBeforeResume() async {
        let actor = FlowProbeActor([joinFlow()])
        let task = call(actor, 7, .cancelsCall)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        // The resume queues behind the instance's key, held by a request parked at "hold".
        await actor.send(.releaseHeld("leave", gate: "hold"))
        guard await actor.fixture.reach("at hold") else { return }
        task.cancel()
        #expect(await answer(task) == "cancelled", "the hop answered the caller")
        actor.fixture.open("hold")
        guard await actor.fixture.reach("unblocked #1") else { return }
        await actor.send(.noop)
        #expect(await actor.pendingWork(.requests) == 0, "the resume filed the join's request: the flow advanced past the seam")
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 cancelled"])
        #endif
        if actor.fixture.isOpen("at g7") { actor.fixture.open("g7") }
        await actor.send(.end)
        #expect(await actor.committed == [])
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
    func cancelAtTheCommitPoint() async throws {
        let before = FlowProbeActor([syncCommitFlow()])
        let early = call(before, 7)
        guard await before.fixture.reach("barrier wait #1") else { return }
        let id = try #require(await caller(of: 7, before))
        before.board.cancel(id)
        await before.send(.release("leave"))
        #expect(await answer(early) == "cancelled")
        #expect(await before.committed == [])

        let after = FlowProbeActor([syncCommitFlow()])
        let late = call(after, 8)
        guard await after.fixture.reach("barrier wait #1") else { return }
        let lateID = try #require(await caller(of: 8, after))
        await after.send(.release("leave"))
        #expect(await answer(late) == "success 8")
        after.board.cancel(lateID)
        await after.send(.wake(lateID))
        #expect(await after.committed == [8])
        #expect(await after.flows.records.isEmpty)
        await before.send(.end)
        await after.send(.end)
    }

    @Test("MF-1: a cancel while a link after the commit runs isn't read: the flow completes and files nothing more")
    func cancelPastTheCommit() async throws {
        let actor = FlowProbeActor([definition([intake(), insert, join()], commitLink: 1)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        #expect(await actor.committed == [7])
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7, 7])
        #expect(await actor.pendingWork(.requests) == 0)
        #expect(await actor.flows.records.isEmpty)
        await actor.send(.end)
    }

    @Test("MF-1 (rev 0.3.4): a handler delivered to its input turn and cancelled before that turn applies and answers")
    func deliveryEndsAHandlersCancel() async throws {
        let actor = FlowProbeActor([handler(runsIn: .inputTurn, fails: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #expect(await actor.read { $0.pendingLand.count } == 1, "delivered")
        actor.board.cancel(id)
        await actor.send(.tick)
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7])
        await actor.send(.end)
    }

    @Test("MF-1 (rev 0.3.4) control: a flow (the join) delivered to its input turn still reads the cancel there")
    func deliveryKeepsAFlowsCancel() async throws {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        actor.board.cancel(id)
        await actor.send(.tick)
        #expect(await answer(task) == "cancelled")
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    // MARK: MF-2: one terminal transition per request, and the wait's outcome

    // Debug builds only: it turns a rule off, which a release build's table refuses.
    #if DEBUG
    @Test("MF-1 (rev 0.3.5): the .ignoresCancel wake checks the scope's fence before the cancel: a superseded instance answers superseded")
    func wakeChecksTheFenceFirst() async {
        // The supersede walk off: this case pins check 3 at a later seam, the backstop the
        // build keeps; with the walk on, the claim ends the older instance first (Q-5b-2 = A).
        let actor = FlowProbeActor([joinFlow(scope: "p1")], rules: FlowProbeActor.rulesFromEnvironment.subtracting(.supersedeWalk))
        let older = call(actor, 1)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let newer = call(actor, 2)
        guard await actor.fixture.reach("barrier wait #2") else { return }
        #expect(await cancelIgnoringCaller(of: 1, actor))
        #expect(await answer(older) == "superseded")
        await actor.send(.end)
        #expect(await answer(newer) == "landShuttingDown")
    }
    #endif

    // MARK: Fail-stop (rev 0.3.5 MF-1): once the land's failure is recorded, no link runs

    @Test("Fail-stop: a resume queued by a successful release, run after the failure was recorded, runs no gate and settles")
    func failStopHaltsAQueuedResume() async throws {
        let gateRuns = Count()
        let actor = FlowProbeActor([joinFlow(gateRuns: gateRuns)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        // A successful release: the resume queues behind the instance's key, held at "hold".
        await actor.send(.releaseHeld("leave", gate: "hold"))
        guard await actor.fixture.reach("at hold") else { return }
        actor.board.fail("gate closed")
        await actor.send(.check)
        #expect(await actor.flows.landFailure == "gate closed", "a step recorded the failure")
        actor.fixture.open("hold")
        guard await actor.fixture.reach("unblocked #1") else { return }
        await actor.send(.noop)
        // Before the end: the real resume ran, and settled.
        #expect(gateRuns.count == 1, "the queued resume ran the gate after the land failed")
        let record = await actor.flows.records[id]
        #expect(record?.resumeQueued == false, "a consumed resume is still queued on record")
        #expect(record?.awaitingEnd == true)
        #expect(await actor.pendingWork(.requests) == 0)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.reservations == 0)
    }

    /// #1335 F5-0: a failure posted as mail while a step runs, after its part 1, still stops the
    /// commit: the engine calls the host's take right before its final check, so a host whose
    /// failure arrives as mail reads it there. Red without the take: the commit answers 7.
    @Test("Fail-stop: a failure mail posted during a commit's step is taken before the final check and settles it")
    func failStopTakesMailBeforeTheFinalCheck() async {
        let poster = ProbeMailPoster()
        let posting: FlowLink<FlowProbeMachine> = .validate("post", supersedes: nil, acquires: nil, decision: FlowDecision(
            validate: { _, value in .accept(value) },
            apply: { model, value, _ in
                poster.post(.fail("posted"))
                model.committed.append(int(value))
                return value
            }))
        let actor = FlowProbeActor([definition([intake(), posting], commitLink: 1)])
        poster.actor = actor
        actor.board.takesFailureMail = true
        let task = call(actor, 7)
        #expect(await answer(task) != "7", "the commit went out with a failure posted in its step")
        #expect(await actor.flows.landFailure == "posted", "the step recorded the posted failure")
        await actor.send(.end)
    }

    @Test("Fail-stop: a request's result after the failure was recorded runs no validate or apply")
    func failStopHaltsAnInFlightResult() async {
        let validates = Count()
        let actor = FlowProbeActor([joinFlow(gate: false, validates: validates)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.board.fail("gate closed")
        await actor.send(.check)
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #expect(validates.count == 0, "validate ran after the land failed")
        #expect(await actor.committed == [], "apply ran after the land failed")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.reservations == 0)
    }

    @Test("Fail-stop: a delivered input's turn after the failure was recorded runs no validate or apply")
    func failStopHaltsADeliveredInput() async {
        let validates = Count()
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false, validates: validates)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        actor.board.fail("gate closed")
        await actor.send(.check)
        await actor.send(.tick)
        #expect(validates.count == 0, "validate ran after the land failed")
        #expect(await actor.committed == [], "apply ran after the land failed")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.reservations == 0)
    }

    @Test("Fail-stop: a worker's act after the failure was recorded is refused, and its body doesn't run")
    func failStopRefusesAnAct() async throws {
        let actor = FlowProbeActor([joinFlow(gate: false, acts: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.board.fail("gate closed")
        await actor.send(.check)
        #expect(await actor.flows.landFailure == "gate closed", "a step recorded the failure")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await actor.acts == [false], "the worker acted on a failed land")
        #expect(!actor.fixture.isOpen("act body f1"), "the act's body ran on a failed land")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.reservations == 0)
    }

    @Test("Fail-stop: a result after the failure was recorded settles even when the check reads clear again: its record waits for the end")
    func failStopSettlesWithARecoveredCheck() async throws {
        let validates = Count()
        let actor = FlowProbeActor([joinFlow(gate: false, validates: validates)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.board.fail("gate closed")
        await actor.send(.check)
        // The check reads clear again: only the recorded failure makes the step a settlement.
        actor.board.recover()
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #expect(validates.count == 0, "validate ran after the land failed")
        let record = await actor.flows.records[id]
        #expect(record?.awaitingEnd == true, "the step committed its exit: the live check alone decided")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.reservations == 0)
    }

    @Test("Fail-stop: a failure the supersede walk's exit recorded settles the step, even when the final check reads clear (#1263 r3)")
    func supersedeWalkRecordedFailureSettles() async throws {
        let actor = FlowProbeActor([joinFlow(scope: "p1")])
        let older = call(actor, 1)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let settlementsBefore = await actor.flows.settlements
        // The walk's `.superseded` exit reads the check first and records it; every later read
        // is clear.
        actor.board.failOnce("gate closed")
        let newer = call(actor, 2)
        #expect(await quiesces(actor), "a request never finished")
        #expect(await actor.flows.landFailure == "gate closed", "the exit didn't record the failure")
        #expect(await actor.flows.settlements == settlementsBefore + 1, "the step committed with a failure recorded")
        #expect(await actor.barrierWaiters == 1, "the newer instance's wait was filed on a failed land")
        await actor.send(.end)
        #expect(await answer(older) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
        #expect(await answer(newer) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
    }

    @Test("Fail-stop: a caller's wake after the failure was recorded takes no step and releases nothing, even when the check reads clear again")
    func failStopWakeTakesNoStep() async throws {
        let gateRuns = Count()
        let actor = FlowProbeActor([joinFlow(gateRuns: gateRuns)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.board.fail("gate closed")
        await actor.send(.check)
        actor.board.recover()
        let settlementsBefore = await actor.flows.settlements
        #expect(await cancelIgnoringCaller(of: 7, actor))
        #expect(await actor.flows.settlements == settlementsBefore, "the wake stepped on the failed land")
        #expect(await actor.barrierWaiters == 1, "the wake released the wait after the land failed")
        #expect(await actor.flows.records[id]?.waitKey == "leave")
        #expect(gateRuns.count == 1)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
        #expect(await actor.reservations == 0)
    }

    // MARK: After the end: a filing the ended core refuses

    @Test("A begin that steps after the end runs no link and is answered landClosed", arguments: LateFlow.allCases)
    func beginAfterTheEndIsClosed(flow: LateFlow) async throws {
        let actor = FlowProbeActor([flow.flowDefinition])
        await actor.send(.end)
        let late = Task { try await actor.sendAndWait(.beginControl(definition: 0, value: 9), cancellation: .ignoresCancel) }
        #expect(await answer(late) == "\(FlowError.landClosed(at: FlowPlace(link: 0, phase: .running)))", "a link ran on the ended land")
        // No link ran: the intake's apply took no reservation, and nothing committed.
        #expect(await actor.reservations == 0, "the intake's apply ran on the ended land")
        #expect(await actor.committed == [], "a link wrote the model on the ended land")
        #expect(await actor.flows.records.isEmpty, "the instance stayed parked with no answer")
    }

    @Test("MF-2: a deadline serviced first keeps the completion from validate and apply")
    func deadlineFirst() async {
        let validates = Count()
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false, validates: validates)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        #expect(validates.count == 0, "the late completion was validated")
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

    #if DEBUG
    // These two step a mail between a deadline's close and its abandonment through the core's
    // debug-only hook (`hooks.onDeadlineClosedForTesting`), so they exist in debug builds only; a
    // release run would test no interleaving. `walkRetiresOnce` covers the walk in both.
    @Test("MF-2: a drain that steps between the deadline's close and its abandonment wins the reply")
    func drainBetweenCloseAndAbandonment() async {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        await actor.onDeadlineClosed { [weak actor] _ in _ = actor?.post(.drain) }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "landShuttingDown")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("MF-2: the end stepping between the deadline's close and its abandonment: the walk retires the request, the abandonment is cleanup only")
    func endBetweenCloseAndAbandonment() async {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        await actor.onDeadlineClosed { [weak actor] _ in _ = actor?.post(.end) }
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "landShuttingDown")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        let flows = await actor.flows
        #if DEBUG
        #expect(flows.retiredBy.count == 1 && flows.retiredBy.allSatisfy { $0.hasSuffix(" walk") },
                "the end step didn't retire the request: \(flows.retiredBy)")
        #endif
        #expect(flows.endedTwice == 0, "the instance ended twice")
        #expect(flows.isEmpty, "\(flows.retiring) \(flows.inFlight)")
    }
    #endif

    @Test("MF-2: the end's walk retires an in-flight request in the end step, once; its late result and abandonment are cleanup only")
    func walkRetiresOnce() async {
        let actor = FlowProbeActor([joinFlow(gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        await actor.send(.end)
        #expect(await answer(task) == "landShuttingDown")
        actor.fixture.open("g7")
        guard await actor.fixture.reach("late #1") else { return }
        let flows = await actor.flows
        #if DEBUG
        #expect(flows.retiredBy.count == 1 && flows.retiredBy.allSatisfy { $0.hasSuffix(" walk") },
                "the request wasn't retired once, by the walk: \(flows.retiredBy)")
        #endif
        #expect(flows.isEmpty, "\(flows.retiring) \(flows.inFlight)")
    }

    @Test("MF-2: a gate's timeout after the drain began answers the drain")
    func gateTimeoutAfterDrain() async {
        let actor = FlowProbeActor([joinFlow(gateTimeout: .seconds(5))])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        await actor.send(.drain)
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "landShuttingDown")
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("MF-2: a wake that files the key's other waits again keeps each one's own deadline")
    func wakeKeepsTheOtherWaitsDeadlines() async {
        let actor = FlowProbeActor([joinFlow(gateTimeout: .seconds(5))])
        // Three waits on "leave", filed at 0 s, 2 s and 3 s: deadlines 5 s, 7 s and 8 s.
        let first = call(actor, 1)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        actor.clock.advance(to: 2)
        let second = call(actor, 2)
        guard await actor.fixture.reach("barrier wait #2") else { return }
        actor.clock.advance(to: 3)
        let third = call(actor, 3)
        guard await actor.fixture.reach("barrier wait #3") else { return }
        actor.clock.advance(to: 4)
        #expect(await cancelIgnoringCaller(of: 3, actor))
        #expect(await answer(third) == "cancelled")
        // The wake at 4 s filed the other two again, each with its own absolute deadline: not a
        // fresh budget, not one shared deadline, not none.
        #if DEBUG
        let filed = Array(await actor.flows.waitLimits.suffix(2))
        #expect(filed == ["f1 until 5s", "f2 until 7s"], "\(filed)")
        guard filed == ["f1 until 5s", "f2 until 7s"] else {
            await actor.send(.end)
            return
        }
        #endif
        actor.clock.advance(to: 5)
        #expect(await answer(first) == "\(FlowError.deadline(link: 1))")
        actor.clock.advance(to: 7)
        #expect(await answer(second) == "\(FlowError.deadline(link: 1))")
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("D43: a gate's timed wait isn't quiet: its barrier deadline steps the flow with no release")
    func aTimedWaitIsNotQuiet() async throws {
        let actor = FlowProbeActor([joinFlow(gateTimeout: .seconds(5))])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let before = FlowHarness.handOffs(of: await actor.read { copy $0 })
        #expect(!before.isQuiet, "a timed barrier can step without a release")
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
        #expect(FlowHarness.handOffs(of: await actor.read { copy $0 }).isQuiet)
        await actor.send(.end)
    }

    @Test("MF-2 (rev 0.3.4): a wait that comes back expired is the gate's timeout, not a cancel")
    func expiredWaitIsATimeout() async {
        let actor = FlowProbeActor([joinFlow(gateTimeout: .zero)])
        let task = call(actor, 7)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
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
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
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
        #expect(await quiesces(actor), "a request never finished")
        #expect(await actor.committed == [7], "apply ran before the check (the land keeps it, #1089)")
        let before = await actor.flows
        #expect(before.inFlight.isEmpty, "a consumed request is still in flight")
        #expect(before.records.values.allSatisfy { $0.awaitingEnd && $0.inFlight == nil })
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        let flows = await actor.flows
        #expect(flows.isEmpty, "\(flows.records.keys) \(flows.retiring) \(flows.inFlight)")
        #expect(await actor.reservations == 0)
    }

    @Test("MF-3: a begin step whose final check fails files nothing it asked for, and its caller gets the framework's answer")
    func failedCheckFilesNothing() async {
        let actor = FlowProbeActor([joinFlow(gate: false)])
        actor.board.fail("gate closed")
        let task = call(actor, 7)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.flows.inFlight.isEmpty)
        #expect(await actor.pendingWork(.requests) == 0)
        #expect(await actor.reservations == 0, "the provisional hold was released")
        await actor.send(.end)
    }

    @Test("MF-3: a completion step whose final check fails files no next request: requests are filed at the commit")
    func failedCheckFilesNoNextRequest() async {
        let notify: FlowLink<FlowProbeMachine> = .prepare("notify", deadline: nil, runsIn: .completion,
                                                           prepare: { _, value in ProbeRequest(gate: "n\(value)", value: int(value)) },
                                                           run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) },
                                                                                  apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([intake(), join(), notify], commitLink: 1)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.board.fail("gate closed")
        actor.fixture.open("g7")
        // The result's step runs the join and asks for "notify" in part 1; its check fails.
        #expect(await quiesces(actor), "a request was filed in a step that didn't commit")
        #expect(!actor.fixture.isOpen("at n7"))
        if actor.fixture.isOpen("at n7") { actor.fixture.open("n7") }
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
    }

    @Test("MF-3: a release after the land failed releases nothing and runs no gate; a stray resume runs none either")
    func releaseAfterAFailureSettles() async throws {
        let gateRuns = Count()
        let actor = FlowProbeActor([joinFlow(gateRuns: gateRuns)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.board.fail("gate closed")
        await actor.send(.release("leave"))
        await actor.send(.resume(id))
        // Before the end: the wait is still the core's, the record holds no resume, and the gate
        // (user code) ran only its first time.
        #expect(await actor.barrierWaiters == 1, "the release ran after the land failed")
        let record = await actor.flows.records[id]
        #expect(record?.resumeQueued == false, "a consumed resume is still queued on record")
        #expect(gateRuns.count == 1, "the gate ran again after the land failed")
        #expect(await actor.pendingWork(.requests) == 0)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
        #expect(await actor.reservations == 0)
    }

    @Test("Fail-stop: a release after the failure was recorded releases nothing, even when its final check passes again")
    func releaseReadsTheRecordedFailure() async throws {
        let gateRuns = Count()
        let actor = FlowProbeActor([joinFlow(gateRuns: gateRuns)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.board.fail("gate closed")
        await actor.send(.check)
        #expect(await actor.flows.landFailure == "gate closed", "a step recorded the failure")
        // The check now reads clear: only the recorded failure stops the release.
        actor.board.recover()
        await actor.send(.release("leave"))
        await actor.send(.noop)
        #expect(await actor.barrierWaiters == 1, "the release ran after the land failed")
        let record = await actor.flows.records[id]
        #expect(record?.waitKey == "leave", "the release took the wait after the land failed")
        #expect(gateRuns.count == 1, "the gate ran again after the land failed")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
        #expect(await actor.reservations == 0)
    }

    @Test("MF-3: a gate's timeout whose step fails its check clears the wait from the record before the end")
    func failedCheckInATimeoutStep() async throws {
        let actor = FlowProbeActor([joinFlow(gateTimeout: .seconds(5))])
        let task = call(actor, 7)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.board.fail("gate closed")
        actor.clock.advance(to: 5)
        guard await actor.fixture.reach("wait ended #1") else { return }
        let record = await actor.flows.records[id]
        #expect(record?.waitKey == nil, "the record names a wait the core already removed")
        #expect(record?.awaitingEnd == true)
        #expect(await actor.barrierWaiters == 0)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
        #expect(await actor.flows.isEmpty)
    }

    @Test("MF-3: a completion step whose check fails files no gate wait: waits are filed at the commit")
    func failedCheckFilesNoWait() async {
        let actor = FlowProbeActor([definition([intake(), join(), takeover()], commitLink: 1)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.board.fail("gate closed")
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #expect(await actor.barrierWaiters == 0, "a wait was filed in a step that didn't commit")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
    }

    @Test("MF-3: an input turn whose step fails its check takes the input turn off the record before the end")
    func failedCheckInAnInputTurnStep() async throws {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        actor.board.fail("gate closed")
        await actor.send(.tick)
        let flows = await actor.flows
        #expect(flows.inputTurns.isEmpty, "a consumed input turn is still on record")
        #expect(flows.records[id]?.inputTurn == nil)
        #expect(flows.records[id]?.awaitingEnd == true)
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .running)))")
    }

    // MARK: MF-4: a pending .inputTurn flow when its input drops

    @Test("MF-4: a drain before endAll: the drop step answers landClosed and releases the hold, the sequence and the fence, before the end")
    func dropStepOwnsTheInputTurn() async {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false, scope: "p1")])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #expect(await actor.read { $0.pendingLand.count } == 1, "the result was appended as the land's input")
        await actor.send(.drain)
        #expect(await answer(task) == "\(FlowError.landClosed(at: FlowPlace(link: 1, phase: .pendingInputTurn)))", "the drop step didn't answer")
        let flows = await actor.flows
        #expect(flows.records.isEmpty, "the drop step left the instance")
        #expect(flows.inputTurns.isEmpty, "the sequence is still bound")
        #expect(flows.latest.isEmpty, "the fence still names the instance")
        #expect(await actor.reservations == 0, "the drop step didn't release the hold")
        await actor.send(.end)
        let ended = await actor.flows
        #expect(ended.endedTwice == 0)
        #if DEBUG
        #expect(ended.acquiresReleased.count == 1, "\(ended.acquiresReleased)")
        #endif
        #expect(await actor.committed == [])
    }

    @Test("MF-4: the end by mail drops the land's pending input through the drop step, as the end by input does")
    func mailEndDropsThePendingInput() async {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #expect(actor.post(.end))
        #expect(await answer(task) == "\(FlowError.landClosed(at: FlowPlace(link: 1, phase: .pendingInputTurn)))")
        #expect(await actor.read { $0.pendingLand }.isEmpty, "the mail's end left the input with the land")
        let flows = await actor.flows
        #expect(flows.isEmpty && flows.inputTurns.isEmpty)
        #expect(await actor.reservations == 0)
    }

    @Test("MF-4: a drop step whose final check fails answers the land's failure in that step")
    func dropStepWithAFailedCheck() async {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        actor.board.fail("gate closed")
        await actor.send(.drain)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .pendingInputTurn)))")
        #expect(await actor.flows.records.isEmpty)
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("MF-4 control: the input's turn takes it and the flow completes")
    func inputTurnTakesIt() async {
        let actor = FlowProbeActor([joinFlow(runsIn: .inputTurn, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        await actor.send(.tick)
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7])
        await actor.send(.end)
    }

    // MARK: MF-5: the result's precedence

    @Test("MF-5: a handler whose resolver fails and whose caller cancelled answers the failure, as today", arguments: [FlowRunsIn.completion, .inputTurn])
    func handlerFailureBeatsCancel(_ runsIn: FlowRunsIn) async throws {
        let actor = FlowProbeActor([handler(runsIn: runsIn, fails: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "\(ProbeFailure(value: 7))")
        await actor.send(.end)
    }

    @Test("MF-5: a handler whose resolver fails with no cancel answers the failure", arguments: [FlowRunsIn.completion, .inputTurn])
    func handlerLoneFailure(_ runsIn: FlowRunsIn) async {
        let actor = FlowProbeActor([handler(runsIn: runsIn, fails: true)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        actor.fixture.open("g7")
        #expect(await quiesces(actor), "a request never finished")
        #if DEBUG
        let exitLog = await actor.flows.exitLog
        #expect(exitLog == ["f1 failure(\(ProbeFailure(value: 7)))"], "the failure was lost: \(exitLog)")
        #endif
        await actor.send(.end)
        #expect(await answer(task) == "\(ProbeFailure(value: 7))")
    }

    @Test("MF-5 (rev 0.3.5): a handler's request deadline is routed before its caller's cancel, as a failed resolution is today")
    func handlerDeadlineBeatsCancel() async throws {
        let actor = FlowProbeActor([handler(runsIn: .completion, fails: false, deadline: .seconds(5))])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        actor.board.cancel(id)
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
        actor.fixture.open("g7")
        await actor.send(.end)
    }

    @Test("MF-5 control: a handler whose resolver succeeds and whose caller cancelled before delivery answers the cancel", arguments: [FlowRunsIn.completion, .inputTurn])
    func handlerCancelOnSuccess(_ runsIn: FlowRunsIn) async throws {
        let actor = FlowProbeActor([handler(runsIn: runsIn, fails: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "cancelled")
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    @Test("MF-5 control: a flow (the join) whose resolver fails and whose caller cancelled answers the cancel, as today's KCD:1745")
    func flowCancelBeatsFailure() async throws {
        let actor = FlowProbeActor([joinFlow(fails: true, gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let id = try #require(await caller(of: 7, actor))
        actor.board.cancel(id)
        actor.fixture.open("g7")
        #expect(await answer(task) == "cancelled")
        await actor.send(.end)
    }

    // MARK: Should 2: the fence at a cross-core act

    @Test("Should 2: a superseded instance's act is refused, and the current one's acts")
    func supersededActIsRefused() async {
        let actor = FlowProbeActor([joinFlow(gate: false, scope: "p1", acts: true)])
        let older = call(actor, 1)
        guard await actor.fixture.reach("at g1") else { return }
        let newer = call(actor, 2)
        guard await actor.fixture.reach("at g2") else { return }
        actor.fixture.open("g1")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await answer(older) == "superseded")
        actor.fixture.open("g2")
        guard await actor.fixture.reach("acted 2") else { return }
        #expect(await actor.acts == [false, true], "the superseded instance acted, or the current one didn't")
        #expect(await actor.staleActsRefused == 1)
        #expect(actor.fixture.isOpen("act body f2"), "the current act answered true but ran no body")
        #expect(!actor.fixture.isOpen("act body f1"), "the superseded act's body ran")
        #expect(await answer(newer) == "success 2")
        await actor.send(.end)
    }

    #if DEBUG
    // Debug only: the act's hold is a debug build's (`flowAct(_:before:_:)`).

    /// A one-request flow under the scope "p1" whose worker acts behind the test's hold.
    private func heldAct() -> FlowDefinition<FlowProbeMachine> {
        definition([intake(scope: "p1"), .prepare(
            "join", deadline: nil, runsIn: .completion,
            prepare: { _, value in ProbeRequest(gate: "g\(value)", value: int(value), acts: true, holdsAct: true) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) },
                                   apply: { model, value, _ in model.committed.append(int(value)); return value }))])
    }

    @Test("D20: an act behind a hold reads its fence after the hold: nothing landed, it runs and none is counted refused")
    func aHeldActRunsWhenNothingLanded() async {
        let actor = FlowProbeActor([heldAct()])
        let task = call(actor, 1)
        guard await actor.fixture.reach("at g1") else { return }
        actor.fixture.open("g1")
        guard await actor.fixture.reach("act hold") else { return }
        actor.fixture.open("act release")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await actor.acts == [true])
        #expect(actor.fixture.isOpen("act body f1"))
        #expect(await actor.staleActsRefused == 0)
        #expect(await answer(task) == "success 1")
        await actor.send(.end)
    }

    @Test("D20: a superseding begin that lands during an act's hold: the act is refused and counted, its body doesn't run")
    func aBeginDuringTheHoldRefusesTheAct() async {
        // The joinFlow has no hold and doesn't act: its begin claims the scope, which is what the
        // older act's fence reads after the hold.
        let actor = FlowProbeActor([heldAct(), joinFlow(gate: false, scope: "p1")])
        let older = call(actor, 1)
        guard await actor.fixture.reach("at g1") else { return }
        actor.fixture.open("g1")
        guard await actor.fixture.reach("act hold") else { return }
        // In the hold: the fence hasn't been read. The newer begin claims the scope.
        let newer = call(actor, 2, definition: 1)
        guard await actor.fixture.reach("at g2") else { return }
        actor.fixture.open("act release")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await actor.acts == [false], "the fence was read before the hold: the superseded act ran")
        #expect(!actor.fixture.isOpen("act body f1"), "the superseded act's body ran")
        #expect(await actor.staleActsRefused == 1)
        #expect(await answer(older) == "superseded")
        actor.fixture.open("g2")
        #expect(await answer(newer) == "success 2")
        await actor.send(.end)
    }

    @Test("D20: the land's end during an act's hold: the act is refused and counted")
    func theEndDuringTheHoldRefusesTheAct() async {
        let actor = FlowProbeActor([heldAct()])
        let task = call(actor, 1)
        guard await actor.fixture.reach("at g1") else { return }
        actor.fixture.open("g1")
        guard await actor.fixture.reach("act hold") else { return }
        await actor.send(.end)
        actor.fixture.open("act release")
        guard await actor.fixture.reach("acted 1") else { return }
        #expect(await actor.acts == [false])
        #expect(!actor.fixture.isOpen("act body f1"))
        #expect(await actor.staleActsRefused == 1)
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
    }

    @Test("#1181: a caller's cancel during an act's hold refuses the act; the result's seam answers the cancel")
    func aCancelDuringTheHoldRefusesTheAct() async throws {
        let actor = FlowProbeActor([heldAct()])
        let task = call(actor, 1, .cancelsCall)
        try #require(await actor.fixture.reach("at g1"))
        actor.fixture.open("g1")
        try #require(await actor.fixture.reach("act hold"))
        task.cancel()
        #expect(await answer(task) == "cancelled")
        #expect(await actor.pendingWork(.requests) == 1)
        actor.fixture.open("act release")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [false])
        #expect(!actor.fixture.isOpen("act body f1"))
        #expect(await actor.staleActsRefused == 1)
        try #require(await actor.fixture.reach("result #1"))
        let witness = await actor.takeSeamWitness()
        #expect(witness.passages.map { "\($0.entry) \($0.verdict)" } == ["result cancelled"])
        #expect(await actor.committed.isEmpty)
        await actor.send(.end)
    }

    // Debug only: the act runs from the core's debug-only deadline hook (see above).
    @Test("Should 2: an act between the deadline's close and its abandonment is refused: the core's record, not the table's")
    func actAfterTheCloseIsRefused() async throws {
        let actor = FlowProbeActor([joinFlow(deadline: .seconds(5), gate: false)])
        let task = call(actor, 7)
        guard await actor.fixture.reach("at g7") else { return }
        let seam = try #require(await actor.flows.inFlight.values.first)
        await actor.actWhenTheDeadlineCloses(seam)
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 1))")
        #expect(await actor.acts == [false], "a closed request's act ran")
        #expect(await actor.staleActsRefused == 1, "the refusal by the core's record wasn't counted")
        actor.fixture.open("g7")
        await actor.send(.end)
    }
    #endif

    // MARK: Should 2 of rev 0.3.5 (D27): the commit reads no clock

    @Test("D27: a step's commit reads no clock: a gate's and a request's deadlines come from part 1's sample")
    func commitReadsNoClock() async {
        let actor = FlowProbeActor([joinFlow(gateTimeout: .seconds(5)), joinFlow(deadline: .seconds(5), gate: false)])
        let first = call(actor, 1)
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let second = call(actor, 2, definition: 1)
        guard await actor.fixture.reach("at g2") else { return }
        #expect(await actor.flows.commitClockReads == 0, "a commit took the batch's first clock sample")
        actor.fixture.open("g2")
        #expect(await answer(second) == "success 2")
        await actor.send(.end)
        #expect(await answer(first) == "landShuttingDown")
    }
}

// The audit of the merged engine (2026-12-09, job 20): each case was red on main at 354f8fbe.
extension FlowEngineRuleTests {
    @Test("#1181: a caller cancelled before its flow begins reaches no link, and is answered by the cancel")
    func audit20CancelledBegin() async throws {
        let actor = FlowProbeActor([definition([insert])])
        let task = Task { try await actor.sendAndWait(.beginCancelled(7), cancellation: .ignoresCancel) }
        #expect(await answer(task) == "cancelled")
        #expect(await actor.committed.isEmpty)
        await actor.send(.end)
    }

    @Test("#1208: a trigger begun from a timer's step on a draining land reaches no link; it exits with onDrain")
    func aTriggerOnADrainingLandReachesNoLink() async throws {
        // The exit's body is the user's code for a refused trigger: it runs once, at link 0
        // (Review S4 on #1213).
        let drainAtLinkZero = Count()
        let e = ProbeExits()
        let trigger = FlowDefinition<FlowProbeMachine>(
            name: "trigger", links: [intake(scope: "trigger"), insert], acquires: ["reservation"],
            onDrain: { _, link in
                if link == 0 { drainAtLinkZero.bump() }
                return .done(42)
            },
            onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let actor = FlowProbeActor([trigger])
        await actor.send(.armTrigger)
        await actor.send(.drain)
        actor.clock.advance(to: 1)
        try #require(await actor.fixture.reach("triggered #1"))
        #expect(await actor.committed.isEmpty, "a link ran on a draining land")
        #expect(drainAtLinkZero.count == 1)
        // Nothing is left behind: no reservation, instance, scope, extra key or waiter.
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.latest.isEmpty)
        #expect(await actor.flows.records.isEmpty)
        #expect(await actor.turnStats.liveKeys == 1, "only the host timer's land key should be live")
        #expect(await actor.turnStats.pendingWaiters == 0)
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 drain"])
        #endif
        await actor.send(.end)
    }

    @Test("#1208: a caller's flow on a draining land is left to the host's intake check: by default the engine runs its link 0")
    func aCallersFlowOnADrainingLandIsTheHostsToRefuse() async throws {
        let actor = FlowProbeActor([definition([insert])])
        await actor.send(.drain)
        let task = call(actor, 7)
        #expect(await answer(task) == "success 7")
        #expect(await actor.committed == [7])
        await actor.send(.end)
    }

    @Test("#1208: a flow declared to run during a drain runs its links when begun on a draining land, as a trigger too")
    func aFlowThatRunsDuringADrainRunsItsLinks() async throws {
        let e = ProbeExits()
        let runs = FlowDefinition<FlowProbeMachine>(
            name: "leave", links: [insert], refusesDuringDrain: false, commitLink: 0,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let actor = FlowProbeActor([runs])
        await actor.send(.drain)
        await actor.send(.trigger(definition: 0, value: 7))
        #expect(await actor.committed == [7])
        #if DEBUG
        let exits = await actor.flows.exitLog
        #expect(!exits.contains("f1 drain"), "\(exits)")
        #endif
        await actor.send(.end)
    }

    /// A trigger flow whose one link is a request (gate `g<value>`), run during a drain.
    private func drainRequestFlow(passesDrainSeams: Bool) -> FlowDefinition<FlowProbeMachine> {
        let e = ProbeExits()
        return FlowDefinition<FlowProbeMachine>(
            name: "drain", links: [join()], refusesDuringDrain: false, passesDrainSeams: passesDrainSeams, commitLink: 0,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
    }

    @Test("F5-core: a flow that passes the drain's seams commits its link when its request result arrives during the drain; the begin-only form exits there with onDrain",
          arguments: [true, false])
    func aRequestResultDuringTheDrain(passesDrainSeams: Bool) async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([drainRequestFlow(passesDrainSeams: passesDrainSeams)], fixture: fixture)
        defer { fixture.open("g7") }
        await actor.send(.drain)
        await actor.send(.trigger(definition: 0, value: 7))
        try #require(await fixture.reach("at g7"))
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed == (passesDrainSeams ? [7] : []))
        #if DEBUG
        let exits = await actor.flows.exitLog
        #expect(exits.contains("f1 drain") == !passesDrainSeams, "\(exits)")
        #endif
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("#1208: a caller's flow that declares it refuses during a drain exits with onDrain before link 0, ahead of the caller's cancel")
    func aCallersFlowThatRefusesDuringADrainExitsBeforeLinkZero() async throws {
        let e = ProbeExits()
        let refuses = FlowDefinition<FlowProbeMachine>(
            name: "join", links: [insert], refusesDuringDrain: true, commitLink: 0,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let actor = FlowProbeActor([refuses])
        await actor.send(.drain)
        // Cancelled and draining: the drain is read first (§4.2's order).
        let task = Task { try await actor.sendAndWait(.beginCancelled(7), cancellation: .ignoresCancel) }
        // The drain's answer, not the cancel's: pins the order in every build.
        #expect(await answer(task) == "\(ProbeRefusal.landShuttingDown)")
        #expect(await actor.committed.isEmpty)
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 drain"])
        #endif
        await actor.send(.end)
    }

    @Test("#1207: a worker that returns no input after its refused act doesn't orphan the flow: the result seam's cancel answers, and nothing is left to retire")
    func aNilAfterARefusedActEndsTheFlow() async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "act", deadline: nil, runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, acts: true, returnsNil: .afterARefusedAct) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([link])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at work"))
        try #require(await cancelIgnoringCaller(of: 7, actor))
        actor.fixture.open("work")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [false])
        #expect(await answer(task) == "cancelled")
        #expect(await quiesces(actor), "the request stayed open after its worker returned nil")
        #expect(await actor.flows.records.isEmpty, "a request closed with no result orphaned its flow")
        #expect(await actor.flows.retiring.isEmpty, "the engine expects a late result from a worker that returned nil")
        await actor.send(.end)
    }

    @Test("#1207: a worker that returns no input for a live instance with no seam exit breaks its contract: the flow fails with noResult")
    func aNilWithNoSeamExitFailsTheFlow() async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: nil, runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, returnsNil: .always) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([link])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at work"))
        actor.fixture.open("work")
        #expect(await answer(task) == "\(FlowError.noResult(link: 0))")
        #expect(await actor.flows.records.isEmpty)
        #expect(await actor.flows.retiring.isEmpty)
        await actor.send(.end)
    }

    @Test("#1208: an ended land answers landClosed before an opted-in caller's begin reads the drain")
    func anEndedLandAnswersBeforeTheDrain() async {
        let e = ProbeExits()
        let refuses = FlowDefinition<FlowProbeMachine>(
            name: "caller", links: [insert], refusesDuringDrain: true,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let actor = FlowProbeActor([refuses])
        await actor.send(.drain)
        await actor.send(.end)
        let late = Task { try await actor.sendAndWait(.beginControl(definition: 0, value: 9), cancellation: .ignoresCancel) }
        #expect(await answer(late) == "\(FlowError.landClosed(at: FlowPlace(link: 0, phase: .running)))")
    }

    @Test("#1208: a begin's value or origin mismatch answers before an opted-in drain refusal", arguments: [true, false])
    func aMismatchAnswersBeforeTheDrain(wrongValue: Bool) async {
        let e = ProbeExits()
        let refuses = FlowDefinition<FlowProbeMachine>(
            name: "mismatch", links: [insert], call: wrongValue ? FlowTypeCheck(String.self) : FlowTypeCheck(Int.self),
            hasCaller: wrongValue, refusesDuringDrain: true,
            onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let actor = FlowProbeActor([refuses])
        await actor.send(.drain)
        let expected: FlowError = wrongValue ? .mismatch(link: 0, expected: "String", got: "Int") : .callerOfATrigger
        #expect(await answer(call(actor, 7)) == "\(expected)")
        await actor.send(.end)
    }

    @Test("#1182: a refused validate link doesn't take the scope from the instance that holds it")
    func audit20RefusedClaim() async throws {
        let refuse: FlowLink<FlowProbeMachine> = .validate("intake", supersedes: { _ in FlowScope("p") },
            acquires: nil, decision: FlowDecision(validate: { _, _ in .refuse(ProbeRefusal.refused(2)) },
                                                    apply: { _, value, _ in value }))
        let actor = FlowProbeActor([joinFlow(gate: false, scope: "p"), definition([refuse])])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("at g1"))
        _ = await answer(call(actor, 2, definition: 1))
        actor.fixture.open("g1")
        #expect(await answer(first) == "success 1")
        await actor.send(.end)
    }

    @Test("#1181: a worker's act after its caller's cancel doesn't run")
    func audit20CancelledWorkerAct() async throws {
        let actor = FlowProbeActor([joinFlow(gate: false, acts: true)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        try #require(await cancelIgnoringCaller(of: 7, actor))
        actor.fixture.open("g7")
        #expect(await answer(task) == "cancelled")
        #expect(!actor.fixture.isOpen("act body f1"))
        await actor.send(.end)
    }

    @Test("#1181: past the commit link the act doesn't read the cancel: it runs, and the flow completes")
    func actAfterTheCommitLinkIgnoresTheCancel() async throws {
        let actor = FlowProbeActor([definition([intake(), insert, join(acts: true)], commitLink: 1)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        try #require(await cancelIgnoringCaller(of: 7, actor))
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        #expect(actor.fixture.isOpen("act body f1"))
        #expect(await actor.staleActsRefused == 0)
        await actor.send(.end)
    }

    @Test("#1182: the claimed scope is read from the link's input, not from what its apply returns")
    func theClaimIsReadFromTheLinksInput() async throws {
        let scoped: FlowLink<FlowProbeMachine> = .validate("intake", supersedes: { FlowScope("p\(int($0))") },
            acquires: nil, decision: FlowDecision(validate: { _, value in .accept(value) },
                                                    apply: { _, value, _ in int(value) + 100 }))
        let actor = FlowProbeActor([definition([scoped, join()])])
        let task = call(actor, 1)
        try #require(await actor.fixture.reach("at g101"))
        let latest = await actor.flows.latest
        #expect(latest[FlowScope("p1")] != nil)
        #expect(latest[FlowScope("p101")] == nil)
        actor.fixture.open("g101")
        #expect(await answer(task) == "success 101")
        await actor.send(.end)
    }
}

// Review's round 0 on #1205 (Codex's probes, job 25).
extension FlowEngineRuleTests {
    @Test("#1181: a .cancelsCall call cancelled before it is sent steps with no waiter and reaches no link")
    func aPreCancelledCallReachesNoLink() async {
        let actor = FlowProbeActor([definition([insert])])
        let task = Task {
            await actor.fixture.wait("enter")
            return try await actor.sendAndWait(.beginControl(definition: 0, value: 7), cancellation: .cancelsCall)
        }
        task.cancel()
        actor.fixture.open("enter")
        #expect(await answer(task) == "cancelled")
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f1 cancelled"])
        #endif
        #expect(await actor.committed.isEmpty)
        await actor.send(.end)
    }

    @Test("D48: a failed land's act is refused without reading the host's caller flag")
    func aFailedLandsActReadsNoCallerFlag() async throws {
        let actor = FlowProbeActor([joinFlow(gate: false, acts: true)])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        actor.board.fail("fail stop")
        await actor.send(.check)
        try #require(await actor.flows.landFailure == "fail stop")
        let readsBeforeAct = actor.board.callerFlagReads
        actor.fixture.open("g7")
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [false])
        #expect(await actor.staleActsRefused == 1)
        #expect(actor.board.callerFlagReads == readsBeforeAct)
        try #require(await actor.fixture.reach("result #1"))
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("fail stop", at: FlowPlace(link: 1, phase: .running)))")
    }

    @Test("#1205: on a flow host with no barrier key, a cancel before its hop is read at the begin")
    func noBarrierHostReadsTheCancelAtBegin() async {
        let actor = NoBarrierFlowActor()
        let task = Task { try await actor.sendAndWait(.synchronousBegin, cancellation: .cancelsCall) }
        #expect(await answer(task) == "cancelled")
        #expect(await actor.effects == 0)
        await actor.send(.end)
    }

    @Test("#1205: on a flow host with no barrier key, a cancel before its hop refuses the act")
    func noBarrierHostReadsTheCancelAtTheAct() async throws {
        let actor = NoBarrierFlowActor()
        let task = Task { try await actor.sendAndWait(.asynchronousBegin, cancellation: .cancelsCall) }
        try #require(await actor.fixture.reach("no-barrier request"))
        #expect(await actor.cancelAndAttemptAct(task) == false)
        #expect(await actor.refusals == 1)
        #expect(!actor.fixture.isOpen("no-barrier act body"))
        #expect(await answer(task) == "cancelled")
        actor.fixture.open("no-barrier result")
        await actor.send(.end)
    }
}

// #1200 (the audit of 2026-12-09, job 20, finding 4): a caller's wake ends every instance on
// its key whose caller cancelled, not only its own.
extension FlowEngineRuleTests {
    @Test("#1200: a caller's wake ends every flagged instance on its key and re-files none of them")
    func aWakeEndsEveryFlaggedInstanceOnItsKey() async throws {
        let actor = FlowProbeActor([joinFlow()])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let second = call(actor, 2)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let a = try #require(await caller(of: 1, actor))
        let b = try #require(await caller(of: 2, actor))
        actor.board.cancel(a)
        actor.board.cancel(b)
        await actor.send(.wake(a))
        #expect(await actor.barrierWaiters == 0)
        #expect(await answer(first) == "cancelled")
        #expect(await answer(second) == "cancelled")
        #expect(await actor.flows.records.isEmpty)
        await actor.send(.end)
    }

    @Test("#1200: an unflagged instance on the woken key waits again and completes on its release")
    func anUnflaggedInstanceOnTheKeyWaitsAgain() async throws {
        let actor = FlowProbeActor([joinFlow()])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let second = call(actor, 2)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let a = try #require(await caller(of: 1, actor))
        actor.board.cancel(a)
        await actor.send(.wake(a))
        #expect(await answer(first) == "cancelled")
        #expect(await actor.barrierWaiters == 1)
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g2"))
        actor.fixture.open("g2")
        #expect(await answer(second) == "success 2")
        await actor.send(.end)
    }
}

/// Runs a test's body once, from inside an exit's body (#1213's wake cases).
private final class OneShotHook: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?

    func install(_ body: @escaping @Sendable () -> Void) {
        lock.withLock { self.body = body }
    }

    func runOnce() {
        let callback = lock.withLock {
            defer { body = nil }
            return body
        }
        callback?()
    }
}

// Review r1 on #1213, from Codex's probes (r1213r1).
extension FlowEngineRuleTests {
    // Debug builds only: it waits at the act's hold ("act hold"), which a release build has no hook for.
    #if DEBUG
    @Test("#1213: a late nil retires the flow's closed request, after a deadline or the end", arguments: [true, false])
    func aLateNilRetiresTheClosedRequest(deadline: Bool) async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "act", deadline: .seconds(5), runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, acts: true, holdsAct: true,
                                               returnsNil: .afterARefusedAct) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let fixture = Fixture()
        let actor = FlowProbeActor([definition([intake(scope: "p"), link])], fixture: fixture, holdReturn: { _ in
            fixture.open("before worker return")
            await fixture.wait("worker may return")
        })
        defer {
            fixture.open("work")
            fixture.open("act release")
            fixture.open("worker may return")
        }
        let task = call(actor, 7)
        try #require(await fixture.reach("at work"))
        fixture.open("work")
        try #require(await fixture.reach("act hold"))
        if deadline {
            actor.clock.advance(to: 5)
            try #require(await fixture.reach("abandoned deadline #1"))
        } else {
            await actor.send(.end)
        }
        #expect(outcome(await task.result) == (deadline
                ? "\(FlowError.deadline(link: 1))" : "\(ProbeRefusal.landShuttingDown)"))
        #expect(await actor.flows.retiring.count == 1, "control: the closed request awaits its worker")
        fixture.open("act release")
        try #require(await fixture.reach("before worker return"))
        #expect(await actor.acts == [false])
        fixture.open("worker may return")
        try #require(await fixture.reach("abandoned noResult #1"))
        let flows = await actor.flows
        #expect(flows.retiring.isEmpty, "the worker returned nil but its flow's request still waits for a result")
        #expect(FlowHarness.violations(after: await actor.model, unreleased: 0) == [])
        #expect(flows.records.isEmpty && flows.inFlight.isEmpty && flows.latest.isEmpty)
        #expect(flows.endedTwice == 0)
        #expect(await actor.reservations == 0)
        #expect(await actor.turnStats.openRequests == 0)
        #expect(await actor.barrierWaiters == 0)
        await actor.send(.end)
    }
    #endif

    @Test("#1213: a nil after an accepted act takes the result seam's checks and leaves nothing behind", arguments: [false, true])
    func aNilAfterAnAcceptedAct(draining: Bool) async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "act", deadline: .seconds(5), runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, acts: true, returnsNil: .afterAct) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let fixture = Fixture()
        let actor = FlowProbeActor([definition([intake(scope: "p"), link])], fixture: fixture, holdReturn: { _ in
            fixture.open("before worker return")
            await fixture.wait("worker may return")
        })
        defer {
            fixture.open("work")
            fixture.open("worker may return")
        }
        let task = call(actor, 7)
        try #require(await fixture.reach("at work"))
        fixture.open("work")
        try #require(await fixture.reach("before worker return"))
        #expect(await actor.acts == [true])
        #expect(fixture.isOpen("act body f1"))
        if draining { await actor.send(.drain) }
        fixture.open("worker may return")
        try #require(await fixture.reach("abandoned noResult #1"))
        let expected = draining ? "\(ProbeRefusal.landShuttingDown)" : "\(FlowError.noResult(link: 1))"
        let stats = await actor.turnStats
        #expect(stats.pendingWaiters == 0)
        if stats.pendingWaiters == 0 { #expect(outcome(await task.result) == expected) }
        #expect(stats.openRequests == 0 && stats.liveKeys == 0 && stats.heldKeys == 0)
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.latest.isEmpty)
        await actor.send(.end)
    }

    @Test("#1213: a cancel made during the woken caller's exit: a core flag's refused re-filing answers the drain; a host flag is the next wake's", arguments: [true, false])
    func aCancelDuringTheWokenExit(coreFlag: Bool) async throws {
        let hook = OneShotHook()
        let board = ProbeBoard()
        let e = ProbeExits()
        let woken = FlowDefinition<FlowProbeMachine>(
            name: "woken", links: [intake(), takeover(timeout: .seconds(5))],
            onDrain: { _, _ in
                hook.runOnce()
                return .done(101)
            },
            onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
        let actor = FlowProbeActor([woken, joinFlow(gateTimeout: .seconds(10))], board: board)
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let peer = call(actor, 2, definition: 1, coreFlag ? .cancelsCall : .ignoresCancel)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let a = try #require(await caller(of: 1, actor))
        let b = try #require(await caller(of: 2, actor))
        // The peer's cancel is made from the woken caller's exit body, after the wake picked
        // its flagged peers (the cutoff, D57).
        hook.install {
            if coreFlag { peer.cancel() } else { board.cancel(b) }
        }
        await actor.send(.drain)
        board.cancel(a)
        await actor.send(.wake(a))
        #expect(outcome(await first.result) == "success 101")
        if coreFlag {
            // The core refuses the re-filing; the resume's seam checks answer the drain.
            #expect(await actor.barrierWaiters == 0)
            #if DEBUG
            #expect(await actor.flows.exitLog == ["f1 drain", "f2 drain"])
            #endif
        } else {
            // The host's flag came after the pick: the peer waits again, for its own wake.
            #expect(await actor.barrierWaiters == 1)
            #if DEBUG
            #expect(await actor.flows.exitLog == ["f1 drain"])
            #endif
            await actor.send(.wake(b))
        }
        #expect(await answer(peer) == "\(ProbeRefusal.landShuttingDown)")
        #expect(await actor.flows.endedTwice == 0)
        await actor.send(.end)
    }

    // Debug builds only: it turns a rule off, which a release build's table refuses.
    #if DEBUG
    @Test("#1213: a wake ends each flagged peer through its own seam (a superseded one answers superseded); the unflagged keep their deadlines")
    func aWakeOnAMixedSharedKey() async throws {
        // The supersede walk off: this case pins check 3 at a later seam, the backstop the
        // build keeps; with the walk on, the claim ends the older instance first (Q-5b-2 = A).
        let actor = FlowProbeActor([joinFlow(gateTimeout: .seconds(5), scope: "p"),
                                    joinFlow(gateTimeout: .seconds(5))], rules: FlowProbeActor.rulesFromEnvironment.subtracting(.supersedeWalk))
        let stale = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        actor.clock.advance(to: 1)
        let early = call(actor, 2)
        try #require(await actor.fixture.reach("barrier wait #2"))
        actor.clock.advance(to: 2)
        let current = call(actor, 3)
        try #require(await actor.fixture.reach("barrier wait #3"))
        actor.clock.advance(to: 3)
        let late = call(actor, 4, definition: 1)
        try #require(await actor.fixture.reach("barrier wait #4"))
        let a = try #require(await caller(of: 1, actor))
        let c = try #require(await caller(of: 3, actor))
        actor.board.cancel(a)
        actor.board.cancel(c)
        actor.clock.advance(to: 4)
        await actor.send(.wake(c))
        #expect(await actor.barrierWaiters == 2)
        #if DEBUG
        #expect(await actor.flows.exitLog == ["f3 cancelled", "f1 superseded"])
        #expect(Array(await actor.flows.waitLimits.suffix(2)) == ["f2 until 6s", "f4 until 8s"])
        #endif
        #expect(await answer(current) == "cancelled")
        #expect(await answer(stale) == "\(ProbeRefusal.superseded)")
        await actor.send(.wake(a))
        #expect(await actor.flows.endedTwice == 0)
        actor.clock.advance(to: 6)
        #expect(await answer(early) == "\(ProbeRefusal.superseded)")
        actor.clock.advance(to: 8)
        #expect(await answer(late) == "\(FlowError.deadline(link: 1))")
        await actor.send(.end)
    }
    #endif

    // Debug builds only: it waits at the act's hold ("act hold"), which a release build has no hook for.
    #if DEBUG
    @Test("#1213: a nil after a refused act takes its order: a handler's noResult first, a superseded scope, a recorded failure", arguments: ["handler", "superseded", "failed"])
    func aNilAfterTheOtherRefusals(reason: String) async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "act", deadline: .seconds(5), runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, acts: true, holdsAct: true,
                                               returnsNil: .afterARefusedAct) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let flow = definition([intake(scope: "p"), link], kind: reason == "handler" ? .handler : .flow)
        // The supersede walk off for the "superseded" arm: it pins the act's fence read.
        let actor = FlowProbeActor([flow, definition([intake(scope: "p"), insert])], rules: FlowProbeActor.rulesFromEnvironment.subtracting(.supersedeWalk))
        defer {
            actor.fixture.open("work")
            actor.fixture.open("act release")
        }
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at work"))
        actor.fixture.open("work")
        try #require(await actor.fixture.reach("act hold"))
        switch reason {
        case "handler":
            try #require(await cancelIgnoringCaller(of: 7, actor))
        case "superseded":
            let newer = call(actor, 8, definition: 1)
            #expect(await answer(newer) == "success 8")
        default:
            actor.board.fail("failed before act")
            await actor.send(.check)
        }
        #expect(await actor.turnStats.openRequests == 1, "control: the competing event didn't close the request")
        actor.fixture.open("act release")
        try #require(await actor.fixture.reach("abandoned noResult #1"))
        #expect(await actor.acts == [false])
        #expect(await actor.turnStats.openRequests == 0)
        #expect(await actor.flows.inFlight.isEmpty)
        #expect(await actor.flows.retiring.isEmpty)
        if reason == "failed" {
            let records = await actor.flows.records
            #expect(records.values.first?.awaitingEnd == true)
            #expect(records.count == 1)
            #expect(await actor.turnStats.pendingWaiters == 1)
            #expect(await actor.reservations == 1)
            await actor.send(.end)
            #expect(outcome(await task.result) == "\(FlowError.landFailed("failed before act", at: FlowPlace(link: 1, phase: .running)))")
        } else {
            let expected = reason == "handler" ? "\(FlowError.noResult(link: 1))" : "\(ProbeRefusal.superseded)"
            #expect(await answer(task) == expected)
        }
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.latest.isEmpty)
        #expect(await actor.reservations == 0)
        #expect(await actor.turnStats.liveKeys == 0)
        await actor.send(.end)
    }
    #endif
}

// Review r2 on #1213, from Codex's probes (r1213r2).
extension FlowEngineRuleTests {
    @Test("#1213: a host's own closed request's late nil is no entry and no second abandonment, and a replay reads the same takes")
    func aHostsOwnLateNilIsInvisible() async throws {
        // The live and replay halves run the same steps with the nil and X swapped. Only the
        // live half posts mail; X must take it in both.
        let live = FlowProbeActor([])
        await live.recordMail()
        try await runHostLateNil(live, replaying: false)
        let tape = await live.recordedMail
        try #require(tape.count == 1)
        let replay = FlowProbeActor([])
        await replay.replay(tape)
        try await runHostLateNil(replay, replaying: true)
        await replay.finishReplay()
        #expect(await replay.replayDivergences.isEmpty)
    }

    private func runHostLateNil(_ actor: FlowProbeActor, replaying: Bool) async throws {
        let fixture = actor.fixture
        defer {
            fixture.open("host work")
            fixture.open("untracked work")
        }
        await actor.send(.hostStep { _, turn in
            turn.start(.land)
            turn.request(.hostNil("host work"), for: .land)
            turn.run(.hostNil("untracked work"))
        })
        try #require(await fixture.reach("at host work"))
        try #require(await fixture.reach("at untracked work"))
        await actor.send(.hostStep { _, turn in turn.end(.land) })
        try #require(await fixture.reach("abandoned keyEnded #1"))
        let before = await actor.model.abandonments
        #expect(before == ["RequestID(raw: 1): keyEnded host"])
        #expect(await actor.waitForQuiescence(.requests))
        #expect(await actor.pendingWork(.effects) == 1)
        if !replaying {
            fixture.open("host work")
            try #require(await fixture.reach("nil returned"))
        }
        await actor.send(.hostStep { model, turn in
            if !replaying { _ = actor.post(.drain) }
            model.log.append("X took \(turn.takeMail().count)")
        })
        if replaying {
            fixture.open("host work")
            try #require(await fixture.reach("nil returned"))
        }
        #expect(await actor.model.abandonments == before, "a closed host request was abandoned twice")
        #expect(await actor.log == ["X took 1"])
        #expect(await actor.pendingWork(.requests) == 0)
        #expect(await actor.pendingWork(.effects) == 1)
        fixture.open("untracked work")
        #expect(await actor.waitForQuiescence(.effects))
        await actor.send(.end)
    }

    // Debug builds only: it waits at the act's hold ("act hold"), which a release build has no hook for.
    #if DEBUG
    @Test("#1213: a host's own open request's nil comes to the host once, and leaves the flow's retiring request alone")
    func aHostsOwnOpenNilLeavesTheFlowsRetiring() async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: .seconds(5), runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "flow work", value: 7, acts: true, holdsAct: true) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let host = FlowProbeActor([definition([intake(), link])])
        let f = host.fixture
        defer {
            f.open("flow work")
            f.open("act release")
            f.open("host open")
        }
        await host.send(.trigger(definition: 0, value: 7))
        f.open("flow work")
        try #require(await f.reach("act hold"))
        host.clock.advance(to: 5)
        try #require(await f.reach("abandoned deadline #1"))
        let retiring = await host.flows.retiring
        #expect(retiring.count == 1)
        await host.send(.hostStep { _, turn in
            turn.start(.land)
            turn.request(.hostNil("host open"), for: .land)
        })
        try #require(await f.reach("at host open"))
        f.open("host open")
        try #require(await f.reach("abandoned noResult #1"))
        #expect(await host.model.abandonments == ["RequestID(raw: 1): deadline flow", "RequestID(raw: 2): noResult host"])
        #expect(await host.flows.inFlight.isEmpty)
        #expect(await host.flows.retiring == retiring)
        f.open("act release")
        try #require(await f.reach("late #1"))
        #expect(await host.flows.isEmpty)
        await host.send(.end)
    }
    #endif

    // Debug builds only: it waits for the "resume with cancel flag" event, which only a debug build opens.
    #if DEBUG
    @Test("#1213: a cancel before its hop at a fresh gate keeps the cancel's answer, draining or not", arguments: [false, true])
    func aFreshGatesRefusalKeepsTheCancel(draining: Bool) async throws {
        let cancel = OneShotHook()
        let gate: FlowLink<FlowProbeMachine> = .gate("first wait", maxRuns: 1) { _, _, _ in
            cancel.runOnce()
            return .wait("leave", timeout: nil)
        }
        let actor = FlowProbeActor([definition([intake(), gate])])
        let fixture = actor.fixture
        if draining { await actor.send(.drain) }
        let caller = Task {
            await fixture.wait("send call")
            return try await actor.sendAndWait(.begin(definition: 0, value: 7), cancellation: .cancelsCall)
        }
        cancel.install { caller.cancel() }
        fixture.open("send call")
        try #require(await fixture.reach("resume with cancel flag #1"))
        #expect(await answer(caller) == "cancelled")
        #expect(await actor.barrierWaiters == 0)
        #expect(await actor.flows.isEmpty)
        try #require(await fixture.reach("stale cancellation #1"))
        #expect(await actor.cancellationFlags == 0)
        await actor.send(.end)
    }
    #endif

    @Test("#1213: a refused registration's resume after a recorded failure reads no host predicate (D48)")
    func aRefusedResumeAfterARecordedFailure() async throws {
        let cancel = OneShotHook()
        let gate: FlowLink<FlowProbeMachine> = .gate("first wait", maxRuns: 1) { _, _, _ in
            cancel.runOnce()
            return .wait("leave", timeout: nil)
        }
        let actor = FlowProbeActor([definition([intake(), gate])])
        let fixture = actor.fixture
        defer { fixture.open("resume hold") }
        let caller = Task {
            await fixture.wait("send call")
            return try await actor.sendAndWait(.hostStep { model, turn in
                model.flowBegin(0, caller: turn.input, value: 7, &turn)
                turn.start(.land)
                turn.request(.block("resume hold"), for: .land,
                             holding: .untilRequestCloses(.flow(FlowInstanceID(raw: 1)), deadline: .seconds(10)))
            }, cancellation: .cancelsCall)
        }
        cancel.install { caller.cancel() }
        fixture.open("send call")
        try #require(await fixture.reach("at resume hold"))
        try #require(await actor.flows.records.values.first?.waitFailed != nil)
        #expect(await actor.barrierWaiters == 0)
        #expect(await answer(caller) == "cancelled", "the caller's hop withdraws it while the resume is held")
        actor.board.fail("review failure")
        await actor.send(.check)
        #expect(await actor.flows.landFailure == "review failure")
        fixture.open("resume hold")
        try #require(await fixture.reach("resumed #1"))
        let counts = actor.board.meter.snapshot
        #expect(counts.drains == 0)
        #expect(counts.flags == 0)
        #expect(counts.definitions == 0)
        #expect(await actor.flows.records.values.first?.awaitingEnd == true)
        #expect(await actor.reservations == 1)
        await actor.send(.end)
        #expect(await actor.reservations == 0)
    }

    @Test("#1213: a fresh no-waiter refusal after a post-commit cancel still runs onCancelled's cleanup")
    func aFreshNoWaiterRefusalKeepsTheCancelCleanup() async throws {
        let drains = Count()
        let cancels = Count()
        let flow = FlowDefinition<FlowProbeMachine>(
            name: "post-commit wait", links: [
                intake(), .after("pause", delay: .seconds(5)),
                .apply("enter drain") { model, value in model.draining = true; return value },
                takeover()
            ], commitLink: 0,
            onDrain: { _, _ in drains.bump(); return .done(0) },
            onSuperseded: ProbeExits().onSuperseded,
            onCancelled: { _, _ in cancels.bump(); return .failed(CancellationError()) },
            onFailure: ProbeExits().onFailure)
        let actor = FlowProbeActor([flow])
        let caller = call(actor, 7, .cancelsCall)
        try #require(await actor.fixture.reach("sleeping deadline 5 #1"))
        caller.cancel()
        #expect(await answer(caller) == "cancelled")
        actor.clock.advance(to: 5)
        try #require(await actor.fixture.reach("resumed #1"))
        #expect(cancels.count == 1)
        #expect(drains.count == 0)
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("#1213: a nil and a close in one race: a held deadline loses to the nil; a queued deadline or the end's mail wins",
          arguments: ["nil first", "deadline first", "end mail first"])
    func aNilAndACloseRace(winner: String) async throws {
        let f = Fixture()
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: .seconds(5), runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, acts: true, returnsNil: .afterAct) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([intake(), link])], fixture: f, holdReturn: { _ in
            f.open("worker held")
            await f.wait("return nil")
        })
        defer {
            f.open("work")
            f.open("return nil")
            f.open("return deadline 5")
            f.open("mail wake")
        }
        if winner == "nil first" { actor.clock.holdEveryReturn() }
        let caller = call(actor, 7)
        try #require(await f.reach("at work"))
        f.open("work")
        try #require(await f.reach("worker held"))
        let expected: String
        switch winner {
        case "nil first":
            actor.clock.advance(to: 5)
            try #require(await f.reach("woke deadline 5"))
            f.open("return nil")
            try #require(await f.reach("abandoned noResult #1"))
            f.open("return deadline 5")
            try #require(await f.reach("stale deadline #1"))
            expected = "\(FlowError.noResult(link: 1))"
        case "deadline first":
            // The nil returns with `.deadline` queued but not yet stepped.
            #if DEBUG
            await actor.onDeadlineClosed { _ in f.open("return nil") }
            actor.clock.advance(to: 5)
            #else
            actor.clock.advance(to: 5)
            try #require(await f.reach("abandoned deadline #1"))
            f.open("return nil")
            #endif
            try #require(await f.reach("abandoned noResult #1"))
            expected = "\(FlowError.deadline(link: 1))"
        default:
            let post = Task {
                await actor.postForTesting(.end, afterAppend: {
                    f.open("end mail appended")
                    await f.wait("mail wake")
                })
            }
            try #require(await f.reach("end mail appended"))
            f.open("return nil")
            try #require(await f.reach("abandoned noResult #1"))
            f.open("mail wake")
            #expect(await post.value)
            expected = "\(ProbeRefusal.landShuttingDown)"
        }
        #expect(await answer(caller) == expected)
        let events = await actor.model.abandonments
        let nilEvent = "RequestID(raw: 1): noResult flow"
        switch winner {
        case "nil first": #expect(events == [nilEvent])
        case "deadline first": #expect(events == ["RequestID(raw: 1): deadline flow", nilEvent])
        default:
            // The end's walk retired the request before `.keyEnded` reached the host.
            #expect(events == ["RequestID(raw: 1): keyEnded host", nilEvent])
        }
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.endedTwice == 0)
        #expect(await actor.pendingWork(.requests) == 0)
        await actor.send(.end)
    }

    @Test("#1213: a nil after a recorded failure consumes its open request and reads no host predicate (D48)")
    func aNilAfterARecordedFailureReadsNoHost() async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: nil, runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "work", value: 7, returnsNil: .always) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([intake(), link])])
        defer { actor.fixture.open("work") }
        let caller = call(actor, 7)
        try #require(await actor.fixture.reach("at work"))
        actor.board.fail("review failure")
        await actor.send(.check)
        #expect(await actor.flows.landFailure == "review failure")
        actor.fixture.open("work")
        try #require(await actor.fixture.reach("abandoned noResult #1"))
        let counts = actor.board.meter.snapshot
        #expect(counts.drains == 0)
        #expect(counts.flags == 0)
        #expect(counts.definitions == 0)
        #expect(await actor.flows.records.values.first?.awaitingEnd == true)
        await actor.send(.end)
        #expect(await answer(caller) == "\(FlowError.landFailed("review failure", at: FlowPlace(link: 1, phase: .running)))")
    }

    // Debug builds only: it waits for the "resume with cancel flag" event, which only a debug build opens.
    #if DEBUG
    @Test("#1213: a cancel before its hop during a wake's re-filing keeps the peer's superseded answer")
    func aRefilingRefusalChecksSuperseded() async throws {
        let cancel = OneShotHook()
        let exits = ProbeExits()
        let woken = FlowDefinition<FlowProbeMachine>(
            name: "woken", links: [intake(), takeover(timeout: .seconds(5))],
            onDrain: exits.onDrain, onSuperseded: exits.onSuperseded,
            onCancelled: { _, _ in cancel.runOnce(); return .done(101) },
            onFailure: exits.onFailure)
        // The supersede walk off: the peer's superseded answer comes from its re-filing's seam.
        let actor = FlowProbeActor([woken, joinFlow(gateTimeout: .seconds(10), scope: "p"),
                                    definition([intake(scope: "p"), insert])], rules: FlowProbeActor.rulesFromEnvironment.subtracting(.supersedeWalk))
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let peer = call(actor, 2, definition: 1, .cancelsCall)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let a = try #require(await caller(of: 1, actor))
        let newer = call(actor, 3, definition: 2)
        #expect(await answer(newer) == "success 3")
        cancel.install { peer.cancel() }
        actor.board.cancel(a)
        await actor.send(.wake(a))
        try #require(await actor.fixture.reach("resume with cancel flag #1"))
        #expect(await answer(first) == "success 101")
        #expect(await answer(peer) == "\(ProbeRefusal.superseded)")
        #expect(actor.board.meter.snapshot.flags == 0, "a refusal doesn't read the host flag again")
        #expect(await actor.barrierWaiters == 0)
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }
    #endif
}

// Review r3 on #1213, from Codex's probes (r1213r3).
extension FlowEngineRuleTests {
    @Test("#1213: the end retires a request staged in the same step, before its worker launches; either return empties the core's mirror",
          arguments: [false, true], [false, true])
    func theEndRetiresAStagedRequest(failingEnd: Bool, returnsNil: Bool) async throws {
        let f = Fixture()
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: nil, runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "staged work", value: 7, acts: true,
                                            returnsNil: returnsNil ? .afterAct : .never) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([intake(), link])], fixture: f, holdReturn: { _ in
            f.open("staged worker can return")
            await f.wait("release staged worker")
        })
        defer { f.open("staged work"); f.open("release staged worker") }
        let id = RequestID(raw: 1)
        await actor.send(.hostStep { model, turn in
            model.flowBegin(0, caller: nil, value: 7, &turn)
            #expect(turn.core.rt.effects.map(\.request) == [id])
            #expect(turn.core.workers.isEmpty)
            if failingEnd { turn.behavior.board.fail("end failed") }
            model.flowEndAll(&turn)
            #expect(turn.core.rt.flowRetiring == [id])
            #expect(turn.core.workers.isEmpty)
        })
        try #require(await f.reach("staged worker can return"))
        #expect(await actor.acts == [false])
        #expect(await actor.flowRetiring == [id])
        #expect(await actor.flows.landFailure == (failingEnd ? "end failed" : nil))
        f.open("release staged worker")
        try #require(await f.reach(returnsNil ? "nil returned" : "late #1"))
        #expect(await actor.flowRetiring.isEmpty)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.model.abandonments == (returnsNil
            ? ["RequestID(raw: 1): keyEnded host", "RequestID(raw: 1): noResult flow"]
            : ["RequestID(raw: 1): keyEnded host"]))
    }

    @Test("#1213: a replay rebuilds the core's mirror when the end's mail wins over a flow's nil")
    func aReplayRebuildsTheMirror() async throws {
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: nil, runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "replay work", value: 7, returnsNil: .always) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let definitions = [definition([intake(), link])]
        let live = FlowProbeActor(definitions)
        await live.recordMail()
        try await runMirrorReplay(live, replaying: false)
        let tape = await live.recordedMail
        try #require(tape.count == 1)
        let replay = FlowProbeActor(definitions)
        await replay.replay(tape)
        try await runMirrorReplay(replay, replaying: true)
        await replay.finishReplay()
        #expect(await replay.replayDivergences.isEmpty)
    }

    private func runMirrorReplay(_ actor: FlowProbeActor, replaying: Bool) async throws {
        let f = actor.fixture
        defer { f.open("replay work"); f.open("release mail wake") }
        await actor.send(.trigger(definition: 0, value: 7))
        try #require(await f.reach("at replay work"))
        // On replay the nil is again the entry that takes the staged end.
        let post = replaying ? nil : Task {
            await actor.postForTesting(.end, afterAppend: {
                f.open("replay end appended")
                await f.wait("release mail wake")
            })
        }
        if post != nil { try #require(await f.reach("replay end appended")) }
        f.open("replay work")
        try #require(await f.reach("nil returned"))
        #expect(await actor.model.abandonments == ["RequestID(raw: 1): keyEnded host", "RequestID(raw: 1): noResult flow"])
        #expect(await actor.flowRetiring.isEmpty)
        #expect(await actor.flows.isEmpty)
        f.open("release mail wake")
        if let post { #expect(await post.value) }
    }

    @Test("#1213: an open nil whose completion's entry boundary takes the end's mail leaves no entry in the core's mirror",
          arguments: [false, true])
    func anOpenNilThenTheEndsMail(failingEnd: Bool) async throws {
        let f = Fixture()
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "work", deadline: nil, runsIn: .completion,
            prepare: { _, _ in ProbeRequest(gate: "boundary work", value: 7, acts: true, returnsNil: .afterAct) },
            run: probeRun, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        let actor = FlowProbeActor([definition([intake(), link])], fixture: f, holdReturn: { _ in
            f.open("at nil completion")
            await f.wait("release nil completion")
        })
        defer { f.open("boundary work"); f.open("release nil completion") }
        await actor.send(.trigger(definition: 0, value: 7))
        f.open("boundary work")
        try #require(await f.reach("at nil completion"))
        #expect(await actor.acts == [true])
        #expect(await actor.turnStats.openRequests == 1)
        await actor.postEndAtNextBoundary(failing: failingEnd)
        f.open("release nil completion")
        try #require(await f.reach("abandoned noResult #1"))
        #expect(await actor.model.abandonments == ["RequestID(raw: 1): noResult flow"])
        #expect(await actor.flows.landFailure == (failingEnd ? "end failed" : nil))
        #expect(await actor.flows.retiring.isEmpty)
        #expect(await actor.flowRetiring.isEmpty, "the end's walk retired the request after its nil, and the core kept it")
    }

    @Test("#1213: a wake's refused re-filing reads the drain and the definitions, not the caller's flag; after a recorded failure none (D48)",
          arguments: [false, true])
    func aRefusedRefilingsReads(failed: Bool) async throws {
        let cancel = OneShotHook()
        let exits = ProbeExits()
        let woken = FlowDefinition<FlowProbeMachine>(
            name: "woken", links: [intake(), takeover(timeout: .seconds(5))],
            onDrain: exits.onDrain, onSuperseded: exits.onSuperseded,
            onCancelled: { _, _ in cancel.runOnce(); return .done(101) },
            onFailure: exits.onFailure)
        let actor = FlowProbeActor([woken, joinFlow(gateTimeout: .seconds(10))])
        let f = actor.fixture
        defer { f.open("hold refile resume") }
        let first = call(actor, 1)
        try #require(await f.reach("barrier wait #1"))
        let peer = call(actor, 2, definition: 1, .cancelsCall)
        try #require(await f.reach("barrier wait #2"))
        let a = try #require(await caller(of: 1, actor))
        let peerID = try #require(await instance(of: 2, actor)?.0)
        cancel.install { peer.cancel() }
        actor.board.cancel(a)
        await actor.send(.hostStep { model, turn in
            if failed {
                turn.start(.land)
                turn.request(.block("hold refile resume"), for: .land,
                             holding: .untilRequestCloses(.flow(peerID), deadline: .seconds(100)))
            }
            model.flowCallerWake(a, &turn)
        })
        #expect(await answer(first) == "success 101")
        if failed {
            try #require(await f.reach("at hold refile resume"))
            #expect(await actor.flows.records[peerID]?.waitFailed == .refusedAtRefiling)
            #expect(await answer(peer) == "cancelled")
            actor.board.fail("before refile resume")
            await actor.send(.check)
            f.open("hold refile resume")
        }
        try #require(await f.reach("resumed #1"))
        #expect(await answer(peer) == "cancelled")
        let counts = actor.board.meter.snapshot
        #expect(counts.drains == (failed ? 0 : 1))
        #expect(counts.flags == 0)
        #expect(counts.definitions == (failed ? 0 : 1))
        if failed { #expect(await actor.flows.records[peerID]?.awaitingEnd == true) }
        await actor.send(.end)
        #expect(await actor.flows.isEmpty)
    }
}

// MARK: 5d-pre item 4: requests as closures, run through a FlowWorker

extension FlowEngineRuleTests {
    /// A join link whose `run` keeps its worker, then works as the probe's.
    private func keepingJoin(_ kept: ProbeKeptWorker) -> FlowLink<FlowProbeMachine> {
        .prepare("join", deadline: nil, runsIn: .completion,
                 prepare: { _, value in ProbeRequest(gate: "g\(value)", value: int(value)) },
                 run: { ask, worker in
                     kept.keep(worker)
                     return try await probeRun(ask, worker)
                 },
                 decision: FlowDecision(validate: { _, value in .accept(value) },
                                        apply: { model, value, _ in model.committed.append(int(value)); return value }))
    }

    @Test("5d-pre item 4: a worker kept past its closed request is refused its act, and the body doesn't run")
    func aKeptWorkerActsAfterTheClose() async throws {
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([definition([keepingJoin(kept)])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        let worker = try #require(kept.worker)
        let fixture = actor.fixture
        #expect(await worker.interimAct { fixture.open("kept body") } == false)
        #expect(!fixture.isOpen("kept body"), "a closed request's kept worker acted")
        #expect(await actor.staleActsRefused == 1)
        await actor.send(.end)
    }

    @Test("5d-pre item 4: a worker kept by a superseded instance is refused its act while its request is still in flight")
    func aKeptWorkerActsAfterASupersede() async throws {
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([definition([intake(scope: "p1"), keepingJoin(kept)])])
        let older = call(actor, 1)
        try #require(await actor.fixture.reach("at g1"))
        let newer = call(actor, 2)
        try #require(await actor.fixture.reach("at g2"))
        let worker = try #require(kept.worker)
        let fixture = actor.fixture
        #expect(await worker.interimAct { fixture.open("kept body") } == false)
        #expect(!fixture.isOpen("kept body"), "a superseded instance's kept worker acted")
        #expect(await actor.staleActsRefused == 1)
        actor.fixture.open("g1")
        #expect(await answer(older) == "superseded")
        actor.fixture.open("g2")
        #expect(await answer(newer) == "success 2")
        await actor.send(.end)
    }

    @Test("B2's act with a value: a current act gets the host's access, runs on its actor and answers its body's value, a nil included")
    func aCurrentActAnswersItsValue() async throws {
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([definition([keepingJoin(kept)])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        let worker = try #require(kept.worker)
        #expect(await worker.interimAct { access in access.isOn(actor) } == true, "the body's access isn't the host's")
        #expect(await worker.interimAct { access in access.committed } == [], "the access didn't read the host's model")
        #expect(await worker.interimAct { access in Mirror(reflecting: copy access).children.isEmpty } == true,
                "the access's mirror hands out its stored actor")
        let none: Int?? = await worker.interimAct { _ in Int?.none }
        #expect(none == .some(nil), "a body's nil read as a refusal")
        #expect(await actor.staleActsRefused == 0)
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        await actor.send(.end)
    }

    @Test("B2's act with a value: a refused act answers nil, and its body doesn't run")
    func aRefusedActAnswersNil() async throws {
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([definition([keepingJoin(kept)])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        actor.fixture.open("g7")
        #expect(await answer(task) == "success 7")
        let worker = try #require(kept.worker)
        let fixture = actor.fixture
        #expect(await worker.interimAct { _ in fixture.open("kept body"); return 1 } == nil)
        #expect(!fixture.isOpen("kept body"), "a closed request's kept worker acted")
        #expect(await actor.staleActsRefused == 1)
        await actor.send(.end)
    }

    #if DEBUG
    @Test("B2's act with a value, behind a hold: the fence is read after the hold, so a close during it answers nil")
    func aHeldActReadsTheFenceAfterTheHold() async throws {
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([definition([keepingJoin(kept)])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        let worker = try #require(kept.worker)
        let fixture = actor.fixture
        let value = await worker.interimAct(before: {
            fixture.open("g7")
            _ = await answer(task)
        }) { _ in fixture.open("kept body"); return 1 }
        #expect(value == nil)
        #expect(!fixture.isOpen("kept body"), "the act ran after its request closed during the hold")
        #expect(await answer(task) == "success 7")
        await actor.send(.end)
    }

    @Test("B2's act with a value, behind a hold that leaves the request current: the body runs after the hold and its value comes back")
    func aHeldCurrentActAnswersItsValue() async throws {
        let kept = ProbeKeptWorker()
        let actor = FlowProbeActor([definition([keepingJoin(kept)])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("at g7"))
        let worker = try #require(kept.worker)
        let fixture = actor.fixture
        let value = await worker.interimAct(before: { fixture.open("held") }) { _ -> Int in
            #expect(fixture.isOpen("held"), "the body ran before the hold")
            fixture.open("kept body")
            return 42
        }
        #expect(value == 42)
        #expect(fixture.isOpen("kept body"))
        #expect(await actor.staleActsRefused == 0)
        fixture.open("g7")
        #expect(await answer(task) == "success 7")
        await actor.send(.end)
    }
    #endif

    /// A flow named `name`, for `flowEnd(where:)`.
    private func named(_ name: String, _ links: [FlowLink<FlowProbeMachine>]) -> FlowDefinition<FlowProbeMachine> {
        let e = ProbeExits()
        return FlowDefinition(name: name, links: links, commitLink: links.count - 1, kind: .flow,
                              onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
    }

    /// Two one-link flows named apart, for `flowEnd(where:)`.
    private func namedFlows() -> [FlowDefinition<FlowProbeMachine>] {
        [named("first", [join()]), named("second", [join()])]
    }

    /// Ends every instance of the flow named "first".
    private func endFirst(_ actor: FlowProbeActor) async {
        await actor.send(.hostStep { model, turn in model.flowEnd(where: { _, name in name == "first" }, &turn) })
    }

    @Test("B2's flowEnd(where:): the picked flow's instance takes the drain's exit, the other runs on, and the core stays live")
    func flowEndEndsOnlyThePickedFlow() async throws {
        let actor = FlowProbeActor(namedFlows())
        let first = call(actor, 1, definition: 0)
        try #require(await actor.fixture.reach("at g1"))
        let second = call(actor, 2, definition: 1)
        try #require(await actor.fixture.reach("at g2"))
        await endFirst(actor)
        #expect(await answer(first) == "landShuttingDown")
        #expect(await instance(of: 1, actor) == nil, "the picked instance is still on record")
        #expect(await instance(of: 2, actor) != nil, "the other flow's instance ended too")
        actor.fixture.open("g1")
        actor.fixture.open("g2")
        #expect(await answer(second) == "success 2")
        let later = call(actor, 3, definition: 0)
        try #require(await actor.fixture.reach("at g3"))
        actor.fixture.open("g3")
        #expect(await answer(later) == "success 3", "a begin after flowEnd(where:) didn't run: the core ended")
        #expect(await actor.committed == [2, 3])
        await actor.send(.end)
    }

    @Test("B2's flowEnd(where:): a picked instance parked on a gate's wait has its wait taken; a later release finds no waiter")
    func flowEndTakesAParkedWait() async throws {
        let actor = FlowProbeActor([named("first", [intake(), takeover(), join()]), named("second", [join()])])
        let first = call(actor, 1, definition: 0)
        try #require(await actor.fixture.reach("barrier wait #1"))
        #expect(await actor.barrierWaiters == 1)
        await endFirst(actor)
        #expect(await answer(first) == "landShuttingDown")
        await actor.send(.noop)
        #expect(await actor.barrierWaiters == 0, "the picked instance's own wait is still registered")
        // Taken in flowEnd's step: no wait-ended hook steps for it afterwards.
        #expect(await actor.flows.waitEndedForAFlow == 0, "the picked instance's wait ended outside flowEnd's take")
        #expect(await actor.flows.strayFlowWaits == 0, "the reply ended the picked instance's wait after its record was gone")
        #expect(!actor.fixture.isOpen("wait ended #1"), "a wait-ended hook stepped for the picked instance")
        #expect(await actor.flows.isEmpty)
        let second = call(actor, 2, definition: 1)
        try #require(await actor.fixture.reach("at g2"))
        actor.fixture.open("g2")
        #expect(await answer(second) == "success 2")
        #expect(await actor.committed == [2])
        await actor.send(.end)
    }

    // MARK: #1295: flowEnd(where:skippingCommitted:)

    /// "first" with its commit at `insert` (link 2): `join` (link 3) runs past the commit, its
    /// worker gated on "g<value>".
    private func committedBeforeJoin(acts: Bool = false) -> FlowDefinition<FlowProbeMachine> {
        let e = ProbeExits()
        return FlowDefinition(name: "first", links: [intake(), takeover(), insert, join(acts: acts)], commitLink: 2, kind: .flow,
                              onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
    }

    /// Ends every instance of "first" in a host step, `skipping` or not; returns the IDs it kept.
    private func endFirst(_ actor: FlowProbeActor, skippingCommitted skipping: Bool) async -> [FlowInstanceID] {
        let kept = KeptIDs()
        await actor.send(.hostStep { model, turn in
            kept.set(model.flowEnd(where: { _, name in name == "first" }, skippingCommitted: skipping, &turn))
        })
        return kept.ids
    }

    @Test("#1295 C1: skippingCommitted keeps a pick past its commit (its acquire too), returns it, and its act still lands")
    func flowEndSkipsAPastCommitPick() async throws {
        let actor = FlowProbeActor([committedBeforeJoin(acts: true)])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g1"))
        let id = try #require(await actor.flows.records.keys.first)
        #expect(await endFirst(actor, skippingCommitted: true) == [id], "the past-commit pick wasn't returned")
        #expect(await actor.reservations == 1, "the past-commit pick lost its acquire")
        #expect(await actor.flows.records[id] != nil, "the past-commit pick was ended")
        actor.fixture.open("g1")
        // The kept worker isn't fenced: its act, after the end step, lands and its body runs.
        try #require(await actor.fixture.reach("acted 1"))
        #expect(await actor.acts == [true], "the kept pick's act was fenced after the end step")
        #expect(actor.fixture.isOpen("act body f1"), "the kept pick's act answered true but ran no body")
        #expect(await answer(first) == "success 1")
        #expect(await actor.reservations == 0)
        await actor.send(.end)
    }

    @Test("#1295 C5: a pick released at its gate, its resume queued, ends before the resume: the stale resume is a no-op")
    func flowEndSkippingEndsAPickWhoseResumeIsQueued() async throws {
        // R1-e's window in the core: the release that hands the pick its lane queues its resume,
        // and an end in the same step (as an expiry stepped before the resume) still finds it
        // before its commit.
        let actor = FlowProbeActor([committedBeforeJoin()])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let kept = KeptIDs()
        await actor.send(.hostStep { model, turn in
            model.flowRelease(where: { $0 == "leave" }, &turn)
            kept.set(model.flowEnd(where: { _, name in name == "first" }, skippingCommitted: true, &turn))
        })
        #expect(kept.ids == [], "the pick with a queued resume was kept as past its commit")
        // Kept, it runs on to its worker at g1: end the core and open g1, so it answers.
        if !kept.ids.isEmpty {
            await actor.send(.end)
            actor.fixture.open("g1")
        }
        #expect(await answer(first) == "landShuttingDown")
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.committed == [], "the stale resume ran the gate and the commit")
        await actor.send(.end)
    }

    @Test("#1295 C2: skippingCommitted still ends a pick before its commit, its wait taken")
    func flowEndSkippingEndsAPickBeforeCommit() async throws {
        let actor = FlowProbeActor([committedBeforeJoin()])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let kept = await endFirst(actor, skippingCommitted: true)
        #expect(kept == [])
        // A pick kept before its commit stays parked: end the core, so it answers.
        if !kept.isEmpty { await actor.send(.end) }
        #expect(await answer(first) == "landShuttingDown")
        #expect(await actor.barrierWaiters == 0, "the ended pick's wait is still registered")
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("#1295 C3: without skippingCommitted, a pick past its commit ends, its acquire released at once (today's behavior)")
    func flowEndEndsAPastCommitPickByDefault() async throws {
        let actor = FlowProbeActor([committedBeforeJoin()])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g1"))
        #expect(await endFirst(actor, skippingCommitted: false) == [])
        #expect(await answer(first) == "landShuttingDown")
        #expect(await actor.reservations == 0)
        #expect(await actor.flows.records.isEmpty)
        actor.fixture.open("g1")
        #expect(await quiesces(actor), "the ended instance's request never closed")
        #expect(await actor.committed == [1])
        await actor.send(.end)
    }

    @Test("#1295 C4: one step, two picks: the past-commit one is returned and kept, the one before its commit ends")
    func flowEndSkippingSplitsTwoPicks() async throws {
        let actor = FlowProbeActor([committedBeforeJoin()])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.release("leave"))
        try #require(await actor.fixture.reach("at g1"))
        let firstID = try #require(await actor.flows.records.keys.first)
        let second = call(actor, 2)
        try #require(await actor.fixture.reach("barrier wait #2"))
        let kept = await endFirst(actor, skippingCommitted: true)
        #expect(kept == [firstID])
        // A wrong split leaves the second parked: end the core, so it answers instead of hanging.
        if kept != [firstID] { await actor.send(.end) }
        #expect(await answer(second) == "landShuttingDown")
        #expect(await actor.flows.records.keys.sorted() == [firstID])
        actor.fixture.open("g1")
        #expect(await answer(first) == "success 1")
        await actor.send(.end)
    }

    @Test("B2's flowEnd(where:): a picked instance waiting on its timer ends; the timer's instant runs no link")
    func flowEndDropsATimer() async throws {
        let actor = FlowProbeActor([named("first", [intake(), .after("pause", delay: .seconds(5)), join()])])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("sleeping deadline 5 #1"))
        await endFirst(actor)
        #expect(await answer(first) == "landShuttingDown")
        actor.clock.advance(to: 5)
        await actor.send(.tick)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.committed == [])
        #expect(!actor.fixture.isOpen("at g1"), "the timer's link ran after flowEnd")
        await actor.send(.end)
    }

    @Test("B2's flowEnd(where:): a picked instance's worker, kept with its request in flight, is refused its act")
    func flowEndRefusesTheWorkersAct() async throws {
        let kept = ProbeKeptWorker()
        let f = Fixture()
        // The worker ignores its cancel and returns only on "release worker", so the
        // retirement is seen while its result is still out.
        let link: FlowLink<FlowProbeMachine> = .prepare(
            "join", deadline: nil, runsIn: .completion,
            prepare: { _, value in ProbeRequest(gate: "g\(value)", value: int(value)) },
            run: { _, worker in
                kept.keep(worker)
                f.open("at g1")
                await f.wait("release worker")
                return 1
            },
            decision: FlowDecision(validate: { _, value in .accept(value) },
                                   apply: { model, value, _ in model.committed.append(int(value)); return value }))
        let actor = FlowProbeActor([named("first", [link])], fixture: f)
        defer { f.open("release worker") }
        let first = call(actor, 1)
        try #require(await f.reach("at g1"))
        let worker = try #require(kept.worker)
        let request = try #require(await actor.flows.inFlight.keys.first)
        await endFirst(actor)
        #expect(await answer(first) == "landShuttingDown")
        // Retired in both tables: the engine's (its seam, for the late result) and the core's.
        #expect(await actor.flows.retiring[request] != nil, "the ended instance's request isn't retiring in the flow table")
        #expect(await actor.flowRetiring == [request], "the core doesn't hold the ended instance's request as retiring")
        let fixture = actor.fixture
        #expect(await worker.interimAct { _ in fixture.open("kept body"); return 1 } == nil)
        #expect(!fixture.isOpen("kept body"), "an ended instance's worker acted")
        #expect(await actor.staleActsRefused == 1)
        f.open("release worker")
        #expect(await quiesces(actor), "the ended instance's request never closed")
        #expect(await actor.flows.retiring.isEmpty)
        #expect(await actor.flowRetiring.isEmpty)
        #expect(await actor.committed == [])
        await actor.send(.end)
    }

    @Test("B2's flowEnd(where:): a picked instance whose result waits for its input turn is forgotten; the input turn commits nothing")
    func flowEndForgetsAnInputTurn() async throws {
        let actor = FlowProbeActor([named("first", [intake(), join(runsIn: .inputTurn)])])
        let first = call(actor, 1)
        try #require(await actor.fixture.reach("at g1"))
        actor.fixture.open("g1")
        #expect(await quiesces(actor), "a request never finished")
        #expect(await actor.flows.inputTurns.count == 1)
        await endFirst(actor)
        #expect(await answer(first) == "landShuttingDown")
        #expect(await actor.flows.inputTurns.isEmpty, "the forgotten input turn is still on record")
        await actor.send(.tick)
        #expect(await actor.committed == [])
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("B2's flowEnd(where:): the predicate picks by instance too: one of two instances of a flow ends")
    func flowEndPicksAnInstance() async throws {
        let actor = FlowProbeActor([named("first", [join()])])
        let one = call(actor, 1)
        try #require(await actor.fixture.reach("at g1"))
        let two = call(actor, 2)
        try #require(await actor.fixture.reach("at g2"))
        let (picked, _) = try #require(await instance(of: 1, actor))
        await actor.send(.hostStep { model, turn in model.flowEnd(where: { id, _ in id == picked }, &turn) })
        #expect(await answer(one) == "landShuttingDown")
        actor.fixture.open("g1")
        actor.fixture.open("g2")
        #expect(await answer(two) == "success 2")
        #expect(await actor.committed == [2])
        await actor.send(.end)
    }

    @Test("B2's flowEnd(where:), fail-stop: after a recorded failure it ends nothing and runs no host code; the end answers the failure")
    func flowEndAfterAFailureEndsNothing() async throws {
        let picks = Count()
        let actor = FlowProbeActor([named("first", [intake(), takeover(), join()])])
        let task = call(actor, 7)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let (id, _) = try #require(await instance(of: 7, actor))
        actor.board.fail("gate closed")
        await actor.send(.check)
        #expect(await actor.flows.landFailure == "gate closed", "a step recorded the failure")
        actor.board.recover()
        await actor.send(.hostStep { model, turn in model.flowEnd(where: { _, _ in picks.bump(); return true }, &turn) })
        await actor.send(.noop)
        #expect(picks.count == 0, "flowEnd ran the host's predicate after the land failed")
        #expect(await actor.flows.records[id] != nil, "flowEnd ended an instance after the land failed")
        #expect(await actor.barrierWaiters == 1, "flowEnd took a wait after the land failed")
        await actor.send(.end)
        #expect(await answer(task) == "\(FlowError.landFailed("gate closed", at: FlowPlace(link: 1, phase: .wait)))")
    }

    @Test("B2's flowEnd(where:) after the end: a no-op that runs no host code, not even the definitions")
    func flowEndAfterTheEndRunsNothing() async throws {
        let picks = Count()
        let actor = FlowProbeActor([named("first", [join()])])
        await actor.send(.end)
        let meter = HostCallMeter()
        await HostCallMeter.$current.withValue(meter) {
            await actor.send(.hostStep { model, turn in model.flowEnd(where: { _, _ in picks.bump(); return true }, &turn) })
        }
        #expect(meter.snapshot.definitions == 0, "flowEnd read the host's definitions on an ended core")
        #expect(picks.count == 0)
        #expect(await actor.flows.isEmpty)
    }

    /// What a re-drive must reproduce: the committed state and the engine's counters.
    private func redriveState(_ actor: FlowProbeActor) async -> String {
        let flows = await actor.flows
        var text = "committed \(await actor.committed) instances \(flows.nextInstance) filings \(flows.nextFiling)"
        text += " commits \(flows.commits) settlements \(flows.settlements) late \(flows.lateUnmatched)"
        text += " endedTwice \(flows.endedTwice) waitEnded \(flows.waitEndedForAFlow)"
        text += " records \(flows.records.count) inFlight \(flows.inFlight.count) retiring \(flows.retiring.count)"
        #if DEBUG
        text += " exits \(flows.exitLog)"
        #endif
        return text
    }

    @Test("5d-pre item 4 (P1): recorded inputs re-driven on a fresh core whose run returns another value reach the same state")
    func aRedriveMatchesTheSeamAlone() async throws {
        let live = FlowProbeActor([definition([join()])])
        await live.send(.trigger(definition: 0, value: 7))
        try #require(await live.fixture.reach("at g7"))
        let seam = try #require(await live.flows.inFlight.values.first)
        live.fixture.open("g7")
        try #require(await live.fixture.reach("result #1"))
        let liveState = await redriveState(live)
        #expect(await live.committed == [7])

        // The fresh core files another ask (another gate and value), and its `run` would resolve
        // 999 and parks: only the recorded result is fed, matched by its seam, never by content.
        let other: FlowLink<FlowProbeMachine> = .prepare(
            "join", deadline: nil, runsIn: .completion,
            prepare: { _, value in ProbeRequest(gate: "other \(value)", value: int(value) + 1000) },
            run: { _, worker in
                worker.behavior.fixture.open("at other")
                _ = await worker.behavior.fixture.waitUnlessCancelled("never")
                return 999
            },
            decision: FlowDecision(validate: { _, value in .accept(value) },
                                   apply: { model, value, _ in model.committed.append(int(value)); return value }))
        let redriven = FlowProbeActor([definition([other])])
        await redriven.send(.trigger(definition: 0, value: 7))
        #expect(await redriven.flows.inFlight.values.first == seam, "the fresh core filed under another seam")
        try #require(await redriven.fixture.reach("at other"))
        let ask = try #require(redriven.calls.all.first?.1.ask as? ProbeRequest)
        #expect(ask.gate == "other 7" && ask.value == 1007, "the re-driven core filed the live ask")
        await redriven.send(.result(seam, .success(7)))
        #expect(await redriveState(redriven) == liveState)
        await live.send(.end)
        await redriven.send(.end)
    }
}

private extension FlowProbeActor {
    /// The core's mirror of the engine's retiring requests (#1213).
    var flowRetiring: Set<RequestID> { core.rt.flowRetiring }

    /// Posts the end's mail at the next entry boundary, once (#1213).
    func postEndAtNextBoundary(failing: Bool) {
        // No `[unowned self]`: Windows' SIL verifier crashed on one in an actor's hook. The one-shot
        // holds the actor strongly and drops it when the hook runs.
        let once = OneShot()
        once.set { [self] in
            if failing { board.fail("end failed") }
            #expect(post(.end))
        }
        core.hooks.onEntryBoundaryForTesting = { once.take()?() }
    }
}

// MARK: - F5-core: the host's teardown on a failed land

/// The host's teardown (`.teardown()`'s definition) with `links`; its commit is its last link.
private func teardownFlow(_ links: [FlowLink<FlowProbeMachine>]) -> FlowDefinition<FlowProbeMachine> {
    let e = ProbeExits()
    return FlowDefinition(name: "teardown", links: links, refusesDuringDrain: false, passesDrainSeams: true, isTeardown: true,
                          commitLink: links.count - 1,
                          onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
}

/// Fails the land and records it: the `.check` step's final check reads the failure.
private func failAndRecord(_ actor: FlowProbeActor, _ reason: String) async {
    actor.board.fail(reason)
    await actor.send(.check)
}

extension FlowEngineRuleTests {
    @Test("F5-core: a teardown begun on a failed land runs its request and its next link, and commits both")
    func aTeardownOnAFailedLandCommits() async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([teardownFlow([join(), insert])], fixture: fixture)
        defer { fixture.open("g7") }
        await failAndRecord(actor, "land failed")
        await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        // The request left the begin's step: the step committed instead of settling.
        try #require(await fixture.reach("at g7"))
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed == [7, 7])
        #expect(await actor.flows.isEmpty, "the teardown didn't finish")
        #expect(await actor.flows.landFailure == "land failed")
        await actor.send(.end)
    }

    @Test("F5-core: on a failed land an ordinary flow's result still settles while the teardown's commits")
    func anOrdinaryFlowSettlesBesideTheTeardown() async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([teardownFlow([join()]), definition([join()])], fixture: fixture)
        defer {
            fixture.open("g7")
            fixture.open("g8")
        }
        let ordinary = call(actor, 8, definition: 1)
        try #require(await fixture.reach("at g8"))
        await failAndRecord(actor, "land failed")
        await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        try #require(await fixture.reach("at g7"))
        fixture.open("g8")
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed == [7], "the ordinary flow committed on a failed land")
        await actor.send(.end)
        #expect(await answer(ordinary).contains("landFailed"))
    }

    @Test("F5-core: a teardown request that fails on a failed land takes its exit once: the step commits, no later link runs, and the end passes")
    func aTeardownRequestFailureEndsItOnce() async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([teardownFlow([join(fails: true), insert])], fixture: fixture)
        defer { fixture.open("g7") }
        await failAndRecord(actor, "land failed")
        await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        try #require(await fixture.reach("at g7"))
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed.isEmpty, "a link ran after the teardown's request failed")
        #expect(await actor.flows.isEmpty, "the failed teardown wasn't ended: its step settled")
        #if DEBUG
        let exits = await actor.flows.exitLog
        #expect(exits == ["f1 framework(landFailed)"], "\(exits)")
        #endif
        // The end's precondition (no live teardown) holds.
        await actor.send(.end)
    }

    @Test("F5-core: a teardown on a live land whose step's final check fails commits the step and records that failure, so a later ordinary flow is refused")
    func aTeardownStepThatFailsRecordsTheFailure() async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([teardownFlow([join(), insert]), definition([insert])], fixture: fixture)
        defer { fixture.open("g7") }
        // Begun by a drain on a live land: no failure is recorded yet.
        await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        try #require(await fixture.reach("at g7"))
        #expect(await actor.flows.landFailure == nil)
        // The result's step finds a new failure in its final check: this step is the only place
        // it is recorded.
        actor.board.failOnce("found in the teardown's step")
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed == [7, 7], "the teardown's step settled")
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.landFailure == "found in the teardown's step", "the failure found in the teardown's step was lost")
        // The land is failed now: an ordinary flow afterwards commits nothing.
        let ordinary = call(actor, 8, definition: 1)
        #expect(await quiesces(actor))
        #expect(await actor.committed == [7, 7], "an ordinary flow committed after the failure")
        await actor.send(.end)
        let ordinaryAnswer = await answer(ordinary)
        #expect(ordinaryAnswer.contains("landFailed"), "\(ordinaryAnswer)")
    }

    @Test("F5-core: a failure while the teardown runs leaves it running; a later failure keeps the first cause")
    func aFailureDuringTheTeardownLeavesItRunning() async throws {
        let fixture = Fixture()
        let actor = FlowProbeActor([teardownFlow([join(), insert])], fixture: fixture)
        defer { fixture.open("g7") }
        await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        try #require(await fixture.reach("at g7"))
        await failAndRecord(actor, "first")
        // The result's step reads a different failure once.
        actor.board.failOnce("second")
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed == [7, 7])
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.landFailure == "first")
        await actor.send(.end)
    }

}

// MARK: - #1380: the teardown contract, enforced and pinned

extension FlowEngineRuleTests {
    @Test("#1380: flowBegin on the teardown definition stops the process; only flowBeginTeardown begins it")
    func flowBeginRefusesTheTeardown() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let actor = FlowProbeActor([teardownFlow([join()])], fixture: Fixture())
            await actor.send(.hostStep { m, turn in m.flowBegin(0, caller: nil, value: 7, &turn) })
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flowBegin(0) names the teardown flow"), "\(text)")
    }

    @Test("#1380: a teardown's timer wakes it on a failed land and its next link commits (it parks on no barrier key: it has no caller)")
    func aTeardownTimerWakesOnAFailedLand() async throws {
        let actor = FlowProbeActor([teardownFlow([.after("pause", delay: .seconds(2)), insert])], fixture: Fixture())
        await failAndRecord(actor, "land failed")
        await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        #expect(await actor.committed.isEmpty)
        actor.clock.advance(to: 2)
        // The wake comes from the timer's sleeper hopping to the actor: wait for it, bounded.
        let quiet = Task { await actor.waitForQuiescence([.timers, .requests]) }
        if case .success(true)? = await raceHangBound(quiet) {} else { Issue.record("the timer wake never settled") }
        #expect(await actor.committed == [7], "the teardown's timer wake was halted")
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.landFailure == "land failed")
        await actor.send(.end)
    }

    @Test("#1380: on a failed, draining land a flow that passes the drain's seams is halted at its result unless it is the teardown: isTeardown decides the halt, not passesDrainSeams",
          arguments: [true, false])
    func isTeardownDecidesTheHaltNotThePassedSeams(teardown: Bool) async throws {
        let fixture = Fixture()
        let definition = teardown ? teardownFlow([join()]) : drainRequestFlow(passesDrainSeams: true)
        let actor = FlowProbeActor([definition], fixture: fixture)
        defer { fixture.open("g7") }
        if teardown {
            await failAndRecord(actor, "land failed")
            await actor.send(.drain)
            await actor.send(.hostStep { m, turn in m.flowBeginTeardown(0, value: 7, &turn) })
        } else {
            // Begun on a live land and held at its request, so the failure meets its resume.
            await actor.send(.trigger(definition: 0, value: 7))
            try #require(await fixture.reach("at g7"))
            await failAndRecord(actor, "land failed")
            await actor.send(.drain)
        }
        try #require(await fixture.reach("at g7"))
        fixture.open("g7")
        #expect(await quiesces(actor))
        #expect(await actor.committed == (teardown ? [7] : []), "isTeardown, not passesDrainSeams, decides the halt")
        // The halted ordinary flow waits for the land's end (MF-3); the teardown has finished.
        #expect(await actor.flows.isEmpty == teardown)
        await actor.send(.end)
    }
}

/// Posts mail to a probe actor from a link body (#1335 F5-0's row): the actor is set after it is
/// built, since the definitions are its init's argument.
private final class ProbeMailPoster: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: FlowProbeActor?
    var actor: FlowProbeActor? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func post(_ mail: ProbeMail) { _ = actor?.post(mail) }
}

// #1625. The worker is held outside the actor. A completion is injected on
// the real current incarnation in the synchronous gap before deferred cancel.
private actor DeliveryFlowHost: TurnActor, DomainMember {
    let core: TurnCore<FlowProbeMachine>
    /// The probe machine owes strings (#546 B3-1c 0a); this host's flows owe none.
    func runOwed(_ owed: [String]) {}
    nonisolated let domain: TurnDomain
    nonisolated let mailbox: TurnMailbox<ProbeMail>?
    nonisolated let events: Fixture

    init(domain: TurnDomain, events: Fixture, flow: FlowDefinition<FlowProbeMachine>) {
        self.domain = domain
        self.events = events
        let board = ProbeBoard()
        board.takesFailureMail = true
        board.onEvent { events.openCounted($0) }
        let behavior = ProbeBehavior(definitions: [flow], board: board, fixture: events)
        let core = TurnCore(machine: FlowProbeMachine(rules: .all, mutations: []), behavior: behavior,
                            queueLimit: 8, maxReleasesPerBatch: 8, clock: TestClock(fixture: events))
        core.bind(to: domain)
        core.hooks.onResumeForTesting = { _ in events.record("resume flow") }
        self.core = core
        mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: FlowProbeMachine.Effect) async -> FlowProbeMachine.Input? {
        events.open("worker")
        await events.wait("return")
        return nil
    }

    func flush(_ outputs: consuming [Int]) {}

    func inject(nested: Bool, nilInput: Bool) {
        guard let (id, seam) = core.read({ $0.flows.inFlight.first }), let task = core.workers[id] else {
            Issue.record("expected an open flow request and worker")
            return
        }
        let foreign = core.stats.foreignCompletions
        send(.end)
        #expect(core.workers[id] == nil)
        #expect(task.isCancelled == !nested)
        #expect(core.rt.open[id] == nil)
        #expect(core.rt.flowRetiring.contains(id))
        #expect(events.count(of: "detached") == 1)
        let input: FlowProbeMachine.Input? = nilInput ? nil : .result(seam, .success(7))
        complete(id, input, incarnation: core.incarnation)
        #expect(core.stats.foreignCompletions == foreign)
        #expect(events.count(of: "late") == (nilInput ? 0 : 1))
        #expect(events.count(of: "result") == 0)
        #expect(events.count(of: "late nil") == (nilInput ? 1 : 0))
        #expect(core.rt.flowRetiring.isEmpty)
        let model = core.read { $0 }
        #expect(model.flows.retiring.isEmpty)
        #expect(model.flows.lateUnmatched == 0)
        #expect(model.committed.isEmpty)
        if nested {
            #expect(events.trace.isEmpty)
            afterDelivery { _ in #expect(task.isCancelled) }
        }
    }

    var failure: String? { core.read { $0.flows.landFailure } }
}

@Suite("Nested flow completion and final check (#1625)")
struct NestedFlowDeliveryTests {
    @Test("A3 closed requests retire their input or nil before cancellation", arguments: [false, true], [false, true])
    func closedCompletion(nested: Bool, nilInput: Bool) async throws {
        let d = TurnDomain(), f = Fixture()
        let a = NestedSibling(d, f)
        let b = DeliveryFlowHost(domain: d, events: f, flow: joinFlow(gate: false))
        let call = Task { try await b.sendAndWait(.begin(definition: 0, value: 7), cancellation: .ignoresCancel) }
        defer { f.open("return") }
        try #require(await f.reach("worker"))
        if nested {
            await a.outer {
                b.assumeIsolated { $0.inject(nested: true, nilInput: nilInput) }
            }
        } else {
            await b.inject(nested: false, nilInput: nilInput)
        }
        #expect(outcome(await boundedResult(call)) == "\(ProbeRefusal.landShuttingDown)")
        #expect(f.trace == (nested ? ["A", "resume flow"] : ["resume flow"]))
    }

    @Test("P3 a failed outer final check still publishes the sibling's output and reply", arguments: [false, true])
    func outerRefusal(_ fail: Bool) async throws {
        let d = TurnDomain(), f = Fixture()
        let b = NestedSibling(d, f)
        let commit: FlowLink<FlowProbeMachine> = .validate("commit", supersedes: nil, acquires: nil, decision: FlowDecision(
            validate: { _, value in .accept(value) },
            apply: { _, value, _ in StepHooks.duringStep?(); return value }))
        let a = DeliveryFlowHost(domain: d, events: f, flow: definition([intake(), commit], commitLink: 1))
        await b.send(.control([.start(0), .start(1), .hold(gate: "held")]))
        defer { f.open("finish") }
        let call = Task { try await b.sendAndWait(.tokened("live", WithdrawToken()), cancellation: .ignoresCancel) }
        try #require(await f.reach("park #1"))
        let result = await boundedResult {
            try await StepHooks.$duringStep.withValue({
                b.enter { $0.send(.control([.note("B"), .end(1)])) }
                if fail { _ = a.post(.fail("outer")) }
                #expect(f.trace.isEmpty)
            }) {
                try await a.sendAndWait(.begin(definition: 0, value: 7), cancellation: .ignoresCancel)
            }
        }
        #expect(((try? result.get()) == 7) == !fail)
        #expect(await a.failure == (fail ? "outer" : nil))
        #expect(outcome(await boundedResult(call)) == "success 7")
        #expect(f.trace == ["resume flow", "B", "resume B"])
        #expect(await d.deferredWork.count == 0)
    }
}
