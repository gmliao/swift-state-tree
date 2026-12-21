import Foundation
import SwiftStateTree
@testable import SwiftStateTurns
import Testing

// #1637 PR 1a: the step link (plan `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md`
// §3.1, §5): rounds, the answer token, D2's settlement, E1's commit order for an abandoned
// request, and the retire of a request still in flight.

/// What the workers saw, in order.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ entry: String) { lock.withLock { values.append(entry) } }
    var all: [String] { lock.withLock { values } }
}

/// The step's worker: waits at its gate (or for its cancel), notes what it saw, then returns
/// the ask's value, or throws when the ask fails or the worker was cancelled.
private func work(_ request: ProbeRequest, _ worker: FlowWorker<FlowProbeMachine>, _ seen: Seen) async throws -> Int {
    let fixture = worker.behavior.fixture
    fixture.open("at " + request.gate)
    _ = await fixture.waitUnlessCancelled(request.gate)
    let cancelled = Task.isCancelled
    seen.note("run \(request.value) cancelled \(cancelled)")
    fixture.open("noted \(request.value)")
    if cancelled { throw CancellationError() }
    if request.fails { throw ProbeRefusal.refused(request.value) }
    return request.value
}

/// The caller flow's four exits, then its definition.
private func ended<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowNoSignals>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

/// A step that requests `call`, then `call + 1`, … until a result reaches `call + rounds`, and
/// exits with that value. `answerFirst`: the first result's round answers the caller with it
/// and keeps going.
private func counting(_ seen: Seen, rounds: Int, answerFirst: Bool = false) -> FlowDefinition<FlowProbeMachine> {
    ended(FlowProbeMachine.flow("Count", call: Int.self)
        .step("count", resolves: Int.self, yields: Int.self, run: { request, worker in try await work(request, worker, seen) }) { model, _, step, wake, answer in
            let start = step.call as! Int
            switch consume wake {
            case .first:
                return .request(ProbeRequest(gate: "g\(start)", value: start))
            case .result(let value, _):
                model.committed.append(value)
                if value >= start + rounds { return .exit(.done(value)) }
                if answerFirst, value == start, let token = consume answer {
                    return .request(ProbeRequest(gate: "g\(value + 1)", value: value + 1), answer: token.reply(value))
                }
                return .request(ProbeRequest(gate: "g\(value + 1)", value: value + 1))
            default:
                return .exit(.failed(ProbeRefusal.refused(-1)))
            }
        })
}

/// A captured box a test swaps a token into: the deliberate bypass the type can't refuse.
private final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: FlowAnswerToken?
    func keep(_ token: consuming FlowAnswerToken?) {
        var moved = token
        lock.lock()
        swap(&self.token, &moved)
        lock.unlock()
        _ = consume moved
    }
    func take() -> FlowAnswerToken? {
        lock.lock()
        defer { lock.unlock() }
        return token.take()
    }
}

/// A mutant row's arguments: the mutated run in debug only. A release `FlowTable` traps on any
/// mutation by design ("rule switches and mutations need a debug build").
#if DEBUG
private let withMutant = [false, true]
#else
private let withMutant = [false]
#endif

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

