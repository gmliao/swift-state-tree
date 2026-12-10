@testable import SwiftStateTurns
import Testing

// #1201: the engine's four debug string witnesses stop at `witnessCap` entries, as the seam
// witness does, so they don't grow with every finished instance of a long-running debug land.

private let reserve: FlowLink<FlowProbeMachine> = .validate(
    "reserve", supersedes: nil, acquires: "reservation",
    decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
        model.reservations += 1
        return value
    }))

private let insert: FlowLink<FlowProbeMachine> = .validate("insert", supersedes: nil, acquires: nil, decision: FlowDecision(
    validate: { _, value in .accept(value) },
    apply: { model, value, _ in model.committed.append(value as! Int); return value }))

#if DEBUG
private let witnessesAreBuilt = true
#else
private let witnessesAreBuilt = false
#endif

@Suite("#1201: the flow engine's debug witnesses are bounded", .timeLimit(.minutes(1)))
struct FlowWitnessCapTests {
    // The witnesses are DEBUG-only members: a release run reports the case skipped, not passed.
    @Test("More finished instances than the cap: each history stops at the cap and the rest are counted",
          .enabled(if: witnessesAreBuilt))
    func historiesStopAtTheCap() async throws {
        #if DEBUG
        let flow = FlowDefinition<FlowProbeMachine>(
            name: "sync", links: [reserve, insert], commitLink: 1, kind: .flow,
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
        let actor = FlowProbeActor([flow])
        let cap = FlowTable<FlowProbeMachine>.witnessCap
        let runs = cap + 44
        for value in 0..<runs {
            let result = try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel)
            #expect(result == value)
        }
        let flows = await actor.flows
        #expect(flows.records.isEmpty)
        // One exit line and one released hold per instance: each history keeps `cap` of `runs`.
        #expect(flows.exitLog.count == cap, "exitLog: \(flows.exitLog.count)")
        #expect(flows.acquiresReleased.count == cap, "acquiresReleased: \(flows.acquiresReleased.count)")
        #expect(flows.witnessDropped == 2 * (runs - cap), "dropped: \(flows.witnessDropped)")
        // The first lines are kept: a test that reads a short history reads it whole.
        #expect(flows.exitLog.first == "f1 done", "\(flows.exitLog.prefix(2))")
        await actor.send(.end)
        #endif
    }
}
