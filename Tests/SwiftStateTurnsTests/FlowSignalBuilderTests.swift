import Foundation
@testable import SwiftStateTurns
import Testing

// #1637 PR 1b-1 (plan `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md` §3.2.1, §3.2):
// the typed spelling of a signal flow. `signalFlow(...)` writes the definition's signal settings,
// `end()` traps on a bound below 1 and on a `mustArrive` layout that would queue a signal, as on
// its other build checks; `buildRefusal` names the same for a hand-built definition (these rows,
// since a trap has no row on the development Mac), and
// a signal step routes a signal to `onSignal` and every other wake to its body. The engine
// delivers no signal before PR 1b-2, so the routing rows call the erased link directly.

private enum MatchSignal: FlowValue, Equatable {
    case mark, cancel
    static func _plainDataCheck() {}
}

/// The four exits, then the definition.
private func ended<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowSignals<MatchSignal>>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

/// A signal step that notes which body ran.
private func noting<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowSignals<MatchSignal>>,
                             _ label: String = "s")
    -> Flow<FlowProbeMachine, FlowCaller, Int, Int, FlowCallerWaits<FlowProbeMachine>, FlowSignals<MatchSignal>> {
    flow.step(label, yields: Int.self) { model, _, _, wake, _ in
        model.log.append("body \(wake.kind)")
        return .keep()
    } onSignal: { model, _, _, signal, answer in
        var token = false
        if let held = consume answer {
            _ = consume held
            token = true
        }
        model.log.append("onSignal \(signal) token \(token)")
        return .keep()
    }
}

/// Runs the erased step body at `link` once with `wake`, and returns the model's log.
private func runErased(_ definition: FlowDefinition<FlowProbeMachine>, link: Int,
                       _ wake: consuming FlowStepWake<any FlowValue, any FlowValue>, token: Bool) -> [String] {
    guard case .step(_, _, _, _, _, let body) = definition.links[link] else { return ["not a step"] }
    var model = FlowProbeMachine(rules: FlowRules(), mutations: [])
    var frame = FlowNoFrame()
    let answer: FlowAnswerToken? = token ? .harness() : nil
    _ = body(&model, &frame, FlowStep(harnessCall: 1), wake, answer)
    return model.log
}

/// A resolving signal step (`resolves:`, `run:`) that notes which body ran and what the typed
/// wake carried.
private func notingResolving<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowSignals<MatchSignal>>)
    -> Flow<FlowProbeMachine, FlowCaller, Int, Int, FlowCallerWaits<FlowProbeMachine>, FlowSignals<MatchSignal>> {
    flow.step("r", resolves: Int.self, yields: Int.self, failures: true, run: { (ask: Int, _) in ask }) { model, _, _, wake, _ in
        switch consume wake {
        case .result(let value, _): model.log.append("body result \(value)")
        case .failure(let error): model.log.append("body failure \(error)")
        default: model.log.append("body other")
        }
        return .keep()
    } onSignal: { model, _, _, signal, _ in
        model.log.append("onSignal \(signal)")
        return .keep()
    }
}

/// A valid signal flow's links.
private func validLinks() -> [FlowLink<FlowProbeMachine>] {
    ended(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self))).links
}

/// A hand-built definition over `links`: `end()` would trap on the refused settings.
private func handBuilt(_ links: [FlowLink<FlowProbeMachine>], signal: Bool = true, bound: Int = 8,
                       mustArrive: Bool = false) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition<FlowProbeMachine>(
        name: "Hand", links: links, onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) }, onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) },
        signal: signal ? FlowTypeCheck(MatchSignal.self) : nil, signalBound: bound, signalsMustArrive: mustArrive)
}

