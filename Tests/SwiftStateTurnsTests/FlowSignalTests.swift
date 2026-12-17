import Foundation
@testable import SwiftStateTurns
import Testing

// #1637 PR 1b-2 (plan `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md` §3.2, §3.2.2):
// signals in the engine. A signal reaches an instance in the host's step: at a step link with
// nothing queued its `onSignal` runs now; anywhere else it is queued, and the next step link's
// first run takes the queue, oldest first, before its own wake. A signal is never a run's own
// wake. Each row's mutant is named on it; the mutated runs are the cloud's (debug only).

/// What a run does, by script.
private enum Act: Sendable {
    /// `.keep()`, dropping the token.
    case keep
    /// `.keep(answer:)` with the value when the run holds the token.
    case answerKeep(Int)
    /// `.idle`, its timer rearmed `seconds` ahead (nil: unchanged).
    case idle(Int?)
    /// `.request` at `gate`, resolving to `value`.
    case request(String, Int)
    /// `.request` at `gate`, resolving to `value`, its timer rearmed `seconds` ahead.
    case requestTimed(String, Int, Int)
    /// `.open` with the run's result (or 0).
    case open
    /// `.exit(.done(...))` with the run's result, or `value`.
    case exit(Int)
    /// `.exit(.done(-9), abandoning:)`.
    case abandon
    /// Moves the host's generation (`epoch`), then `.keep()`.
    case bumpKeep
    /// `.idle(timer: .clear)`.
    case idleClear
    /// The land starts draining (the model's flag), then `.open` or `.keep`.
    case drainOpen, drainKeep
}

/// A step's script: its own wakes by kind, its signals by value.
private struct Script: Sendable {
    var own: [FlowStepWakeKind: Act] = [.first: .keep, .result: .exit(0), .timer: .exit(0), .failure: .exit(-1)]
    var signals: [Int: Act] = [:]
}

private typealias SignalTo = FlowStepTo<FlowProbeMachine, ProbeRequest, Int, FlowNoWaits>

/// Runs `act`, logging `label` and whether the run held the token.
private func perform(_ act: Act, _ label: String, _ model: inout FlowProbeMachine, _ step: FlowStep,
                     _ answer: consuming FlowAnswerToken?, result: Int?) -> SignalTo {
    var present = false
    var reply: FlowReply?
    if let token = consume answer {
        present = true
        if case .answerKeep(let value) = act { reply = token.reply(value) } else { _ = consume token }
    }
    model.log.append("\(label) token \(present)")
    switch act {
    case .keep: return .keep()
    case .answerKeep: return .keep(answer: reply.take())
    case .idle(let seconds): return .idle(timer: seconds.map { .rearm(step.now + .seconds($0)) } ?? .keep)
    case .request(let gate, let value): return .request(ProbeRequest(gate: gate, value: value))
    case .requestTimed(let gate, let value, let seconds):
        return .request(ProbeRequest(gate: gate, value: value), timer: .rearm(step.now + .seconds(seconds)))
    case .open: return .open(result ?? 0)
    case .exit(let value): return .exit(.done(result ?? value))
    case .abandon: return .exit(.done(-9), abandoning: ProbeRequest(gate: "abandoned", value: -9))
    case .bumpKeep:
        model.epoch += 1
        return .keep()
    case .idleClear: return .idle(timer: .clear)
    case .drainOpen:
        model.draining = true
        return .open(0)
    case .drainKeep:
        model.draining = true
        return .keep()
    }
}

/// The step's worker: waits at its gate, then returns the ask's value (fails when it asks to).
private func work(_ request: ProbeRequest, _ worker: FlowWorker<FlowProbeMachine>) async throws -> Int {
    let fixture = worker.behavior.fixture
    fixture.open("at " + request.gate)
    _ = await fixture.waitUnlessCancelled(request.gate)
    if Task.isCancelled { throw CancellationError() }
    // A negative value fails (a `failures: true` step's `.failure` wake).
    if request.fails || request.value < 0 { throw ProbeRefusal.refused(request.value) }
    return request.value
}

