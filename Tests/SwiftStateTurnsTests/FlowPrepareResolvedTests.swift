import Foundation
@testable import SwiftStateTurns
import Testing

// #1424: a request link's `prepare` may know, in the turn, the value its request would have
// brought back. It files no request and runs no worker, and the link's validate and apply still
// run on that value: in this entry for a `.completion` link, in the land's input turn for an
// `.inputTurn` link. The decision reads the model and the carried value alone, so replay makes
// the same one and it has no record entry.

/// What the workers and the link's decision ran, in order.
private final class Runs: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ entry: String) { lock.withLock { values.append(entry) } }
    var all: [String] { lock.withLock { values } }
}

private func call(_ actor: FlowProbeActor, _ value: Int) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: 0, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

/// Waits (bounded) until `condition` holds of the actor's flow table.
private func waitUntil(_ actor: FlowProbeActor, _ condition: @Sendable (FlowTable<FlowProbeMachine>) -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if condition(await actor.flows) { return true }
        await Task.yield() // wall-clock: the flow table has no event to await; bounded, and a passing run leaves at once
    }
    return false
}

/// One link that resolves in the turn for a value under 100 and asks for the others. It adds 1 in
/// its worker; its validate refuses a value of 13 (the resolved one, or the worker's), and its apply
/// adds 10. A value of 7 is resolved in the turn as 70.
private func oneLink(_ runs: Runs, runsIn: FlowRunsIn, passingOn: (@Sendable (FlowProbeMachine, Int) -> Int?)? = nil) -> FlowDefinition<FlowProbeMachine> {
    let resolve: @Sendable (FlowProbeMachine, Int) -> Int? = { _, value in value == 7 ? 70 : (value == 13 ? 13 : nil) }
    let validate: @Sendable (FlowProbeMachine, Int) -> FlowVerdict<Void> = { _, resolved in
        runs.note("validate \(resolved)")
        return resolved == 13 ? .refuse(ProbeRefusal.refused(13)) : .accept(())
    }
    let apply: @Sendable (inout FlowProbeMachine, Int, Void) -> Int = { _, resolved, _ in
        runs.note("apply \(resolved)")
        return resolved + 10
    }
    if let passingOn {
        return FlowProbeMachine.flow("Resolved", call: Int.self)
            .prepare("link", resolving: Int.self, yields: Int.self, passingOn: passingOn, resolvedInTurn: resolve, runsIn: runsIn) { _, value in value
            } run: { ask, _ in
                runs.note("worker \(ask)")
                return ask + 1
            } validate: { host, resolved in validate(host, resolved) } apply: { host, resolved, plan in apply(&host, resolved, plan) }
            .apply("write", yields: Int.self) { model, value in
                model.committed.append(value)
                return value
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in
                runs.note("failure")
                return .failed(error)
            }
            .end().definition
    }
    return FlowProbeMachine.flow("Resolved", call: Int.self)
        .prepare("link", resolving: Int.self, yields: Int.self, resolvedInTurn: resolve, runsIn: runsIn) { _, value in value
        } run: { ask, _ in
            runs.note("worker \(ask)")
            return ask + 1
        } validate: { host, resolved in validate(host, resolved) } apply: { host, resolved, plan in apply(&host, resolved, plan) }
        .apply("write", yields: Int.self) { model, value in
            model.committed.append(value)
            return value
        }
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in
            runs.note("failure")
            return .failed(error)
        }
        .end().definition
}

@Suite("#1424: a request link's prepare may resolve its value in the turn", .timeLimit(.minutes(2)))
struct FlowPrepareResolvedTests {
    @Test("R1: a .completion link that resolves in the turn files no request, runs no worker, and decides in the same entry")
    func completionDecidesInTheEntry() async {
        let runs = Runs()
        let actor = FlowProbeActor([oneLink(runs, runsIn: .completion)], fixture: Fixture())
        // 7 resolves as 70: validate and apply run on it, and the next link writes 80.
        #expect(await answer(call(actor, 7)) == "success 80")
        #expect(runs.all == ["validate 70", "apply 70"], "\(runs.all)")
        #expect(await actor.flows.nextFiling == 0, "a request was filed for a value known in the turn")
        #expect(await actor.turnStats.openRequests == 0)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.read { $0.committed } == [80])
        await actor.send(.end)
    }