@Suite("#1637 PR 1a: the step link", .timeLimit(.minutes(2)))
struct FlowStepLinkTests {
    @Test("a step requests again on each result, reading the model each round, and exits with the last value")
    func roundsUntilDone() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([counting(seen, rounds: 2)], fixture: fixture)
        let task = call(actor, 10)
        for gate in ["g10", "g11", "g12"] {
            guard await fixture.reach("at " + gate) else { return }
            fixture.open(gate)
        }
        #expect(await answer(task) == "success 12")
        #expect(await actor.read { $0.committed } == [10, 11, 12])
        #expect(seen.all == ["run 10 cancelled false", "run 11 cancelled false", "run 12 cancelled false"])
    }

    @Test("Q2: a round answers the caller mid-flow; the flow goes on, and its exit sends nothing more")
    func answerMidFlow() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([counting(seen, rounds: 2, answerFirst: true)], fixture: fixture)
        let task = call(actor, 20)
        guard await fixture.reach("at g20") else { return }
        fixture.open("g20")
        // Answered with the first result while the flow still runs.
        #expect(await answer(task) == "success 20")
        for gate in ["g21", "g22"] {
            guard await fixture.reach("at " + gate) else { return }
            fixture.open(gate)
        }
        guard await fixture.reach("noted 22") else { return }
        // The last result's step: no request is open after it.
        #expect(await actor.waitForQuiescence(.requests))
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.read { $0.committed } == [20, 21, 22])
    }

    @Test("Review pin 1: two body runs in one step: the second, after an answering first, gets no token")
    func tokenAfterAnsweringRunInOneStep() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Twice", call: Int.self)
            .step("first", yields: Int.self) { _, _, step, wake, answer in
                guard let token = consume answer else { return .exit(.failed(ProbeRefusal.refused(1))) }
                let value = step.call as! Int
                return .open(value, answer: token.reply(value))
            }
            .step("second", yields: Int.self) { model, _, step, wake, answer in
                // Same step as "first": its answer cleared the caller in the staged record.
                let present = (consume answer) != nil
                model.log.append("second token \(present)")
                return .exit(.done(0))
            })], fixture: fixture)
        #expect(await answer(call(actor, 5)) == "success 5")
        #expect(await actor.read { $0.log } == ["second token false"])
    }

    @Test("Review's row: a round that drops its token leaves the caller unanswered; the next round gets a token again")
    func droppedTokenMeansNotYet() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Drop", call: Int.self)
            .step("wait", yields: Int.self) { model, _, step, wake, answer in
                let kind = wake.kind
                let present: Bool
                if let token = consume answer {
                    _ = consume token   // dropped unused
                    present = true
                } else {
                    present = false
                }
                model.log.append("\(kind) token \(present)")
                if kind == .first { return .idle(timer: .rearm(step.now + .seconds(1))) }
                return .exit(.done(7))
            })], fixture: fixture)
        let task = call(actor, 1)
        // The first round committed: its timer sleeps until instant 1.
        guard await fixture.reach("sleeping deadline 1 #1") else { return }
        actor.clock.advance(to: 1)
        // The exit's `.done` answers: the dropped token answered nothing.
        #expect(await answer(task) == "success 7")
        #expect(await actor.read { $0.log } == ["first token true", "timer token true"])
    }

    @Test("D2: a begun instance's answering round whose final check fails: the caller gets the land's failure, once")
    func settledAnswerUsesCallerAtStart() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Settle", call: Int.self)
            .step("answer", yields: Int.self) { _, _, step, wake, answer in
                guard let token = consume answer else { return .exit(.done(0)) }
                return .idle(answer: token.reply(9))
            })], fixture: fixture, board: board)
        board.fail("checked")
        let result = await answer(call(actor, 1))
        #expect(result != "success 9", "a settled round's answer reached the caller")
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await actor.read { $0.flows.settlements } == 1)
    }

    /// 0a R4 (#546 B3-1c, Review on #1694): the round OWES, and then the step's final check fails
    /// (the land failed during the step), so the step settles. Its owes must not reach `runOwed`:
    /// the engine stages them only after the final check. Mutant M1 (stage before the check)
    /// turns it red.
    @Test("R4: a round that owes, in a step whose final check then fails: nothing reaches runOwed")
    func owesDroppedWhenFinalCheckFailsAfterRound() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("SettleOwes", call: Int.self)
            .step("answer", yields: Int.self) { model, _, _, _, answer in
                model.committed.append(1)
                guard let token = consume answer else { return .exit(.done(0), owes: ["exit owe"]) }
                return .idle(answer: token.reply(9), owes: ["settled owe"])
            })], fixture: fixture, board: board)
        board.fail("checked")
        let result = await answer(call(actor, 1))
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await actor.read { $0.flows.settlements } == 1)
        #expect(await actor.committed == [1])
        #expect(await actor.owedRun == [], "a settled step's owed commands reached runOwed")
    }

    /// C6's exception (F5-core): on a failed land the host's teardown step commits, so its
    /// commit link's owes reach `runOwed`; nothing else on that land does. The builder declares
    /// `.teardown()` on validate-link flows only, whose links owe nothing; a package-level
    /// definition can put a step link there, and this row pins what its owes do.
    @Test("C6: a teardown that commits on a failed land hands its commit link's commands to runOwed")
    func teardownOnFailedLandHandsOffItsOwes() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let base = ended(FlowProbeMachine.flow("TeardownOwes", call: Int.self)
            .step("end", yields: Int.self) { model, _, _, _, answer in
                model.committed.append(1)
                if let token = consume answer { return .idle(answer: token.reply(0), owes: ["caller owe"]) }
                return .exit(.done(0), owes: ["teardown owe"])
            })
        let teardown = FlowDefinition(name: base.name, links: base.links, call: base.call, hasCaller: false,
                                      refusesDuringDrain: false, passesDrainSeams: true, isTeardown: true, commitLink: 0,
                                      onDrain: base.onDrain, onSuperseded: base.onSuperseded,
                                      onCancelled: base.onCancelled, onFailure: base.onFailure)
        let actor = FlowProbeActor([teardown], fixture: fixture, board: board)
        board.fail("land failed")
        await actor.send(.check)
        await actor.send(.hostStep { m, turn in _ = m.flowBeginTeardown(0, value: 7, &turn) })
        #expect(await actor.owedRun == ["teardown owe"])
    }

    /// 0a R4's control: the same round with no failure hands its owes to `runOwed`, once.
    @Test("R4 control: the same owing round, with no failure, hands its owes off once")
    func owesHandedOffWhenRoundCommits() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("CommitOwes", call: Int.self)
            .step("answer", yields: Int.self) { _, _, _, _, answer in
                guard let token = consume answer else { return .exit(.done(0)) }
                return .idle(answer: token.reply(9), owes: ["committed owe"])
            })], fixture: fixture)
        #expect(await answer(call(actor, 1)) == "success 9")
        #expect(await actor.owedRun == ["committed owe"])
    }

    /// Review probe (#1733 Q3): a step round whose endingKeys name its own flow key is refused
    /// with `.endingKeysEngineKey`; its answer and owes must be dropped with it.
    @Test("Q3 probe: an engine-key refusal on a step round drops the round's answer")
    func engineKeyRefusalDropsAnswer() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("EngineKeyRound", call: Int.self)
            .step("answer", yields: Int.self) { _, _, step, _, answer in
                guard let token = consume answer else { return .exit(.done(0)) }
                return .idle(answer: token.reply(9), owes: ["refused owe"]).ending([.flow(step.instance)])
            })], fixture: fixture)
        #expect(await answer(call(actor, 1)) == outcome(.failure(FlowError.endingKeysEngineKey(link: 0))))
        #expect(await actor.owedRun == [])
    }

    /// 0a R3 (#546 B3-1c): one release frees N parked instances. Each resume is its own step,
    /// in caller order. Within the release budget they all run in the release entry's segment,
    /// so that entry's ONE hand-off carries all N owes, in commit order. With budget 1 the rest
    /// run in continuation jobs, and each job is its own entry with its own hand-off (mutant M9
    /// merges them into the release entry's).
    @Test("R3: one release resumes N parked instances; their owes reach runOwed in commit order", arguments: [16, 1])
    func oneReleaseResumesInOrder(budget: Int) async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("WaitOwes", call: Int.self)
            .step("wait", yields: Int.self) { model, _, step, wake, _ in
                let start = step.call as! Int
                let kind = wake.kind
                _ = consume wake
                if kind == .first { return .wait("k") }
                model.committed.append(start)
                return .exit(.done(start), owes: ["owe \(start)"])
            })], fixture: fixture, maxReleasesPerBatch: budget)
        var calls: [Task<Int, any Error>] = []
        for (n, value) in [3, 1, 2].enumerated() {
            calls.append(call(actor, value))
            guard await fixture.reach("barrier wait #\(n + 1)") else { Issue.record("no wait \(n + 1)"); return }
        }
        let before = await actor.owedHandOffs.count
        await actor.send(.release("k"))
        for task in calls { _ = await answer(task) }
        let committed = await actor.read { $0.committed }
        #expect(committed == [3, 1, 2], "resumes out of caller order: \(committed)")
        #expect(await actor.owedRun == committed.map { "owe \($0)" }, "owes out of commit order")
        let handOffs = Array(await actor.owedHandOffs.dropFirst(before)).filter { !$0.isEmpty }
        if budget >= 3 {
            #expect(handOffs == [["owe 3", "owe 1", "owe 2"]], "the release entry didn't hand all N off at once: \(handOffs)")
        } else {
            #expect(handOffs.count == 3 && handOffs.allSatisfy { $0.count == 1 }, "a continuation's owes merged into another entry: \(handOffs)")
        }
    }

    @Test("`.keep` on the request's own result is refused (`.idle` is the spelling)")
    func keepAfterResultRefused() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Keep", call: Int.self)
            .step("keep", resolves: Int.self, yields: Int.self, run: { request, worker in try await work(request, worker, seen) }) { _, _, step, wake, answer in
                switch consume wake {
                case .first: return .request(ProbeRequest(gate: "k", value: 1))
                default: return .keep()
                }
            })], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at k") else { return }
        fixture.open("k")
        #expect(await answer(task) == "\(FlowError.stepKeepAfterResult(link: 0))")
    }

    /// Fold 3 (Review on #1650): `.keep` with an answer on a result wake is refused before the
    /// answer is staged, so the caller gets `stepKeepAfterResult`, never a success. Mutant
    /// `keepAnswerStagedFirst` turns it red on a success.
    @Test("`.keep` with an answer on a result is refused before staging: the caller gets the failure, once")
    func keepWithAnswerAfterResultRefused() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("KeepAnswer", call: Int.self)
            .step("keep", resolves: Int.self, yields: Int.self, run: { request, worker in try await work(request, worker, seen) }) { model, _, _, wake, answer in
                switch consume wake {
                case .first: return .request(ProbeRequest(gate: "k", value: 1))
                default:
                    model.committed.append(9)
                    guard let token = consume answer else { return .exit(.done(-1)) }
                    return .keep(answer: token.reply(1), owes: ["keep owe"])
                }
            })], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at k") else { return }
        fixture.open("k")
        #expect(await answer(task) == "\(FlowError.stepKeepAfterResult(link: 0))")
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.owedRun == [], "the refused round's owed effect landed")
        #expect(await actor.read { $0.committed } == [9])
    }

    @Test("a new request on a timer wake retires the one in flight: its worker is cancelled, its result late")
    func newRequestRetiresInFlight() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Retry", call: Int.self)
            .step("retry", resolves: Int.self, yields: Int.self, run: { request, worker in try await work(request, worker, seen) }) { _, _, step, wake, answer in
                switch consume wake {
                case .first: return .request(ProbeRequest(gate: "slow", value: 1), timer: .rearm(step.now + .seconds(1)))
                case .timer: return .request(ProbeRequest(gate: "fast", value: 2))
                case .result(let value, _): return .exit(.done(value))
                default: return .exit(.failed(ProbeRefusal.refused(-1)))
                }
            })], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at slow") else { return }
        actor.clock.advance(to: 1)
        // The timer's round retired "slow": its worker reads its cancel without its gate opening.
        guard await fixture.reach("noted 1") else { return }
        guard await fixture.reach("at fast") else { return }
        fixture.open("fast")
        #expect(await answer(task) == "success 2")
        #expect(seen.all.contains("run 1 cancelled true"), "\(seen.all)")
        #expect(await actor.read { $0.flows.lateUnmatched } == 0)
    }

    @Test("`failures: true`: a failed request wakes the body with `.failure`")
    func failureWakesTheBody() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Fail", call: Int.self)
            .step("try", resolves: Int.self, yields: Int.self, failures: true, run: { request, worker in try await work(request, worker, seen) }) { _, _, step, wake, answer in
                switch consume wake {
                case .first: return .request(ProbeRequest(gate: "f", value: 3, fails: true))
                case .failure: return .exit(.done(-3))
                default: return .exit(.failed(ProbeRefusal.refused(-1)))
                }
            })], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at f") else { return }
        fixture.open("f")
        #expect(await answer(task) == "success -3")
    }

    /// The backstop (Review on #1637 1a): a reply from a token kept past its round finds the
    /// caller answered. Its owed effect and its `then` (a timer) are dropped and the instance
    /// ends; its model write stays (no rollback, § Limits); the caller was answered once (round
    /// 2). Mutants `staleAnswerRunsOwes` and `staleAnswerKeepsThen` each turn the row red.
    @Test("backstop: a reply from a token kept past its round is refused; the caller is answered exactly once")
    func staleTokenRefused() async {
        let fixture = Fixture()
        let box = TokenBox()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Stale", call: Int.self)
            .step("stale", yields: Int.self) { model, _, step, wake, answer in
                let kind = wake.kind
                _ = consume wake
                model.log.append("round \(kind)")
                switch model.log.count {
                case 1:
                    // The deliberate bypass: round 1's token swapped into a captured box.
                    box.keep(consume answer)
                    return .idle(timer: .rearm(step.now + .seconds(1)))
                case 2:
                    guard let token = consume answer else { return .exit(.done(-1)) }
                    return .idle(timer: .rearm(step.now + .seconds(2)), answer: token.reply(2), owes: ["round 2 owe"])
                default:
                    guard let stale = box.take() else { return .exit(.done(-2)) }
                    model.committed.append(3)
                    return .idle(timer: .rearm(step.now + .seconds(5)), answer: stale.reply(3), owes: ["round 3 owe"])
                }
            })], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("sleeping deadline 1 #1") else { return }
        actor.clock.advance(to: 1)
        #expect(await answer(task) == "success 2")
        // Round 2 ran at 1 and rearmed for 1 + 2.
        guard await fixture.reach("sleeping deadline 3 #1") else { return }
        actor.clock.advance(to: 3)
        // Round 3's step ends the instance; its `.idle` timer, had it applied, would stay armed.
        #expect(await actor.waitForQuiescence(.timers))
        #expect(await actor.read { $0.flows.records.isEmpty }, "the refused round's `then` applied")
        #expect(await actor.read { $0.flows.staleAnswers } == 1)
        // No rollback: the refused round's model writes stay.
        #expect(await actor.read { $0.committed } == [3])
        #expect(await actor.read { $0.log } == ["round first", "round timer", "round timer"])
        #expect(await actor.owedRun == ["round 2 owe"], "the refused round's owed effect landed")
    }

    @Test("`failures: true`: a deadline still takes `onFailure`; the body isn't woken")
    func deadlineTakesOnFailureUnderFailures() async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Deadline", call: Int.self)
            .step("try", resolves: Int.self, yields: Int.self, failures: true, run: { request, worker in try await work(request, worker, seen) }) { model, _, _, wake, _ in
                switch consume wake {
                case .first: return .request(ProbeRequest(gate: "late", value: 5), deadline: .seconds(1))
                default:
                    model.log.append("woken")
                    return .exit(.done(-5))
                }
            })], fixture: fixture)
        defer { fixture.open("late") }
        let task = call(actor, 1)
        guard await fixture.reach("sleeping deadline 1 #1") else { return }
        actor.clock.advance(to: 1)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
        #expect(await actor.read { $0.log } == [])
    }

    /// F2b (Review on #1650): `.wait` parks the caller; with the caller answered mid-flow it is
    /// refused (`stepWaitWithoutCaller`), not left to the gate's generic refusal: its owed effect
    /// and `then` are dropped, its model write stays. Mutant `stepWaitWithoutCallerParks` turns
    /// it red.
    @Test("a `.wait` after the caller was answered is refused: owes dropped, writes kept")
    func waitWithoutCallerRefused() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Wait", call: Int.self)
            .step("wait", yields: Int.self) { model, _, step, wake, answer in
                let kind = wake.kind
                _ = consume wake
                if kind == .first {
                    guard let token = consume answer else { return .exit(.done(-1)) }
                    return .idle(timer: .rearm(step.now + .seconds(1)), answer: token.reply(1))
                }
                model.committed.append(7)
                return .wait("k", owes: ["wait owe"])
            })], fixture: fixture)
        #expect(await answer(call(actor, 1)) == "success 1")
        guard await fixture.reach("sleeping deadline 1 #1") else { return }
        actor.clock.advance(to: 1)
        #expect(await actor.waitForQuiescence(.timers))
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.owedRun == [], "the refused round's owed effect landed")
        #expect(await actor.read { $0.committed } == [7])
        #if DEBUG
        let exits = await actor.read { $0.flows.exitLog }
        #expect(exits.contains { $0.contains("stepWaitWithoutCaller") }, "\(exits)")
        #endif
    }

    /// G1 (Review on #1650): the erased initializer can write `.wait` with an answer. The round is
    /// refused before anything is staged: the caller gets `stepWaitWithAnswer`, never a success,
    /// and the owed effect doesn't land. Mutant `waitAnswerStagedFirst` turns it red on a success.
    @Test("an erased `.wait` with an answer is refused before staging: the caller gets the failure, once")
    func erasedWaitWithAnswerRefused() async {
        let fixture = Fixture()
        let definition = FlowDefinition<FlowProbeMachine>(
            name: "erasedWait",
            links: [.step("wait", maxRuns: nil, resolves: nil, failures: false, run: nil) { model, _, _, wake, answer in
                _ = consume wake
                model.committed.append(8)
                guard let token = consume answer else { return FlowStepNext(.exit(.done(-1))) }
                return FlowStepNext(.wait("k", timeout: nil), answer: token.reply(1), owes: ["wait owe"])
            }],
            commitLink: nil, kind: .flow,
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
        let actor = FlowProbeActor([definition], fixture: fixture)
        #expect(await answer(call(actor, 1)) == "\(FlowError.stepWaitWithAnswer(link: 0))")
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.owedRun == [], "the refused round's owed effect landed")
        #expect(await actor.read { $0.committed } == [8])
    }

    @Test("F5: a round that never reads `step.now` samples no clock")
    func lazyNow() async {
        func run(readsNow: Bool) async -> Int {
            let fixture = Fixture()
            let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Now", call: Int.self)
                .step("now", yields: Int.self) { _, _, step, wake, _ in
                    _ = consume wake
                    if readsNow { _ = step.now }
                    return .exit(.done(1))
                })], fixture: fixture)
            _ = await answer(call(actor, 1))
            return fixture.count(of: "clock read")
        }
        let without = await run(readsNow: false)
        let with = await run(readsNow: true)
        #expect(without == 0)
        #expect(with == 1)
    }

    /// F5(2) and G2 (Review on #1650): the live run's captured engine inputs (the begin's value as
    /// the live engine held it, each result's value
    /// for its seam, the timer's instant) fed to a fresh actor whose workers don't run give the
    /// same terminal model, replies, owed effects, filed asks, clock reads and end kind. Mutant
    /// `stepNowReadsWallClock` turns it red; so does the replay-only mutant
    /// `FLOW_REPLAY_MUTANT=shiftResult` (the replay serves the second result shifted by one), at
    /// the comparison.
    @Test("F5: a step flow replayed from its captured engine inputs matches the live run")
    func replayMatchesLive() async {
        struct Run: Equatable {
            var log: [String] = [], committed: [Int] = [], owed: [String] = [], asks: [Int] = [], exits: [String] = []
            var answer = "", staleAnswers = 0, clockReads = 0, empty = false
        }
        let seen = Seen()
        func flow() -> FlowDefinition<FlowProbeMachine> {
            ended(FlowProbeMachine.flow("Replay", call: Int.self)
                .step("replay", resolves: Int.self, yields: Int.self, run: { request, worker in try await work(request, worker, seen) }) { model, _, step, wake, answer in
                    switch consume wake {
                    case .first:
                        // The begin's value as the engine holds it: the replay begins with it.
                        model.log.append("begin \(step.call)")
                        return .request(ProbeRequest(gate: "r1", value: 1))
                    case .result(let value, _):
                        model.log.append("result \(value) at \(step.now.nanoseconds)")
                        if value == 1, let token = consume answer {
                            return .idle(timer: .rearm(step.now + .seconds(1)), answer: token.reply(1), owes: ["owe 1"])
                        }
                        model.committed.append(value)
                        return .exit(.done(value), owes: ["owe \(value)"])
                    case .timer:
                        model.log.append("timer at \(step.now.nanoseconds)")
                        return .request(ProbeRequest(gate: "r2", value: 2))
                    default:
                        return .exit(.failed(ProbeRefusal.refused(-1)))
                    }
                })
        }
        func collect(_ actor: FlowProbeActor, _ answer: String) async -> Run {
            var run = Run()
            run.log = await actor.read { $0.log }
            run.committed = await actor.read { $0.committed }
            run.owed = await actor.owedRun
            run.asks = actor.calls.all.compactMap { ($0.1.ask as? ProbeRequest)?.value }
            #if DEBUG
            run.exits = await actor.read { $0.flows.exitLog }
            #endif
            run.answer = answer
            run.staleAnswers = await actor.read { $0.flows.staleAnswers }
            run.clockReads = actor.fixture.count(of: "clock read")
            run.empty = await actor.read { $0.flows.records.isEmpty }
            return run
        }
        // Live: the workers run. The test captures what replay serves: each result (from the
        // actor's result log) and the timer's instant (from the record, once its round committed).
        let liveFixture = Fixture()
        let live = FlowProbeActor([flow()], fixture: liveFixture)
        let liveTask = call(live, 1)
        guard await liveFixture.reach("at r1") else { return }
        liveFixture.open("r1")
        let liveAnswer = await answer(liveTask)
        guard let timerAt = await live.read({ $0.flows.records.values.first?.timerAt }) else {
            Issue.record("the live run armed no timer")
            return
        }
        guard await liveFixture.reach("sleeping \(TestClock.gate(for: timerAt)) #1") else { return }
        live.clock.advance(to: timerAt)
        guard await liveFixture.reach("at r2") else { return }
        liveFixture.open("r2")
        guard await liveFixture.reach("noted 2") else { return }
        #expect(await live.waitForQuiescence(.requests))
        let captured = live.results.all
        let liveRun = await collect(live, liveAnswer)
        let liveWorkerRuns = seen.all.count
        // Replay: the same inputs; the workers hold and return nothing; the captured results are sent.
        let shift = EnvHelpers.getEnvString(key: "FLOW_REPLAY_MUTANT", defaultValue: "") == "shiftResult"
        func served(_ index: Int) -> Result<any FlowValue, any Error> {
            guard shift, index == 1, case .success(let value as Int) = captured[index].1 else { return captured[index].1 }
            return .success(value + 1)
        }
        let replayFixture = Fixture()
        let replay = FlowProbeActor([flow()], fixture: replayFixture, replaysResults: true)
        defer { replayFixture.open("replay r1"); replayFixture.open("replay r2") }
        guard let first = liveRun.log.first, first.hasPrefix("begin "), let begin = Int(first.dropFirst("begin ".count)) else {
            Issue.record("the live run logged no begin: \(liveRun.log)")
            return
        }
        let replayTask = call(replay, begin)
        guard captured.count == 2 else {
            Issue.record("the live run captured \(captured.count) results, not 2: \(captured.map(\.0))")
            return
        }
        guard await replayFixture.reach("perform r1") else { return }
        await replay.send(.result(captured[0].0, served(0)))
        let replayAnswer = await answer(replayTask)
        guard await replayFixture.reach("sleeping \(TestClock.gate(for: timerAt)) #1") else { return }
        replay.clock.advance(to: timerAt)
        guard await replayFixture.reach("perform r2") else { return }
        await replay.send(.result(captured[1].0, served(1)))
        let replayRun = await collect(replay, replayAnswer)
        #expect(seen.all.count == liveWorkerRuns, "a worker ran on replay")
        #expect(replay.calls.all.map(\.0) == captured.map(\.0), "the replay filed other seams")
        // The live run's fixed point: a fault that broke live and replay alike would pass the
        // comparison alone.
        #expect(liveRun.answer == "success 1" && liveRun.empty && liveRun.owed == ["owe 1", "owe 2"], "live: \(liveRun)")
        #if DEBUG
        // The exit log is a debug-only witness; release compares the rest.
        #expect(liveRun.exits.contains { $0.hasSuffix(" done") }, "the live run didn't end with done: \(liveRun.exits)")
        #endif
        #expect(replayRun == liveRun, "replay diverged: \(replayRun) vs live \(liveRun)")
    }

    /// E1 (P3's red cell): an exit that abandons a request files it while the key is live, so
    /// its worker launches cancelled; its late result routes as late. Mutant
    /// `abandonedAfterKeyEnd` files it after the key ended: refused, the worker never launches.
    @Test("E1: an exit's abandoned request launches cancelled", arguments: withMutant)
    func abandonedRequestLaunchesCancelled(mutant: Bool) async {
        let fixture = Fixture()
        let seen = Seen()
        let actor = FlowProbeActor([ended(FlowProbeMachine.flow("Abandon", call: Int.self)
            .step("abandon", resolves: Int.self, yields: Int.self, run: { request, worker in try await work(request, worker, seen) }) { _, _, step, wake, answer in
                _ = consume wake
                return .exit(.done(4), abandoning: ProbeRequest(gate: "never", value: 4))
            })], mutations: mutant ? [.abandonedAfterKeyEnd] : [], fixture: fixture)
        #expect(await answer(call(actor, 1)) == "success 4")
        if mutant {
            #expect(await actor.read { $0.flows.abandonedUnfiled } == 1)
        } else {
            guard await fixture.reach("noted 4") else { return }
            #expect(seen.all == ["run 4 cancelled true"])
            #expect(await actor.read { $0.flows.abandonedUnfiled } == 0)
            #expect(await actor.read { $0.flows.lateUnmatched } == 0)
        }
    }
}
