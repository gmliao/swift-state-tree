// `@testable`: the cases set the core's deciding probe (`Runtime.flowDecidingProbe`).
import Foundation
@testable import SwiftStateTurns
import Testing

// #1239, §3.4's tripwire: nothing between a link's `validate` and `apply` files a request, arms
// a timer, registers a barrier wait, queues an input or leaves the step. Each trap is a debug
// build's and runs in a child process. A file of its own: its probe hands the engine an
// `inout Turn`, which makes this a machine's file for the turns lint (no tasks here).

#if DEBUG
func tripwireInt(_ value: any FlowValue) -> Int { value as! Int }

let tripwireDecision = FlowDecision<FlowProbeMachine>(
    validate: { _, value in .accept(value) },
    apply: { model, value, _ in model.committed.append(tripwireInt(value)); return value })

/// A flow whose only link is a `.validate`: the begin's step decides.
private let validating = FlowDefinition<FlowProbeMachine>(
    name: "validating", links: [.validate("insert", supersedes: nil, acquires: nil, decision: tripwireDecision)],
    commitLink: 0, kind: .flow,
    onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
    onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
    onCancelled: { _, _ in .failed(CancellationError()) },
    onFailure: { _, _, error in .failed(error) })

/// A flow whose only link is a `.prepare`: its result's step decides.
private let preparing = FlowDefinition<FlowProbeMachine>(
    name: "preparing", links: [.prepare(
        "join", deadline: nil, runsIn: .completion,
        prepare: { _, value in ProbeRequest(gate: "g", value: tripwireInt(value)) },
        run: { ask, _ in (ask as! ProbeRequest).value },
        decision: tripwireDecision)],
    commitLink: 0, kind: .flow,
    onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
    onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
    onCancelled: { _, _ in .failed(CancellationError()) },
    onFailure: { _, _, error in .failed(error) })

/// Begins `definition` with the deciding probe armed: the engine makes `act` inside the
/// decision, after an accepting `validate` and before `apply` (`FlowDecision.run`'s `between`),
/// so each case pins the boundary itself. A mutation from `FLOW_PROBE_MUTANT` joins `mutations`.
private func decideWith(_ definition: FlowDefinition<FlowProbeMachine>, mutations: FlowMutations = [],
                        _ act: @escaping @Sendable (inout Turn<FlowProbeMachine>) -> Void) async {
    let actor = FlowProbeActor([definition], mutations: mutations.union(FlowProbeActor.mutationsFromEnvironment))
    await actor.send(.hostStep { _, turn in
        turn.start(.land)
        turn.core.rt.flowDecidingProbe = act
    })
    _ = try? await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel)
}

private func stderr(_ result: ExitTest.Result?) -> String {
    String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
}

@Suite("#1239: the deciding tripwire", .timeLimit(.minutes(2)))
struct FlowDecidingTripwireTests {
    // MARK: deciding (§3.4): nothing between a link's validate and apply

    @Test("Deciding, on a .validate link: filing a request between validate and apply stops the process")
    func aRequestWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating) { turn in _ = turn.request(.hostNil("probe"), for: .land) }
        }
        #expect(stderr(result).contains("filing a request between a link's validate and apply"), "\(stderr(result))")
    }

    @Test("Deciding, on a .validate link: arming a timer stops the process")
    func aTimerWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating) { turn in turn.timer(at: TurnInstant(nanoseconds: 1), for: .land, .noop) }
        }
        #expect(stderr(result).contains("arming a timer between"), "\(stderr(result))")
    }

    @Test("Deciding, on a .validate link: registering a barrier wait stops the process")
    func aWaitWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating) { turn in
                _ = turn.wait(turn.input!, on: "probe", holding: .flow(FlowInstanceID(raw: 99)))
            }
        }
        #expect(stderr(result).contains("registering a barrier wait between"), "\(stderr(result))")
    }

    @Test("Deciding, on a .validate link: queueing an input stops the process")
    func aQueueWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating) { turn in _ = turn.queue(.noop, behind: .land) }
        }
        #expect(stderr(result).contains("queueing an input between"), "\(stderr(result))")
    }

    @Test("Deciding, on a .validate link: starting untracked work stops the process")
    func untrackedWorkWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating) { turn in turn.run(.hostNil("probe")) }
        }
        #expect(stderr(result).contains("starting untracked work between"), "\(stderr(result))")
    }

    @Test("Deciding, on a .prepare link (its result's step): filing a request stops the process")
    func aRequestWhilePrepareDecides() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(preparing) { turn in _ = turn.request(.hostNil("probe"), for: .land) }
        }
        #expect(stderr(result).contains("filing a request between a link's validate and apply"), "\(stderr(result))")
    }

    @Test("Deciding left set (the mutation decidingLeftSet): the step's end stops the process")
    func leavingTheStepWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating, mutations: .decidingLeftSet) { _ in }
        }
        #expect(stderr(result).contains("leaving the step between"), "\(stderr(result))")
    }

    @Test("Deciding, on a .validate link: signalling a flow (#1637 PR 1b-2, T14) stops the process")
    func aSignalWhileDeciding() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            await decideWith(validating) { turn in
                // The entry checks the tripwire before it reads any instance.
                var host = FlowProbeMachine(rules: .all, mutations: [])
                host.flowSignal(FlowInstanceID(raw: 1), 1, &turn)
            }
        }
        #expect(stderr(result).contains("signalling a flow between"), "\(stderr(result))")
    }

    @Test("Control: with no act between them, a decision commits and the flag is clear after")
    func aDecisionWithNoAct() async throws {
        let actor = FlowProbeActor([validating])
        let value = try await actor.sendAndWait(.begin(definition: 0, value: 1), cancellation: .ignoresCancel)
        #expect(value == 1)
        #expect(await actor.committed == [1])
    }
}
#endif
