import Foundation
import SwiftStateTree
@testable import SwiftStateTurns
import Testing

// #1683: a link opened in the same segment as a link that set the drain or the caller's cancel
// runs its first body. The seams are read at the entry that woke the instance; only the
// generation is read per link (`advance`'s doc, plan
// `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md` §3.5). The same state set before a park
// is read by the resume's seam (the controls). Probe P1683; the signal case is
// `FlowSignalTests.openWithEmptyTailRunsTheNextLink`.

enum SameSegmentNext: String, CaseIterable, Sendable { case apply, validate, gate, step }
enum SameSegmentState: String, CaseIterable, Sendable { case drain, cancel }

private func ended<Carried>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, FlowCallerWaits<FlowProbeMachine>, FlowNoSignals>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

private func set(_ state: SameSegmentState, _ board: ProbeBoard, _ model: inout FlowProbeMachine) {
    switch state {
    case .drain: model.draining = true
    case .cancel: board.cancelEveryone()
    }
    model.log.append("set \(state)")
}

/// Link 0 sets `state`; link 1, of kind `next`, notes that it ran and the flow ends with 2.
private func sameSegment(_ next: SameSegmentNext, _ state: SameSegmentState, _ board: ProbeBoard) -> FlowDefinition<FlowProbeMachine> {
    let first = FlowProbeMachine.flow("P", call: Int.self)
        .apply("set", yields: Int.self) { model, value in
            set(state, board, &model)
            return value
        }
    switch next {
    case .apply:
        return ended(first.apply("next", yields: Int.self) { model, value in
            model.log.append("next ran")
            return value + 1
        })
    case .validate:
        return ended(first.validate("next", yields: Int.self) { _, _ -> FlowVerdict<Int> in .accept(1) } apply: { model, value, plan in
            model.log.append("next ran")
            return value + plan
        })
    case .gate:
        return ended(first.gate("next", yields: Int.self, maxRuns: 1) { _, value, _ in .open(value + 1) }
            .apply("after", yields: Int.self) { model, gated in
                model.log.append("next ran")
                return gated.value
            })
    case .step:
        return ended(first.step("next", yields: Int.self) { model, _, _, wake, _ in
            _ = consume wake
            model.log.append("next ran")
            return .exit(.done(2))
        })
    }
}

/// Link 0 sets `state`, then the flow parks at a gate; the release's resume reads it.
private func parked(_ state: SameSegmentState, _ board: ProbeBoard) -> FlowDefinition<FlowProbeMachine> {
    ended(FlowProbeMachine.flow("P", call: Int.self)
        .apply("set", yields: Int.self) { model, value in
            set(state, board, &model)
            return value
        }
        .gate("park", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("k") : .open(value) }
        .apply("after", yields: Int.self) { model, gated in
            model.log.append("next ran")
            return gated.value
        })
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

@Suite("#1683: links opened in one segment share its entry's seams", .timeLimit(.minutes(2)))
struct FlowSameSegmentTests {
    @Test("A link opened in the segment that set the drain or the cancel runs its first body; the flow completes",
          arguments: SameSegmentNext.allCases, SameSegmentState.allCases)
    func nextLinkRuns(_ next: SameSegmentNext, _ state: SameSegmentState) async {
        let board = ProbeBoard()
        let actor = FlowProbeActor([sameSegment(next, state, board)], board: board)
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        #expect(await answer(task) == "success 2", "\(next) after \(state)")
        #expect(await actor.read { $0.log } == ["set \(state)", "next ran"], "\(next) after \(state)")
        #if DEBUG
        #expect(await actor.read { $0.flows.exitLog } == ["f1 done"])
        #endif
    }

    @Test("Control: the same state set before a park is read by the resume's seam, and the next link doesn't run",
          arguments: SameSegmentState.allCases)
    func resumeReadsIt(_ state: SameSegmentState) async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([parked(state, board)], fixture: fixture, board: board)
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        guard await fixture.reach("barrier wait #1") else {
            Issue.record("no park")
            return
        }
        await actor.send(.release("k"))
        let expected = state == .drain ? "\(ProbeRefusal.landShuttingDown)" : "cancelled"
        #expect(await answer(task) == expected)
        #expect(await actor.read { $0.log } == ["set \(state)"])
        #if DEBUG
        #expect(await actor.read { $0.flows.exitLog } == [state == .drain ? "f1 drain" : "f1 cancelled"])
        #endif
    }
}