@Suite("#1637 PR 1b-1: a signal flow's typed spelling", .timeLimit(.minutes(2)))
struct FlowSignalBuilderTests {
    @Test("signalFlow writes the signal type, the group, the bound and mustArrive; a plain flow takes no signals")
    func definitionFields() {
        let definition = ended(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self,
                                                                   group: { "session \($0)" }, bound: 3)))
        #expect(definition.signal?.mismatch(MatchSignal.mark, link: 0) == nil)
        #expect(definition.signal?.mismatch(7, link: 0) != nil)
        #expect(definition.signalGroup?(7) == "session 7")
        #expect(definition.signalBound == 3)
        #expect(definition.signalsMustArrive == false)
        #expect(definition.buildRefusal == nil)

        let byDefault = ended(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self)))
        #expect(byDefault.signalGroup == nil)
        #expect(byDefault.signalBound == 8)

        let plain = FlowProbeMachine.flow("Plain", call: Int.self)
            .step("s", yields: Int.self) { _, _, _, _, _ in .keep() }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .end().definition
        #expect(plain.signal == nil)
        #expect(plain.signalGroup == nil)
        #expect(plain.buildRefusal == nil)
    }

    @Test("T1, the predicate: buildRefusal names a signal bound below 1 (end() traps on it)", arguments: [0, -1])
    func boundBelowOne(_ bound: Int) {
        let definition = handBuilt(validLinks(), bound: bound)
        #expect(definition.buildRefusal == "Hand: its signal bound is \(bound): an instance may queue at least 1 signal")
        #expect(handBuilt(validLinks(), bound: 1).buildRefusal == nil)
    }

    @Test("T2, the predicate: buildRefusal names a mustArrive layout without a first step link, or with a link before the last step link")
    func mustArriveLayout() {
        // The links of valid typed flows (no `mustArrive`), hand-built with it.
        let gateFirst = ended(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self)
            .wait("park", key: { _, _ in "k" }))).links
        #expect(handBuilt(gateFirst, mustArrive: true).buildRefusal == "Hand: every signal must arrive, so its first link is a step link (a signal is never queued)")

        let gateBetween = ended(noting(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self), "first")
            .apply("between", yields: Int.self) { _, _, value in value }, "last")).links
        #expect(handBuilt(gateBetween, mustArrive: true).buildRefusal == "Hand: every signal must arrive, but its link between comes before its last step link last (a signal there would be queued)")

        let stepsThenApply = ended(noting(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self, mustArrive: true), "first"), "second")
            .apply("after", yields: Int.self) { _, _, value in value })
        #expect(stepsThenApply.signalsMustArrive)
        #expect(stepsThenApply.buildRefusal == nil)
    }

    @Test("the predicate: buildRefusal names a hand-built definition that must have every signal arrive but takes none")
    func mustArriveWithoutSignals() {
        #expect(handBuilt(validLinks(), signal: false, mustArrive: true).buildRefusal == "Hand: every signal must arrive, but it takes no signals")
    }

    @Test("a signal step routes a signal to onSignal, with the token, and every other wake to its body")
    func routing() {
        let definition = ended(noting(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self)))
        #expect(runErased(definition, link: 0, .signal(MatchSignal.cancel), token: true) == ["onSignal cancel token true"])
        #expect(runErased(definition, link: 0, .signal(MatchSignal.mark), token: false) == ["onSignal mark token false"])
        #expect(runErased(definition, link: 0, .first(payload: .empty), token: true) == ["body first"])
        #expect(runErased(definition, link: 0, .timer, token: false) == ["body timer"])
    }

    @Test("the resolving step routes a signal to onSignal, and a result or a failure to its body, typed")
    func routingResolving() {
        let definition = ended(notingResolving(FlowProbeMachine.signalFlow("Match", call: Int.self, signal: MatchSignal.self)))
        #expect(runErased(definition, link: 0, .signal(MatchSignal.mark), token: false) == ["onSignal mark"])
        #expect(runErased(definition, link: 0, .result(5, payload: .empty), token: false) == ["body result 5"])
        #expect(runErased(definition, link: 0, .failure(ProbeRefusal.refused(3)), token: false) == ["body failure \(ProbeRefusal.refused(3))"])
    }
}

/// `end()`'s trap on the signal settings (Review on #1663: without these rows, deleting the trap
/// leaves every predicate row green). Exit tests: CI runs them; the development Mac doesn't run
/// trap probes, so this suite is apart from the predicate rows.
@Suite("#1637 PR 1b-1: end() stops on a refused signal flow", .timeLimit(.minutes(2)))
struct FlowSignalBuilderExitTests {
    @Test("A signal bound below 1 stops the process at end(), naming the flow and the bound")
    func aBoundBelowOneStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = ended(noting(FlowProbeMachine.signalFlow("Bounded", call: Int.self, signal: MatchSignal.self, bound: 0)))
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow Bounded") && text.contains("its signal bound is 0"), "\(text)")
    }

    @Test("mustArrive with a gate first stops the process at end(), naming the flow and the layout")
    func mustArriveWithAGateFirstStops() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = ended(noting(FlowProbeMachine.signalFlow("Arrives", call: Int.self, signal: MatchSignal.self, mustArrive: true)
                .wait("park", key: { _, _ in "k" })))
        }
        let text = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(text.contains("flow Arrives") && text.contains("its first link is a step link"), "\(text)")
    }
}
