import Foundation
import SwiftStateTree
@testable import SwiftStateTurns
import Testing

// Probe for #1683 (not for merge): a link opened in the same segment as a link that set the
// drain or the caller's cancel: does its first body run? Control: the same state set before a
// park is read by the resume's seam.

enum Probe1683Next: String, CaseIterable, Sendable { case apply, validate, gate, step }
enum Probe1683Set: String, CaseIterable, Sendable { case drain, cancel }

private func ended<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowNoSignals>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

private func sets(_ state: Probe1683Set, _ board: ProbeBoard, _ model: inout FlowProbeMachine) {
    switch state {
    case .drain: model.draining = true
    case .cancel: board.cancelEveryone()
    }
}

private func definition(_ next: Probe1683Next, _ state: Probe1683Set, _ board: ProbeBoard) -> FlowDefinition<FlowProbeMachine> {
    let first = FlowProbeMachine.flow("P", call: Int.self)
        .apply("set", yields: Int.self) { model, value in
            sets(state, board, &model)
            model.log.append("set \(state)")
            return value
        }
    switch next {
    case .apply:
        return ended(first.apply("next", yields: Int.self) { model, value in model.log.append("next ran"); return value + 1 })
    case .validate:
        return ended(first.validate("next", yields: Int.self) { _, _ -> FlowVerdict<Int> in
            .accept(1)
        } apply: { model, value, plan in model.log.append("next ran"); return value + plan })
    case .gate:
        return ended(first.gate("next", yields: Int.self, maxRuns: 1) { _, value, _ in
            .open(value + 1)
        }.apply("after", yields: Int.self) { model, gated in model.log.append("next ran"); return gated.value })
    case .step:
        return ended(first.step("next", yields: Int.self) { model, _, _, wake, _ in
            _ = consume wake
            model.log.append("next ran")
            return .exit(.done(2))
        })
    }
}

/// The control: the state is set, then the flow parks at a gate; the release's resume seam reads it.
private func parked(_ state: Probe1683Set, _ board: ProbeBoard) -> FlowDefinition<FlowProbeMachine> {
    ended(FlowProbeMachine.flow("P", call: Int.self)
        .apply("set", yields: Int.self) { model, value in
            sets(state, board, &model)
            model.log.append("set \(state)")
            return value
        }
        .gate("park", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("k") : .open(value) }
        .apply("after", yields: Int.self) { model, gated in model.log.append("next ran"); return gated.value })
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

@Suite("probe #1683: a link opened in the same segment", .timeLimit(.minutes(2)))
struct Probe1683Tests {
    @Test("same segment", arguments: Probe1683Next.allCases, Probe1683Set.allCases)
    func sameSegment(_ next: Probe1683Next, _ state: Probe1683Set) async {
        let board = ProbeBoard()
        let actor = FlowProbeActor([definition(next, state, board)], board: board)
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        let result = await answer(task)
        let log = await actor.read { $0.log }
        #if DEBUG
        let exits = await actor.read { $0.flows.exitLog }
        #else
        let exits: [String] = []
        #endif
        print("P1683 same-segment next=\(next) set=\(state): answer=\(result) log=\(log) exits=\(exits)")
    }

    @Test("control: set, park, release", arguments: Probe1683Set.allCases)
    func control(_ state: Probe1683Set) async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([parked(state, board)], fixture: fixture, board: board)
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        guard await fixture.reach("barrier wait #1") else { print("P1683 control \(state): no park"); return }
        await actor.send(.release("k"))
        let result = await answer(task)
        let log = await actor.read { $0.log }
        #if DEBUG
        let exits = await actor.read { $0.flows.exitLog }
        #else
        let exits: [String] = []
        #endif
        print("P1683 control set=\(state): answer=\(result) log=\(log) exits=\(exits)")
    }
}
