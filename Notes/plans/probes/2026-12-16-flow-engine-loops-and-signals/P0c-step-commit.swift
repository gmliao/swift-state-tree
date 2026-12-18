import Foundation
import SwiftStateTree
@testable import SwiftStateTurns
import Testing

// Probe for 0c (B3-1c): does flowEnd(skippingCommitted: true) end a step-flow instance after
// its round .first, today? Not for merge.

private final class Kept0c: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [FlowInstanceID] = []
    func set(_ ids: [FlowInstanceID]) { lock.withLock { stored = ids } }
    var ids: [FlowInstanceID] { lock.withLock { stored } }
}

private func ended0c<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

private func fenced0c<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .generation { model, _ in model.epoch }
        .end().definition
}

private func call0c(_ actor: FlowProbeActor) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
}

private func answer0c(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

private func endAll0c(_ actor: FlowProbeActor) async -> [FlowInstanceID] {
    let kept = Kept0c()
    await actor.send(.hostStep { model, turn in
        kept.set(model.flowEnd(where: { _, name in name == "S" }, skippingCommitted: true, &turn))
    })
    return kept.ids
}

@Suite("probe 0c: skippingCommitted on a step flow after .first", .timeLimit(.minutes(2)))
struct Probe0cTests {
    @Test("P0c-1: .first idles with no answer; flowEnd(skippingCommitted: true)")
    func idleUnanswered() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended0c(FlowProbeMachine.flow("S", call: Int.self)
            .step("s", yields: Int.self) { model, _, step, wake, answer in
                _ = consume wake
                _ = consume answer
                model.log.append("round")
                return .idle(timer: .rearm(step.now + .seconds(100)))
            })], fixture: fixture)
        let task = call0c(actor)
        guard await fixture.reach("sleeping deadline 100 #1") else { Issue.record("no park"); return }
        let kept = await endAll0c(actor)
        let live = await actor.read { !$0.flows.records.isEmpty }
        let result = await answer0c(task)
        print("P0c-1 kept=\(kept) live=\(live) answer=\(result)")
        await actor.send(.end)
    }

    @Test("P0c-2: .first answers the caller and idles; flowEnd(skippingCommitted: true)")
    func idleAnswered() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended0c(FlowProbeMachine.flow("S", call: Int.self)
            .step("s", yields: Int.self) { model, _, step, wake, answer in
                _ = consume wake
                guard let token = consume answer else { return .exit(.done(-1)) }
                return .idle(timer: .rearm(step.now + .seconds(100)), answer: token.reply(1))
            })], fixture: fixture)
        let task = call0c(actor)
        let result = await answer0c(task)
        guard await fixture.reach("sleeping deadline 100 #1") else { Issue.record("no park"); return }
        let kept = await endAll0c(actor)
        let live = await actor.read { !$0.flows.records.isEmpty }
        let exits = await actor.read { $0.flows.exitLog }
        print("P0c-2 answer=\(result) kept=\(kept) live=\(live) exits=\(exits)")
        await actor.send(.end)
    }

    @Test("P0c-3: .first waits on a key (no answer: .wait refuses one); flowEnd(skippingCommitted: true)")
    func waiting() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([ended0c(FlowProbeMachine.flow("S", call: Int.self)
            .step("s", yields: Int.self) { model, _, step, wake, answer in
                let kind = wake.kind
                _ = consume wake
                _ = consume answer
                model.log.append("\(kind)")
                if kind == .first { return .wait("k") }
                return .exit(.done(9))
            })], fixture: fixture)
        let task = call0c(actor)
        guard await fixture.reach("barrier wait #1") else { Issue.record("no wait"); return }
        let kept = await endAll0c(actor)
        let live = await actor.read { !$0.flows.records.isEmpty }
        let result = await answer0c(task)
        let waiters = await actor.barrierWaiters
        print("P0c-3 kept=\(kept) live=\(live) answer=\(result) waiters=\(waiters)")
        await actor.send(.end)
    }

    @Test("P0c-4: .first answers and idles, fenced by epoch; epoch moves, flowEndStale")
    func generationMoveDuringIdle() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([fenced0c(FlowProbeMachine.flow("S", call: Int.self)
            .step("s", yields: Int.self) { model, _, step, wake, answer in
                _ = consume wake
                guard let token = consume answer else { return .exit(.done(-1)) }
                return .idle(timer: .rearm(step.now + .seconds(100)), answer: token.reply(1))
            })], fixture: fixture)
        let task = call0c(actor)
        let result = await answer0c(task)
        guard await fixture.reach("sleeping deadline 100 #1") else { Issue.record("no park"); return }
        await actor.send(.hostStep { model, turn in
            model.epoch += 1
            model.flowEndStale(&turn)
        })
        let live = await actor.read { !$0.flows.records.isEmpty }
        let exits = await actor.read { $0.flows.exitLog }
        print("P0c-4 answer=\(result) live=\(live) exits=\(exits)")
        await actor.send(.end)
    }
}
