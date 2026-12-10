import Foundation
// `@testable`: the cases read the engine's records.
@testable import SwiftStateTurns
import Testing

// #1291: a gate's wait until an absolute instant (`FlowGate.wait(_:until:)`, the erased
// `.waitUntil`). A gate's `.wait(_:timeout:)` takes a fresh budget at each park, so a gate that
// re-parks after a release stretches its caller's deadline; `.waitUntil` keeps the instant.

private func int(_ value: any FlowValue) -> Int { value as! Int }

/// The gate parks on "k" until the instant its call names in whole seconds, at every run; with
/// `budget`, for that many seconds from each park instead (the contrast case).
private func parking(budget: Bool) -> FlowLink<FlowProbeMachine> {
    .gate("park", maxRuns: 8) { _, value, _ in
        budget ? .wait("k", timeout: .seconds(Int64(int(value))))
            : .waitUntil("k", until: TurnInstant(nanoseconds: Int64(int(value)) * 1_000_000_000))
    }
}

private func definition(budget: Bool) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition(
        name: "until", links: [parking(budget: budget)], commitLink: 0, kind: .flow,
        onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
        onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
        onCancelled: { _, _ in .failed(CancellationError()) },
        onFailure: { _, _, error in .failed(error) })
}

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

private func parkedDeadline(_ actor: FlowProbeActor) async -> Int64? {
    await actor.flows.records.values.first?.waitDeadline?.nanoseconds
}

@Suite("#1291: a gate's wait until an absolute instant", .timeLimit(.minutes(1)))
struct FlowWaitUntilTests {
    @Test("A re-park keeps the instant: released at 3 s, the gate parks again until 5 s and ends there")
    func reparkKeepsTheInstant() async {
        let actor = FlowProbeActor([definition(budget: false)])
        let task = call(actor, 5)
        await actor.fixture.wait("sleeping deadline 5 #1")
        #expect(await parkedDeadline(actor) == 5_000_000_000)
        actor.clock.set(seconds: 3)
        await actor.send(.release("k"))
        // The re-park files the same instant; the core sleeps until it again or still.
        let reparked = await parkedDeadline(actor)
        #expect(reparked == 5_000_000_000, "the re-park took another deadline")
        // Past any re-park's deadline when it took another, so the call still answers.
        actor.clock.advance(to: reparked == 5_000_000_000 ? 5 : 100)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
    }

    @Test("The contrast: a budget wait re-parked at 3 s takes a fresh 5 s budget (8 s)")
    func budgetReparkRestarts() async {
        let actor = FlowProbeActor([definition(budget: true)])
        let task = call(actor, 5)
        await actor.fixture.wait("sleeping deadline 5 #1")
        actor.clock.set(seconds: 3)
        await actor.send(.release("k"))
        #expect(await parkedDeadline(actor) == 8_000_000_000)
        actor.clock.advance(to: 8)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
    }

    @Test("D27: an absolute wait takes the batch's clock sample before the check; the commit reads no clock")
    func untilSamplesBeforeTheCheck() async {
        let actor = FlowProbeActor([definition(budget: false)])
        let task = call(actor, 5)
        await actor.fixture.wait("sleeping deadline 5 #1")
        #expect(await actor.flows.commitClockReads == 0, "the absolute wait's filing read the clock in the commit")
        actor.clock.advance(to: 5)
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
    }

    @Test("An instant already passed when the wait is filed expires it in that batch")
    func passedInstantExpiresAtFiling() async {
        let actor = FlowProbeActor([definition(budget: false)])
        actor.clock.set(seconds: 10)
        let task = call(actor, 5)
        // No clock move answers it: under the hang bound, a wait parked past its instant fails.
        #expect(await answer(task) == "\(FlowError.deadline(link: 0))")
        #expect(await actor.flows.records.isEmpty)
    }
}