    @Test("R1: a link that doesn't resolve in the turn asks as before: its worker runs, then its decision")
    func completionAsksWhenItMust() async {
        let runs = Runs()
        let actor = FlowProbeActor([oneLink(runs, runsIn: .completion)], fixture: Fixture())
        #expect(await answer(call(actor, 5)) == "success 16")
        #expect(runs.all == ["worker 5", "validate 6", "apply 6"], "\(runs.all)")
        #expect(await actor.flows.nextFiling == 1)
        await actor.send(.end)
    }

    @Test("R1: a refusing validate ends the instance in the same entry, through onFailure's refusal path, with nothing filed")
    func completionRefusalEndsTheInstance() async {
        let runs = Runs()
        let actor = FlowProbeActor([oneLink(runs, runsIn: .completion)], fixture: Fixture())
        #expect(await answer(call(actor, 13)) == outcome(.failure(ProbeRefusal.refused(13))))
        #expect(runs.all == ["validate 13", "failure"], "\(runs.all)")
        #expect(await actor.flows.nextFiling == 0)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.read { $0.committed }.isEmpty)
        await actor.send(.end)
    }

    @Test("R2: an .inputTurn link that resolves in the turn files no request and appends one input turn; its decision runs in that turn")
    func inputTurnDecidesInItsTurn() async {
        let runs = Runs()
        let actor = FlowProbeActor([oneLink(runs, runsIn: .inputTurn)], fixture: Fixture())
        let task = call(actor, 7)
        guard await waitUntil(actor, { $0.inputTurns.count == 1 }) else {
            Issue.record("the input turn was never appended")
            return
        }
        // Appended, not decided: the land's input turn takes it.
        #expect(runs.all.isEmpty, "the decision ran before the land's input turn: \(runs.all)")
        #expect(await actor.flows.nextFiling == 0, "a request was filed for a value known in the turn")
        #expect(await actor.read { $0.committed }.isEmpty)
        await actor.send(.tick)
        #expect(await answer(task) == "success 80")
        #expect(runs.all == ["validate 70", "apply 70"], "\(runs.all)")
        #expect(await actor.flows.inputTurns.isEmpty)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.read { $0.committed } == [80])
        await actor.send(.end)
    }

    @Test("R2: an .inputTurn link that resolves in the turn is decided in the land's input order, after an input appended before it")
    func inputTurnKeepsItsPlace() async {
        let runs = Runs()
        let actor = FlowProbeActor([oneLink(runs, runsIn: .inputTurn)], fixture: Fixture())
        let first = call(actor, 7)
        guard await waitUntil(actor, { $0.inputTurns.count == 1 }) else { return }
        let second = call(actor, 13)
        guard await waitUntil(actor, { $0.inputTurns.count == 2 }) else { return }
        await actor.send(.tick)
        #expect(await answer(first) == "success 80")
        #expect(await answer(second) == outcome(.failure(ProbeRefusal.refused(13))))
        #expect(runs.all == ["validate 70", "apply 70", "validate 13", "failure"], "\(runs.all)")
        await actor.send(.end)
    }

    @Test("R3: a link with both closures: passingOn wins when both return a value")
    func passingOnWinsOverResolvedInTurn() async {
        let runs = Runs()
        // 7: both decide; passingOn gives 3, which the next link writes, and no validate or apply runs.
        let actor = FlowProbeActor([oneLink(runs, runsIn: .completion, passingOn: { _, value in value == 7 ? 3 : nil })], fixture: Fixture())
        #expect(await answer(call(actor, 7)) == "success 3")
        #expect(runs.all.isEmpty, "\(runs.all)")
        // 13: only resolvedInTurn decides, so the link's decision still runs.
        #expect(await answer(call(actor, 13)) == outcome(.failure(ProbeRefusal.refused(13))))
        #expect(await actor.flows.nextFiling == 0)
        await actor.send(.end)
    }

