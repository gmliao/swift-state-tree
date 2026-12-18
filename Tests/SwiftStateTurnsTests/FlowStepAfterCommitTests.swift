import Foundation
import SwiftStateTree
@testable import SwiftStateTurns
import Testing

// #1637 0c, C4 (plan `Notes/plans/2026-12-16-flow-engine-loops-and-signals.md` §3.5, §3.6): a
// step after a `.cancelContract` commit link is refused for every flow, not only for one that
// replies through its host. Row C-R7.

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

/// An `.apply` link, then a step: built with no commit link, so `end()` takes it.
private func applyThenStep() -> [FlowLink<FlowProbeMachine>] {
    ended(FlowProbeMachine.flow("S", call: Int.self)
        .apply("commit", yields: Int.self) { _, value in value }
        .step("after", yields: Int.self) { _, _, _, wake, _ in
            _ = consume wake
            return .exit(.done(8))
        }).links
}

/// `links` hand-built with `commitLink`, bypassing `end()`.
private func handBuilt(_ links: [FlowLink<FlowProbeMachine>], commitLink: Int?) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition<FlowProbeMachine>(
        name: "Hand", links: links, commitLink: commitLink,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) }, onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) })
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

@Suite("#1637 0c, C4: a step after a .cancelContract commit link is refused for every flow", .timeLimit(.minutes(2)))
struct FlowStepAfterCommitTests {
    static let refusal = "Hand: link 1 is a step after its commit link 0 (handler-principles rule 6: a step's rounds decide again on each wake)"

    @Test("C-R7, the predicate: buildRefusal names a step after the commit link of a flow that doesn't reply through its host")
    func predicate() {
        #expect(handBuilt(applyThenStep(), commitLink: 0).buildRefusal == Self.refusal)
        #expect(handBuilt(applyThenStep(), commitLink: 0).stepAfterCommitRefusal == Self.refusal)
        // A step at or before the commit link, or no commit link: no refusal.
        #expect(handBuilt(applyThenStep(), commitLink: 1).buildRefusal == nil)
        #expect(handBuilt(applyThenStep(), commitLink: nil).buildRefusal == nil)
    }

    @Test("C-R7, the begin: a hand-built definition with a step after its commit link answers refusedDefinition and runs no link")
    func beginRefuses() async {
        let actor = FlowProbeActor([handBuilt(applyThenStep(), commitLink: 0)])
        let task = Task { try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel) }
        #expect(await answer(task) == "\(FlowError.refusedDefinition(Self.refusal))")
        #expect(await actor.read { $0.flows.records.isEmpty })
        #expect(await actor.read { $0.flows.mismatches } == 1)
    }
}

@Suite("#1637 0c, C4: end() stops on a step after the commit link", .timeLimit(.minutes(2)))
struct FlowStepAfterCommitExitTests {
    @Test("C-R7: end() traps on a step after a .cancelContract commit link, naming it")
    func endTrapsOnAStepAfterTheCommit() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = FlowProbeMachine.flow("Late", call: Int.self)
                .apply("commit", yields: Int.self, commits: .cancelContract) { _, value in value }
                .step("after", yields: Int.self) { _, _, _, wake, _ in
                    _ = consume wake
                    return .exit(.done(8))
                }
                .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
                .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
                .onCancelled { _, _ in .failed(CancellationError()) }
                .onFailure { _, _, error in .failed(error) }
                .end()
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("Late: link 1 is a step after its commit link 0"), "\(stderr)")
    }
}