/// The script's step "s", then a second step "next" (its first run exits with 77), then the exits.
private func scripted<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowSignals<Int>>,
                               _ script: Script, maxRuns: Int? = nil, fenced: Bool = false) -> FlowDefinition<FlowProbeMachine> {
    let ending = flow
        .step("s", resolves: Int.self, yields: Int.self, maxRuns: maxRuns, failures: true, run: { request, worker in try await work(request, worker) }) { model, _, step, wake, answer in
            let kind = wake.kind
            var result: Int?
            var label = "own \(kind)"
            switch consume wake {
            case .result(let value, _):
                result = value
                label += " \(value)"
            default: break
            }
            return perform(script.own[kind] ?? .keep, label, &model, step, answer, result: result)
        } onSignal: { model, _, step, signal, answer in
            perform(script.signals[signal] ?? .keep, "sig \(signal)", &model, step, answer, result: nil)
        }
        .step("next", yields: Int.self) { model, _, _, wake, _ in
            model.log.append("next \(wake.kind)")
            return .exit(.done(77))
        } onSignal: { model, _, _, signal, _ in
            model.log.append("next sig \(signal)")
            return .keep()
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
    // `fenced`: the instance's generation is the host's `epoch` (#1266).
    return fenced ? ending.generation { model, _ in model.epoch }.end().definition : ending.end().definition
}

/// `direct`'s chain as a typed signal flow, for `FlowSet.add`.
private func scriptedTyped(_ script: Script, name: String) -> TypedSignalFlow<FlowProbeMachine, FlowCaller, Int, Int> {
    FlowProbeMachine.signalFlow(name, call: Int.self, signal: Int.self, group: { "g\($0 % 10)" })
        .step("s", resolves: Int.self, yields: Int.self, failures: true, run: { request, worker in try await work(request, worker) }) { model, _, step, wake, answer in
            let kind = wake.kind
            var result: Int?
            switch consume wake {
            case .result(let value, _): result = value
            default: break
            }
            return perform(script.own[kind] ?? .keep, "own \(kind)", &model, step, answer, result: result)
        } onSignal: { model, _, step, signal, answer in
            perform(script.signals[signal] ?? .keep, "sig \(signal)", &model, step, answer, result: nil)
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end()
}

/// A signal flow that parks at gate "park" (key "k") before its steps, so signals queue there.
private func parked(_ script: Script, bound: Int = 8, name: String = "Signals", maxRuns: Int? = nil, fenced: Bool = false,
                    timeout: Duration? = nil) -> FlowDefinition<FlowProbeMachine> {
    scripted(FlowProbeMachine.signalFlow(name, call: Int.self, signal: Int.self, group: { "g\($0 % 10)" }, bound: bound)
        .wait("park", key: { _, _ in "k" }, timeout: timeout), script, maxRuns: maxRuns, fenced: fenced)
}

/// A signal flow whose first link is its step.
private func direct(_ script: Script, name: String = "Direct") -> FlowDefinition<FlowProbeMachine> {
    scripted(FlowProbeMachine.signalFlow(name, call: Int.self, signal: Int.self, group: { "g\($0 % 10)" }), script)
}

/// What a host step's signals returned, kept out of the actor.
private final class Signalled: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[FlowInstanceID]] = []
    func add(_ ids: [FlowInstanceID]) { lock.withLock { stored.append(ids) } }
    var all: [[FlowInstanceID]] { lock.withLock { stored } }
}

/// Sends `values` to the oldest live instance (or `id`) in one host step each; returns each
/// signal's `signalled`.
@discardableResult
private func signal(_ actor: FlowProbeActor, _ values: [Int], to id: FlowInstanceID? = nil) async -> [[FlowInstanceID]] {
    let box = Signalled()
    for value in values {
        await actor.send(.hostStep { model, turn in
            guard let target = id ?? model.flows.records.keys.sorted().first else {
                box.add([])
                return
            }
            box.add(model.flowSignal(target, value, &turn).signalled)
        })
    }
    return box.all
}

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

/// The instance's queue length (-1: no instance).
private func queued(_ actor: FlowProbeActor) async -> Int {
    await actor.read { $0.flows.records.values.first?.signals.count ?? -1 }
}

/// What B (signal 2) does in the backlog row's variants.
enum FlowSignalBacklogB: String, CaseIterable, Sendable { case answers, requests, opens, exits, abandons }