    @Test("U9: a hand-built link that resolves a value of another type than its input ends the instance with the framework's answer, before validate runs", arguments: [FlowRunsIn.completion, .inputTurn])
    func resolvedValueMismatch(_ runsIn: FlowRunsIn) async {
        let runs = Runs()
        let typed = oneLink(runs, runsIn: runsIn)
        // The builder can't spell this one: a typed link resolves its own input type.
        let wrong: FlowLink<FlowProbeMachine> = .prepare(
            "link", deadline: nil, runsIn: runsIn,
            files: { _, _, _ in .resolved("seventy") },
            run: { ask, _ in ask },
            decision: FlowDecision(
                input: Int.self, mismatch: { "\(type(of: $0))" },
                validate: { _, _ -> FlowVerdict<Void> in
                    runs.note("validate")
                    return .accept(())
                },
                apply: { _, resolved, _ -> Int in
                    runs.note("apply")
                    return resolved
                }))
        let definition = FlowDefinition<FlowProbeMachine>(
            name: "ResolvedMismatch", links: [wrong] + typed.links.dropFirst(), call: typed.call, hasCaller: typed.hasCaller,
            refusesDuringDrain: typed.refusesDuringDrain, commitLink: typed.commitLink,
            onDrain: typed.onDrain, onSuperseded: typed.onSuperseded, onCancelled: typed.onCancelled, onFailure: typed.onFailure)
        let actor = FlowProbeActor([definition], fixture: Fixture())
        #expect(await answer(call(actor, 7)) == "\(FlowError.mismatch(link: 0, expected: "Int", got: "String"))")
        #expect(runs.all.isEmpty, "\(runs.all)")
        #expect(await actor.flows.mismatches == 1)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.nextFiling == 0)
        await actor.send(.end)
    }

    /// The builder gives a commit link no `resolvedInTurn`, because its decision is the commit and a
    /// commit is never decided inside the link before it. A hand-built one that resolves stops the
    /// process by name (the same stop #1417 gives `.passOn`).
    @Test("R6: a hand-built commit link that resolves in the turn stops the process")
    func commitLinkThatResolvesStopsTheProcess() async {
        await #expect(processExitsWith: .failure) {
            let link: FlowLink<FlowProbeMachine> = .prepare(
                "commit", deadline: nil, runsIn: .completion,
                files: { _, _, _ in .resolved(5) },
                run: { ask, _ in ask },
                decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
            let definition = FlowDefinition<FlowProbeMachine>(
                name: "ResolvedCommit", links: [link], commitLink: 0,
                onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
                onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
                onCancelled: { _, _ in .failed(CancellationError()) },
                onFailure: { _, _, error in .failed(error) })
            let actor = FlowProbeActor([definition], fixture: Fixture())
            _ = await answer(call(actor, 5))
        }
    }

