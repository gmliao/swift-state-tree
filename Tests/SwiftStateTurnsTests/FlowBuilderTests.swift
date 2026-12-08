import Foundation
import SwiftStateTurns
import Testing

// #954 step 3: a flow's typed spelling (`Flow`, plan §3.1–§3.3) lowers to the engine's
// `FlowDefinition`, and the engine runs the lowered flow as it runs a hand-built one.

private enum JoinLink: FlowPhase { case intake, takeover, join }
private enum TwoLink: FlowPhase { case first, second }

/// What a test reads back from a link's or an exit's closure.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}

/// The join's shape (plan §3.1) in the typed spelling: intake (a reservation and the scope),
/// the takeover gate, the commit link.
private func typedJoin(_ seen: Seen = Seen(), scope: String? = nil) -> FlowDefinition<FlowProbeMachine> {
    var supersedes: (@Sendable (Int) -> FlowScope)?
    if let scope { supersedes = { _ in FlowScope(scope) } }
    return Flow(JoinLink.self, on: FlowProbeMachine.self, call: Int.self)
        .validate(.intake, yields: Int.self, supersedes: supersedes, takesHold: "reservation") { _, call -> FlowVerdict<Int> in
            .accept(call * 10)
        } apply: { model, call, plan in
            seen.note("intake plan \(plan)")
            model.reservations += 1
            return call
        }
        .gate(.takeover, yields: Int.self, maxRuns: 2) { _, admitted, waited in
            waited ? .open(admitted) : .wait("leave")
        }
        .prepare(.join, resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, gated in
            seen.note("gate waited \(gated.waited)")
            return ProbeRequest(gate: "g\(gated.value)", value: gated.value)
        } validate: { _, resolved -> FlowVerdict<Void> in
            .accept(())
        } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, phase in
            seen.note("drain at \(phase.flowName), before the join: \(phase < .join)")
            return .refused(ProbeRefusal.landShuttingDown)
        }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, phase, error in
            seen.note("failure at \(phase.flowName)")
            return .failed(error)
        }
        .holds("reservation")
        .end()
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
    @Test("A phase enum is ordered as declared, and a case's name is its link's")
    func phaseOrder() {
        #expect(JoinLink.intake < .takeover)
        #expect(JoinLink.takeover < .join)
        #expect(!(JoinLink.join < .intake))
        #expect(JoinLink.allCases.map(\.flowIndex) == [0, 1, 2])
        #expect(JoinLink.takeover.flowName == "takeover")
    }

    @Test("The chain lowers to the engine's definition: the links in order under their phases' names, the commit link, the holds")
    func lowering() {
        let flow = typedJoin()
        #expect(flow.name == "JoinLink")
        #expect(flow.links.count == 3)
        guard flow.links.count == 3 else { return }
        if case .validate(let name, let supersedes, let takesHold, _) = flow.links[0] {
            #expect(name == "intake")
            #expect(supersedes == nil)
            #expect(takesHold == "reservation")
        } else {
            Issue.record("link 0 isn't a validate link")
        }
        if case .gate(let name, let maxRuns, _) = flow.links[1] {
            #expect(name == "takeover")
            #expect(maxRuns == 2)
        } else {
            Issue.record("link 1 isn't a gate")
        }
        if case .prepare(let name, let deadline, let runsIn, _, _) = flow.links[2] {
            #expect(name == "join")
            #expect(deadline == nil)
            #expect(runsIn == .completion)
        } else {
            Issue.record("link 2 isn't a prepare link")
        }
        #expect(flow.commitLink == 2)
        #expect(flow.holds == ["reservation"])
        #expect(flow.kind == .flow)
    }

    @Test("A link's phase check: every case names one link, in order")
    func phaseCheck() {
        #expect(flowPhaseError([JoinLink.intake, .takeover, .join], flow: "join") == nil)
        #expect(flowPhaseError([JoinLink.intake, .join], flow: "join") != nil, "a phase with no link passed")
        #expect(flowPhaseError([JoinLink.intake, .join, .takeover], flow: "join") != nil, "links out of the declared order passed")
        #expect(flowPhaseError([JoinLink.intake, .takeover, .join, .join], flow: "join") != nil, "a phase naming two links passed")
        let message = flowPhaseError([TwoLink.second], flow: "two") ?? ""
        #expect(message.contains("second") && message.contains("first"), "\(message)")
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

    @Test("An exit gets the phase the instance stopped at: a drain while the gate waits answers from onDrain with .takeover")
    func exitGetsThePhase() async {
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
}