@Suite("#1637 PR 1b-2: signals in the engine", .timeLimit(.minutes(2)))
struct FlowSignalTests {
    @Test("T3: a signal at a step link with nothing queued runs `onSignal` now; `signalled` names the instance")
    func runsNowAtAStep() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .request("own", 5)
        let actor = FlowProbeActor([direct(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at own") else { return }
        let id = await actor.read { $0.flows.records.keys.sorted().first }
        let reached = await signal(actor, [3])
        #expect(reached == [[id].compactMap { $0 }])
        #expect(await actor.read { $0.log } == ["own first token true", "sig 3 token true"])
        #expect(await queued(actor) == 0)
        fixture.open("own")
        #expect(await answer(task) == "success 5")
        #expect(await actor.read { $0.flows.wakesConsumed } == 0)
    }

    @Test("T4: a signal while parked at a gate is queued, and runs at the next step link's first run, before its own wake")
    func queuedAtAGate() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .exit(4)
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        let reached = await signal(actor, [1, 2])
        #expect(reached.allSatisfy { $0.count == 1 })
        #expect(await queued(actor) == 2)
        #expect(await actor.read { $0.log } == [], "a queued signal ran at the gate")
        // T4b: the gate's barrier wait released: the queue runs before the step's own wake.
        await actor.send(.release("k"))
        #expect(await answer(task) == "success 4")
        #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "own first token true"])
        #expect(await actor.read { $0.flows.wakesConsumed } == 0)
    }

    @Test("T5: the backlog row: A requests (its own wake consumed); D, behind B and C, is queued, never run as the own wake",
          arguments: FlowSignalBacklogB.allCases)
    func backlog(_ b: FlowSignalBacklogB) async {
        let fixture = Fixture()
        var script = Script()
        script.own[.result] = .exit(0)
        script.signals[1] = .request("r", 100)
        script.signals[2] = switch b {
        case .answers: .answerKeep(2)
        case .requests: .request("r2", 200)
        case .opens: .open
        case .exits: .exit(22)
        case .abandons: .abandon
        }
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2, 3])
        await actor.send(.release("k"))
        guard await fixture.reach("at r") else { return }
        #expect(await actor.read { $0.log } == ["sig 1 token true"], "mutant ownWakeBeforeQueue runs the own wake first")
        #expect(await actor.read { $0.flows.wakesConsumed } == 1, "mutant consumedWakeUncounted")
        #expect(await queued(actor) == 2)
        // D arrives at the step link with B and C queued: behind them (mutant signalRunsAsOwnWake runs it now).
        let reached = await signal(actor, [4])
        #expect(reached.first?.count == 1)
        #expect(await queued(actor) == 3)
        fixture.open("r")
        switch b {
        case .answers:
            #expect(await answer(task) == "success 2")
            #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "sig 3 token false", "sig 4 token false",
                                                    "own result 100 token false"], "mutant tokenAfterAnswer")
            #expect(await actor.read { $0.flows.wakesConsumed } == 1)
        case .requests:
            guard await fixture.reach("at r2") else { return }
            #expect(await queued(actor) == 2, "C and D stay queued for B's request's result")
            #expect(await actor.read { $0.flows.wakesConsumed } == 2)
            fixture.open("r2")
            #expect(await answer(task) == "success 200")
            #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "sig 3 token true", "sig 4 token true",
                                                    "own result 200 token true"])
        case .opens:
            #expect(await answer(task) == "success 77")
            #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "next sig 3", "next sig 4", "next first"])
            #expect(await actor.read { $0.flows.wakesConsumed } == 2)
        case .exits, .abandons:
            #expect(await answer(task) == (b == .exits ? "success 22" : "success -9"))
            #expect(await actor.read { $0.flows.signalsDropped } == 2, "mutant droppedSignalsUncounted")
            #expect(await actor.read { $0.flows.wakesConsumed } == 2)
        }
        #expect(await actor.read { $0.flows.records.isEmpty })
    }

    @Test("T6: two `.keep` signals, then the own wake: three runs in one step, each after the last one's writes")
    func keepsThenOwnWake() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .exit(6)
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        await actor.send(.release("k"))
        #expect(await answer(task) == "success 6")
        // Each run logged after the previous one's log entry: one step, the staged model carried.
        #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "own first token true"])
    }

    @Test("T8: one signal more than the bound ends the instance with `signalBound`; its caller is answered once")
    func bound() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([parked(Script(), bound: 2)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        #expect(await queued(actor) == 2)
        let third = await signal(actor, [3])
        #expect(third == [[]], "the overflowing signal was reported as reaching the instance")
        #expect(await answer(task) == "\(FlowError.signalBound(link: 0))", "mutant signalBoundOffByOne")
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.read { $0.flows.signalsDropped } == 2)
        #expect(await actor.barrierWaiters == 0, "the bound's exit left the gate's wait registered")
    }

    @Test("T9: queued signals are dropped and counted when the instance ends before a step link: the end's walk")
    func droppedAtTheEnd() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([parked(Script())], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2, 3])
        await actor.send(.end)
        #expect(await answer(task) == "landShuttingDown")
        #expect(await actor.read { $0.flows.signalsDropped } == 3, "mutant droppedSignalsUncounted")
        #expect(await actor.read { $0.log } == [])
    }

    @Test("T11: an entry's refusals are counted and deliver nothing: a wrong type, a plain definition, a typed start of another definition")
    func refusals() async {
        let fixture = Fixture()
        let plain = FlowProbeMachine.flow("Plain", call: Int.self)
            .wait("park", key: { _, _ in "k" })
            .step("s", yields: Int.self) { _, _, _, _, _ in .exit(.done(0)) }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .end().definition
        let actor = FlowProbeActor([parked(Script()), plain], fixture: fixture)
        let signalTask = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        let plainTask = Task { try await actor.sendAndWait(.begin(definition: 1, value: 2), cancellation: .ignoresCancel) }
        guard await fixture.reach("begun #2") else { return }
        let ids = await actor.read { $0.flows.records.keys.sorted() }
        guard ids.count == 2 else { Issue.record("\(ids)"); return }
        let box = Signalled()
        await actor.send(.hostStep { model, turn in
            box.add(model.flowSignal(ids[0], "wrong type", &turn).signalled)
            box.add(model.flowSignal(ids[1], 1, &turn).signalled)
            var frame = FlowNoFrame()
            box.add(model.flowSignal([ids[1]], 1, definition: 0, &frame, &turn).signalled)
        })
        #expect(box.all == [[], [], []], "mutant refusalAfterEnqueue")
        #expect(await actor.read { $0.flows.signalsRefused } == 3)
        #expect(await actor.read { $0.flows.records.values.map(\.signals.count) } == [0, 0])
        await actor.send(.end)
        _ = await answer(signalTask)
        _ = await answer(plainTask)
    }

    @Test("T12: a group signal reaches its definition's instances only, in instance order; T12b: none after their exit")
    func groups() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .request("own", 1)
        let actor = FlowProbeActor([direct(script, name: "A"), direct(script, name: "A")], fixture: fixture)
        let first = call(actor, 1)
        guard await fixture.reach("at own") else { return }
        let second = call(actor, 11)
        guard await fixture.reach("begun #2") else { return }
        let other = Task { try await actor.sendAndWait(.begin(definition: 1, value: 21), cancellation: .ignoresCancel) }
        guard await fixture.reach("begun #3") else { return }
        let ids = await actor.read { $0.flows.records.keys.sorted() }
        let box = Signalled()
        await actor.send(.hostStep { model, turn in
            box.add(model.flowSignal(definition: 0, group: "g1", 5, &turn).signalled)
        })
        // Definition 1 groups by the same string and has the same name: not reached (mutant groupKeyedByName).
        #expect(box.all == [Array(ids.prefix(2))])
        let behavior = actor.behavior
        #expect(await actor.read { $0.flowInstances(definition: 0, group: "g1", behavior) } == Array(ids.prefix(2)))
        #expect(await actor.read { $0.flowInstances(definition: 9, group: "g1", behavior) } == [])
        #expect(await actor.read { $0.flows.signalsRefused } == 0, "the group's lookup picked another definition's instance")
        fixture.open("own")
        _ = await answer(first)
        _ = await answer(second)
        _ = await answer(other)
        let after = Signalled()
        await actor.send(.hostStep { model, turn in
            after.add(model.flowSignal(definition: 0, group: "g1", 5, &turn).signalled)
        })
        #expect(after.all == [[]])
    }

    @Test("T13: a signal run passes its seams: a draining land ends the instance with `onDrain`")
    func seams() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .request("own", 1)
        let actor = FlowProbeActor([direct(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at own") else { return }
        await actor.send(.hostStep { model, _ in model.draining = true })
        let reached = await signal(actor, [3])
        #expect(reached == [[]], "a signal its seam refused was reported as reaching the instance")
        #expect(await answer(task) == "landShuttingDown")
        #expect(await actor.read { $0.log } == ["own first token true"], "the drained signal ran")
    }

    @Test("T15: `.keep` from `onSignal` with no request out: the timer's wake still comes")
    func keepWithoutRequest() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .idle(1)
        script.own[.timer] = .exit(15)
        let actor = FlowProbeActor([direct(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("sleeping deadline 1 #1") else { return }
        await signal(actor, [3])
        actor.clock.advance(to: 1)
        #expect(await answer(task) == "success 15")
        #expect(await actor.read { $0.log } == ["own first token true", "sig 3 token true", "own timer token true"])
    }

    @Test("T17: a signal run's `.request` retires the request in flight; its late result runs nothing, the new one runs the queue")
    func retiredRequest() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.result] = .exit(0)
        // Queued at the gate: 1 files "old" and arms the timer (consuming `.first`); at the
        // timer's wake, 2 files "new", retiring "old" with 3 still queued.
        script.signals[1] = .requestTimed("old", 1, 1)
        script.signals[2] = .request("new", 2)
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2, 3])
        await actor.send(.release("k"))
        guard await fixture.reach("at old") else { return }
        actor.clock.advance(to: 1)
        guard await fixture.reach("at new") else { return }
        #expect(await queued(actor) == 1)
        // The retired request's worker was cancelled: its result routes as late and runs nothing.
        fixture.open("old")
        guard await fixture.reach("late #1") else { return }
        #expect(await queued(actor) == 1, "the late result ran the queue")
        fixture.open("new")
        #expect(await answer(task) == "success 2")
        #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "sig 3 token true", "own result 2 token true"])
        #expect(await actor.read { $0.flows.wakesConsumed } == 2)
    }

    @Test("T10: a signal flow's step that returns `.wait` (the erased spelling), on its own wake or a signal, is refused before anything is staged",
          arguments: [false, true], [false, true])
    func waitInSignalFlow(_ onSignal: Bool, _ answers: Bool) async {
        let fixture = Fixture()
        let definition = FlowDefinition<FlowProbeMachine>(
            name: "erasedSignalWait",
            links: [.step("s", maxRuns: nil, resolves: nil, failures: false, run: nil) { model, _, _, wake, answer in
                let kind = wake.kind
                _ = consume wake
                model.committed.append(kind == .signal ? 2 : 1)
                guard let token = consume answer else { return FlowStepNext(.exit(.done(-1))) }
                if kind == .signal || !onSignal {
                    // The refusal comes before the answer and the owed effect are staged (mutant
                    // waitInSignalFlowStagedFirst stages the owed effect first).
                    if answers { return FlowStepNext(.wait("k", timeout: nil), answer: token.reply(1), owes: ["wait owe"]) }
                    _ = consume token
                    return FlowStepNext(.wait("k", timeout: nil), owes: ["wait owe"])
                }
                _ = consume token
                return FlowStepNext(.idle(timer: .keep))
            }],
            commitLink: nil, kind: .flow,
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) },
            signal: FlowTypeCheck(Int.self))
        let actor = FlowProbeActor([definition], fixture: fixture)
        let task = call(actor, 1)
        if onSignal {
            guard await fixture.reach("begun #1") else { return }
            let reached = await signal(actor, [3])
            #expect(reached == [[]], "a signal whose round was refused was reported as reaching the instance")
        }
        #expect(await answer(task) == "\(FlowError.waitInSignalFlow(link: 0))")
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.read { $0.flows.owed } == [], "the refused round's owed effect landed")
        #expect(await actor.read { $0.committed } == (onSignal ? [1, 2] : [1]))
    }

    @Test("T7: a signal run that requests, opens or exits consumes the own wake (a result, a failure), counted once",
          arguments: ["result", "failure"], ["request", "open", "exit"])
    func consumedOwnWake(_ wake: String, _ then: String) async {
        let fixture = Fixture()
        var script = Script()
        // Queued at the gate: 1 requests at the step's first run (consuming `.first`), and 2 and 3
        // stay queued for that request's end, whose own wake 3 then consumes.
        script.signals[1] = .request("own", wake == "failure" ? -1 : 1)
        script.signals[2] = .keep
        script.signals[3] = switch then {
        case "request": .request("r", 2)
        case "open": .open
        default: .exit(7)
        }
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2, 3])
        await actor.send(.release("k"))
        guard await fixture.reach("at own") else { return }
        #expect(await actor.read { $0.flows.wakesConsumed } == 1)
        fixture.open("own")
        switch then {
        case "request":
            guard await fixture.reach("at r") else { return }
            fixture.open("r")
            #expect(await answer(task) == "success 2")
        case "open":
            #expect(await answer(task) == "success 77")
        default:
            #expect(await answer(task) == "success 7")
        }
        #expect(await actor.read { $0.flows.wakesConsumed } == 2, "mutant consumedWakeUncounted")
        let own = wake == "failure" ? "own failure" : "own result 1"
        #expect(await actor.read { !$0.log.contains { $0.hasPrefix(own) } }, "the consumed own wake ran")
    }

    @Test("T16: the backlog scenario replayed from its sender inputs and captured result matches the live run")
    func replayMatchesLive() async {
        struct Run: Equatable {
            var log: [String] = [], answer = "", wakesConsumed = 0, signalsDropped = 0, empty = false
        }
        var script = Script()
        script.own[.result] = .exit(0)
        script.signals[1] = .request("r", 100)
        script.signals[2] = .answerKeep(2)
        func collect(_ actor: FlowProbeActor, _ answer: String) async -> Run {
            Run(log: await actor.read { $0.log }, answer: answer, wakesConsumed: await actor.read { $0.flows.wakesConsumed },
                signalsDropped: await actor.read { $0.flows.signalsDropped }, empty: await actor.read { $0.flows.records.isEmpty })
        }
        let liveFixture = Fixture()
        let live = FlowProbeActor([parked(script)], fixture: liveFixture)
        let liveTask = call(live, 1)
        guard await liveFixture.reach("begun #1") else { return }
        await signal(live, [1, 2, 3])
        await live.send(.release("k"))
        guard await liveFixture.reach("at r") else { return }
        await signal(live, [4])
        liveFixture.open("r")
        let liveRun = await collect(live, await answer(liveTask))
        #expect(await live.waitForQuiescence(.requests))
        let captured = live.results.all
        guard captured.count == 1 else {
            Issue.record("the live run captured \(captured.count) results, not 1")
            return
        }
        // Replay: the same host inputs in the same order; the worker holds and returns nothing; the
        // captured result is sent. The queue is record state, rebuilt by the inputs.
        let replayFixture = Fixture()
        let replay = FlowProbeActor([parked(script)], fixture: replayFixture, replaysResults: true)
        defer { replayFixture.open("replay r") }
        let replayTask = call(replay, 1)
        guard await replayFixture.reach("begun #1") else { return }
        await signal(replay, [1, 2, 3])
        await replay.send(.release("k"))
        guard await replayFixture.reach("perform r") else { return }
        await signal(replay, [4])
        await replay.send(.result(captured[0].0, captured[0].1))
        let replayRun = await collect(replay, await answer(replayTask))
        #expect(replayRun == liveRun)
        #expect(liveRun.log == ["sig 1 token true", "sig 2 token true", "sig 3 token false", "sig 4 token false", "own result 100 token false"])
    }

    @Test("Codex M1: a later run of a sequence passes its seams again: a generation an earlier run moved ends the instance",
          arguments: [0, 1, 2])
    func laterRunReadsTheGeneration(_ bumpAt: Int) async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .exit(5)
        // 0: nothing moves it (control); 1: the first queued run; 2: the last one (the own wake's prologue).
        if bumpAt > 0 { script.signals[bumpAt] = .bumpKeep }
        let actor = FlowProbeActor([parked(script, fenced: true)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        await actor.send(.release("k"))
        switch bumpAt {
        case 0:
            #expect(await answer(task) == "success 5")
            #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "own first token true"])
        default:
            #expect(await answer(task) == "\(FlowError.generationEnded(began: 0, current: 1))")
            #expect(await actor.read { $0.log } == Array(["sig 1 token true", "sig 2 token true"].prefix(bumpAt)),
                    "a run after the generation moved ran")
        }
        // The blocked own wake is no consumed wake; what was still queued is dropped.
        #expect(await actor.read { $0.flows.wakesConsumed } == 0)
        #expect(await actor.read { $0.flows.signalsDropped } == (bumpAt == 1 ? 1 : 0))
    }

    @Test("Codex M1: every run of a sequence is charged against the step's maxRuns", arguments: [1, 2, 3])
    func sequenceRunsAreCharged(_ maxRuns: Int) async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .exit(5)
        let actor = FlowProbeActor([parked(script, maxRuns: maxRuns)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        await actor.send(.release("k"))
        if maxRuns < 3 {
            #expect(await answer(task) == "\(FlowError.gateBound(link: 1))")
            #expect(await actor.read { $0.log } == Array(["sig 1 token true", "sig 2 token true"].prefix(maxRuns)))
            #expect(await actor.read { $0.flows.signalsDropped } == (maxRuns == 1 ? 1 : 0))
            #expect(await actor.read { $0.flows.wakesConsumed } == 0)
        } else {
            #expect(await answer(task) == "success 5")
            #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "own first token true"])
        }
    }

    @Test("Codex M2: a later run's cleared timer stays cleared: no stale timer input after the first run's rearm")
    func clearedTimerStaysCleared() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .idle(nil)
        script.own[.timer] = .exit(9)
        script.signals[1] = .idle(5)
        script.signals[2] = .idleClear
        script.signals[3] = .exit(3)
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        // In the resume's step, 1 arms the timer at 5 and 2 clears it; the own wake keeps it cleared.
        await actor.send(.release("k"))
        guard await fixture.reach("resumed #1") else { return }
        #expect(await actor.read { $0.flows.records.values.first?.timerAt } == nil)
        actor.clock.advance(to: 5)
        #expect(await actor.waitForQuiescence(.timers))
        #expect(await actor.read { $0.flows.staleTimers } == 0, "the cleared timer's input still arrived")
        #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "own first token true"])
        await signal(actor, [3])
        #expect(await answer(task) == "success 3")
    }

    @Test("Codex M4: a step that settles keeps its signals consumed: the end drops (and counts) only the unrun suffix")
    func settledStepConsumesWhatRan() async {
        let fixture = Fixture()
        var script = Script()
        script.signals[1] = .keep
        script.signals[2] = .request("r", 2)
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2, 3])
        await actor.send(.releaseHeld("k", gate: "hold"))
        guard await fixture.reach("at hold") else { return }
        // The resume's step runs 1 and 2 (2 requests, consuming the own wake) and leaves 3 queued;
        // its final check fails, so it settles.
        actor.board.fail("closed")
        fixture.open("hold")
        guard await fixture.reach("resumed #1") else { return }
        #expect(await actor.read { $0.flows.records.values.first?.signals.count } == 1)
        await actor.send(.end)
        _ = await answer(task)
        #expect(await actor.read { $0.flows.signalsDropped } == 1, "the end counted signals that ran")
    }

    @Test("T9b: a gate's wait that times out drops its queued signals, counted")
    func droppedAtAGateTimeout() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([parked(Script(), timeout: .seconds(1))], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        actor.clock.advance(to: 1)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
        #expect(await actor.read { $0.flows.signalsDropped } == 2)
    }

    @Test("R7: the typed entries: a start signals its own flow's instance and group; another flow's start is refused and counted")
    func typedEntries() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .request("own", 1)
        var set = FlowSet<FlowProbeMachine>()
        let signals = set.add(scriptedTyped(script, name: "Typed"))
        let other = set.add(scriptedTyped(script, name: "Other"))
        let actor = FlowProbeActor(set.definitions, fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("at own") else { return }
        let ids = await actor.read { $0.flows.records.keys.sorted() }
        guard let id = ids.first else {
            Issue.record("no instance to signal")
            fixture.open("own")
            return
        }
        let box = Signalled()
        await actor.send(.hostStep { model, turn in
            box.add(model.flowSignal(signals, instance: id, 3, &turn).signalled)
            box.add(model.flowSignal(signals, group: "g1", 4, &turn).signalled)
            box.add(model.flowSignal(other, instance: id, 5, &turn).signalled)
        })
        #expect(box.all == [[id], [id], []])
        #expect(await actor.read { $0.flows.signalsRefused } == 1)
        #expect(await actor.read { $0.log } == ["own first token true", "sig 3 token true", "sig 4 token true"])
        fixture.open("own")
        #expect(await answer(task) == "success 1")
    }

    @Test("Review r2: an instance that claimed its scope earlier in the step isn't superseded by its own later runs")
    func ownClaimDoesNotSupersede() async {
        let fixture = Fixture()
        var script = Script()
        script.own[.first] = .exit(5)
        let definition = scripted(FlowProbeMachine.signalFlow("Claims", call: Int.self, signal: Int.self)
            .wait("park", key: { _, _ in "k" })
            .validate("claim", yields: Int.self, supersedes: { _ in FlowScope("S") }) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, _, _ in 0 },
            script)
        let actor = FlowProbeActor([definition], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        // The resume's step claims "S" (staged until its commit), then runs 1, 2 and the own wake.
        await actor.send(.release("k"))
        #expect(await answer(task) == "success 5", "mutant sequenceReadsSupersede")
        #expect(await actor.read { $0.log } == ["sig 1 token true", "sig 2 token true", "own first token true"])
    }

    @Test("Review r2: a queue carried by an `.open` passes its seams at the next step link: a drain its opening run set stops it",
          arguments: [true, false])
    func carriedQueueReadsTheDrain(_ opens: Bool) async {
        let fixture = Fixture()
        var script = Script()
        script.signals[1] = opens ? .drainOpen : .drainKeep
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2])
        await actor.send(.release("k"))
        #expect(await answer(task) == "landShuttingDown")
        #expect(await actor.read { $0.log } == ["sig 1 token true"], "a run after the drain ran")
        #expect(await actor.read { $0.flows.signalsDropped } == 1)
    }

    @Test("Codex r2: a queued run's exit in a step that settles: the end counts only the unrun suffix")
    func settledExitKeepsTheSuffix() async {
        let fixture = Fixture()
        var script = Script()
        script.signals[1] = .exit(1)
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1, 2, 3])
        await actor.send(.releaseHeld("k", gate: "hold"))
        guard await fixture.reach("at hold") else { return }
        actor.board.fail("closed")
        fixture.open("hold")
        guard await fixture.reach("resumed #1") else { return }
        await actor.send(.end)
        _ = await answer(task)
        #expect(await actor.read { $0.flows.signalsDropped } == 2, "the end counted the exited run")
    }

    @Test("Codex r2: a signal queued in a step that settles stays queued, and the end drops it, counted")
    func settledEnqueueIsDroppedAtTheEnd() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([parked(Script())], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        actor.board.fail("closed")
        let reached = await signal(actor, [1])
        #expect(reached.first?.count == 1)
        await actor.send(.end)
        _ = await answer(task)
        #expect(await actor.read { $0.flows.signalsDropped } == 1)
    }

    @Test("An opening signal run with nothing queued behind it hands off as any opening run does: the next link runs in the segment, its generation checked (links in one segment read no other seam)")
    func openWithEmptyTailRunsTheNextLink() async {
        let fixture = Fixture()
        var script = Script()
        script.signals[1] = .drainOpen
        let actor = FlowProbeActor([parked(script)], fixture: fixture)
        let task = call(actor, 1)
        guard await fixture.reach("begun #1") else { return }
        await signal(actor, [1])
        await actor.send(.release("k"))
        #expect(await answer(task) == "success 77")
        #expect(await actor.read { $0.log } == ["sig 1 token true", "next first"])
        #expect(await actor.read { $0.flows.signalsDropped } == 0)
    }
}