    /// The hand-built join shape (an intake with a reservation, a link that resolves in the turn,
    /// the commit link). `onIntake` runs inside the intake's apply: a test's stand-in for a cancel
    /// that lands from another thread in the middle of the segment.
    private func joinShape(_ runs: Runs, runsIn: FlowRunsIn, onIntake: @escaping @Sendable () -> Void) -> FlowDefinition<FlowProbeMachine> {
        let intake: FlowLink<FlowProbeMachine> = .validate(
            "intake", supersedes: nil, acquires: "reservation",
            decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
                model.reservations += 1
                onIntake()
                return value
            }))
        let resolve: FlowLink<FlowProbeMachine> = .prepare(
            "resolve", deadline: nil, runsIn: runsIn,
            files: { _, _, _ in .resolved(7) },
            run: { ask, _ in ask },
            decision: FlowDecision(
                validate: { _, value in
                    runs.note("validate")
                    return .accept(value)
                },
                apply: { _, value, _ in
                    runs.note("apply")
                    return value
                }))
        let commit: FlowLink<FlowProbeMachine> = .validate(
            "insert", supersedes: nil, acquires: nil,
            decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { model, value, _ in
                model.committed.append((value as? Int) ?? -1)
                return value
            }))
        return FlowDefinition<FlowProbeMachine>(
            name: "ResolvedJoin", links: [intake, resolve, commit], commitLink: 2, acquires: ["reservation"],
            onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
            onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
            onCancelled: { _, _ in .failed(CancellationError()) },
            onFailure: { _, _, error in .failed(error) })
    }

    @Test("S1: a cancel that lands mid-segment ends a link that resolves in the turn cancelled, before its decision; no input turn is appended and the reservation is released in that entry", arguments: [FlowRunsIn.completion, .inputTurn])
    func cancelInTheSegmentEndsTheInstance(_ runsIn: FlowRunsIn) async {
        let runs = Runs()
        let board = ProbeBoard()
        let actor = FlowProbeActor([joinShape(runs, runsIn: runsIn, onIntake: { board.cancelEveryone() })], fixture: Fixture(), board: board)
        // No tick is stepped: the answer comes from the begin's own seam.
        #expect(await answer(call(actor, 3)) == "cancelled")
        #expect(runs.all.isEmpty, "\(runs.all)")
        #expect(await actor.reservations == 0)
        #expect(await actor.read { $0.pendingLand }.isEmpty, "an input turn was appended for a cancelled call")
        #expect(await actor.read { $0.committed }.isEmpty)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.flows.nextFiling == 0)
        await actor.send(.end)
    }

    @Test("S2: a caller that cancels after its input turn was appended is refused at the input turn: no decision runs, nothing is committed, the reservation is released")
    func cancelBeforeTheInputTurnIsRefused() async {
        let runs = Runs()
        let board = ProbeBoard()
        let actor = FlowProbeActor([joinShape(runs, runsIn: .inputTurn, onIntake: {})], fixture: Fixture(), board: board)
        let task = call(actor, 3)
        guard await waitUntil(actor, { !$0.records.isEmpty }) else {
            Issue.record("the call never began")
            return
        }
        #expect(await actor.read { $0.pendingLand }.count == 1, "the input turn was not appended")
        guard let caller = await actor.flows.records.first?.value.caller else {
            Issue.record("the instance has no caller")
            return
        }
        board.cancel(caller)
        await actor.send(.tick)
        #expect(await answer(task) == "cancelled")
        #expect(runs.all.isEmpty, "\(runs.all)")
        #expect(await actor.reservations == 0)
        #expect(await actor.read { $0.committed }.isEmpty)
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }

    @Test("R8: the seam a result would have met runs when a link resolves in the turn: on a draining land an .inputTurn link is answered the drain at once, before any input turn", arguments: [FlowRunsIn.completion, .inputTurn])
    func drainSeamRunsAtOnce(_ runsIn: FlowRunsIn) async {
        let runs = Runs()
        let definition = FlowProbeMachine.flow("ResolvedDrain", call: Int.self)
            .prepare("link", resolving: Int.self, yields: Int.self, resolvedInTurn: { _, value in value }, runsIn: runsIn) { _, value in value
            } run: { ask, _ in ask } validate: { _, resolved -> FlowVerdict<Void> in
                runs.note("validate")
                return .accept(())
            } apply: { _, resolved, _ in resolved }
            .onDrain { _, label in
                runs.note("drain")
                return .refused(ProbeRefusal.landShuttingDown)
            }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .runsDuringDrain(.begin)
            .end().definition
        let actor = FlowProbeActor([definition], fixture: Fixture())
        await actor.send(.drain)
        // No tick is stepped: the answer comes from the begin's own seam.
        #expect(await answer(call(actor, 3)) == outcome(.failure(ProbeRefusal.landShuttingDown)))
        #expect(runs.all == ["drain"], "\(runs.all)")
        #expect(await actor.flows.inputTurns.isEmpty, "an input turn was appended on a draining land")
        #expect(await actor.flows.isEmpty)
        await actor.send(.end)
    }
}
