import Foundation
@testable import SwiftStateTurns
import Testing

// #1679: a flow body has no `Turn`, so a commit that retires a core key returns it in
// `endingKeys` (`FlowOwing`, `FlowApplied`, `FlowStepNext`). The engine stages the keys with the
// step's owes and ends each live one through `Turn.end` in the commit's step, after the final
// check and before the step's own filings; a settled or fail-stopped step drops them. A link that
// isn't the commit, or a key the engine owns (an instance's flow key), is refused.
//
// The host key here is the probe's `.land`: `.holdLand(gate)` starts it with a `.block(gate)`
// request in flight, so its end is seen both as the key's liveness and as the request's
// abandonment (`abandoned keyEnded`, a late result's scope ended).

/// The caller flow's four exits, then its definition.
private func ended<Carried, Waits>(_ flow: Flow<FlowProbeMachine, FlowCaller, Int, Carried, Waits, FlowNoSignals>)
    -> FlowDefinition<FlowProbeMachine> {
    flow
        .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

/// A flow whose commit ends `.land` and owes "ended"; `fails` fails the land in the apply, so
/// the step's final check fails.
private func endingLandFlow(fails: ProbeBoard? = nil, owes: [String] = ["ended"]) -> FlowDefinition<FlowProbeMachine> {
    ended(FlowProbeMachine.flow("EndsLand", call: Int.self)
        .apply("commit", yields: Int.self, commits: .cancelContract) { model, value in
            model.log.append("apply \(value)")
            fails?.fail("failed in the commit's apply")
            return FlowOwing(value, owes: owes, endingKeys: [.land])
        })
}

/// A step flow whose answering round ends `.land` and owes "ended" (a step round's ends, like
/// its owes, commit with its step; a step link is no commit link); `fails` fails the land in
/// that round, so the step's final check fails (#1733: the step-round path of rows a and c).
private func endingLandStep(fails: ProbeBoard? = nil) -> FlowDefinition<FlowProbeMachine> {
    ended(FlowProbeMachine.flow("StepEndsLand", call: Int.self)
        .step("answer", yields: Int.self) { model, _, step, _, answer in
            guard let token = consume answer else { return .exit(.done(0)) }
            model.log.append("round \(step.call as! Int)")
            fails?.fail("failed in the step's round")
            return .idle(answer: token.reply(step.call as! Int), owes: ["ended"]).ending([.land])
        })
}

/// A typed validate commit link (the `decide` path) whose apply ends `.land` and owes "ended";
/// `refuses` refuses it in the validate; `fails` fails the land in the apply, so the step's
/// final check fails (#1733 r4997260773).
private func endingLandValidate(refuses: Bool = false, fails: ProbeBoard? = nil) -> FlowDefinition<FlowProbeMachine> {
    ended(FlowProbeMachine.flow("ValidateEndsLand", call: Int.self)
        .validate("commit", yields: Int.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in
            refuses ? .refuse(ProbeRefusal.superseded) : .accept(())
        } apply: { model, value, _ in
            model.log.append("apply \(value)")
            fails?.fail("failed in the validate's apply")
            return FlowOwing(value, owes: ["ended"], endingKeys: [.land])
        })
}

/// `definition` hand-built again with no commit link, so its ending link is an ordinary one.
private func withoutCommitLink(_ definition: FlowDefinition<FlowProbeMachine>) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition(
        name: definition.name, links: definition.links, call: definition.call, hasCaller: definition.hasCaller,
        refusesDuringDrain: definition.refusesDuringDrain, commitLink: nil, kind: definition.kind,
        onDrain: definition.onDrain, onSuperseded: definition.onSuperseded,
        onCancelled: definition.onCancelled, onFailure: definition.onFailure)
}

private func call(_ actor: FlowProbeActor, _ value: Int, definition: Int = 0) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: definition, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

/// Whether `.land` is live, read in a host step of its own (no flow commits in it).
private func landIsLive(_ actor: FlowProbeActor) async -> Bool {
    await actor.send(.hostStep { model, turn in model.log.append("land live \(turn.isLive(.land))") })
    return await actor.read { $0.log.last } == "land live true"
}

@Suite("#1679: a flow commit ends core keys through endingKeys", .timeLimit(.minutes(2)))
struct FlowCommitEndingKeysTests {
    /// Row a (`endingKeysOneStepLate` kills it): the key is ended in the commit's own step, so
    /// a host step right after the caller's answer finds it ended.
    @Test("a: the commit's step ends the staged key")
    func endedInTheCommitStep() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([endingLandFlow()], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        #expect(await landIsLive(actor), "control: .land isn't live before the commit")
        #expect(await answer(call(actor, 5)) == "success 5")
        #expect(await !landIsLive(actor), "the commit's step left .land live")
        #expect(await actor.owedRun == ["ended"])
        fixture.open("g")
    }

    /// Row b: the key's request was in flight at the commit (a pending submission whose result
    /// comes later). Its end abandons the request with the key, so the late result finds its
    /// scope ended: the host sees `.keyEnded`, not the result.
    @Test("b: a request in flight under the ended key is abandoned with it; its late result finds the scope ended")
    func lateResultFindsTheScopeEnded() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([endingLandFlow()], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        #expect(await answer(call(actor, 5)) == "success 5")
        // The request closed with its key; its worker's result, once it returns, is late.
        fixture.open("g")
        #expect(await fixture.reach("late #1"), "the in-flight request's result wasn't late")
        #expect(fixture.count(of: "unblocked") == 0, "the request's result reached the host as current")
    }

    /// Row c (`endingKeysBeforeFinalCheck` kills it): the apply fails the land, so the step's
    /// final check fails and the step settles: its staged ends are dropped with its owes.
    @Test("c: a settled step (failed final check) drops its staged ends")
    func settledDropsTheEnds() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([endingLandFlow(fails: board)], fixture: fixture, board: board)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let result = await answer(call(actor, 5))
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await actor.read { $0.flows.settlements } == 1)
        #expect(await landIsLive(actor), "a settled step ended its staged key")
        #expect(await actor.owedRun == [])
        fixture.open("g")
    }

    /// Row c', fail-stop: the land's failure was recorded before the entry, so no link runs and
    /// nothing is staged; the key stays live.
    @Test("c': a fail-stopped step ends nothing")
    func failStoppedEndsNothing() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([endingLandFlow()], fixture: fixture, board: board)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        board.fail("failed before the entry")
        await actor.send(.check)
        let result = await answer(call(actor, 5))
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await landIsLive(actor), "a fail-stopped step ended a key")
        fixture.open("g")
    }

    /// Row d (`endingKeysOutsideCommitStaged` kills it): a hand-built definition whose ending
    /// link isn't the commit link. The engine refuses it before staging: the instance ends with
    /// `.endingKeysOutsideCommit`, its owes and ends are dropped, and the key stays live.
    @Test("d: a link that isn't the commit can't end keys")
    func outsideCommitRefused() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([withoutCommitLink(endingLandFlow(owes: []))], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let result = await answer(call(actor, 5))
        #expect(result == outcome(.failure(FlowError.endingKeysOutsideCommit(link: 0))), "\(result)")
        #expect(await landIsLive(actor), "a non-commit link's ends were applied")
        #expect(await actor.owedRun == [])
        fixture.open("g")
    }

    /// Row A1 (`endingKeysEngineKeyStaged` kills it): a commit names another instance's flow
    /// key. `Turn.end` would end the key alone and leave the record behind, so the engine
    /// refuses it: the committing instance fails with `.endingKeysEngineKey`, and the other
    /// instance keeps its key and still finishes.
    @Test("A1: a commit can't end a key the engine owns (an instance's flow key)")
    func engineKeyRefused() async {
        let fixture = Fixture()
        let parked = ended(FlowProbeMachine.flow("Parked", call: Int.self)
            .gate("park", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("k") : .open(value) }
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, gated in gated.value })
        let ending = ended(FlowProbeMachine.flow("EndsAFlowKey", call: Int.self)
            .apply("commit", yields: Int.self, commits: .cancelContract) { model, value in
                let other = model.flows.records.keys.sorted().first
                return FlowOwing(value, owes: [], endingKeys: other.map { [.flow($0)] } ?? [])
            })
        let actor = FlowProbeActor([parked, ending], fixture: fixture)
        let first = call(actor, 1, definition: 0)
        guard await fixture.reach("barrier wait #1") else { return }
        let id = await actor.read { $0.flows.records.keys.sorted().first }
        let result = await answer(call(actor, 2, definition: 1))
        #expect(result == outcome(.failure(FlowError.endingKeysEngineKey(link: 0))), "\(result)")
        await actor.send(.hostStep { model, turn in
            model.log.append("flow key live \(id.map { turn.isLive(.flow($0)) } ?? false)")
        })
        #expect(await actor.read { $0.log.last } == "flow key live true", "a commit ended another instance's flow key")
        await actor.send(.release("k"))
        #expect(await answer(first) == "success 1")
    }

    /// Review probe (#1733 Q1-A): a validate commit link (the `decide` path) whose ends name an
    /// engine-owned key. `.endingKeysEngineKey` is the framework's answer, so the caller gets it
    /// as is, not mapped through the flow's `onFailure`.
    @Test("Q1-A probe: decide's engine-key refusal is the framework's answer, not onFailure's")
    func decideEngineKeyIsFrameworkAnswer() async {
        let fixture = Fixture()
        let parked = ended(FlowProbeMachine.flow("Parked", call: Int.self)
            .gate("park", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("k") : .open(value) }
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, gated in gated.value })
        let ending = FlowProbeMachine.flow("ValidateEndsAFlowKey", call: Int.self)
            .validate("commit", yields: Int.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { model, value, _ in
                let other = model.flows.records.keys.sorted().first
                return FlowOwing(value, owes: [], endingKeys: other.map { [.flow($0)] } ?? [])
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            // Distinguishable: a refusal routed through onFailure answers `.superseded`.
            .onFailure { _, _, _ in .refused(ProbeRefusal.superseded) }
            .end().definition
        let actor = FlowProbeActor([parked, ending], fixture: fixture)
        let first = call(actor, 1, definition: 0)
        guard await fixture.reach("barrier wait #1") else { return }
        let result = await answer(call(actor, 2, definition: 1))
        #expect(result == outcome(.failure(FlowError.endingKeysEngineKey(link: 0))), "\(result)")
        await actor.send(.release("k"))
        #expect(await answer(first) == "success 1")
    }

    /// Row A2: the ends run before the commit's own filings, so the commit ends `.land` and the
    /// next link files its request on its own flow key in the same step; the filing stands.
    @Test("A2: a commit that ends a key still files its next link's request")
    func endsBeforeFilings() async {
        let fixture = Fixture()
        let flow = ended(FlowProbeMachine.flow("EndsThenFiles", call: Int.self)
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, value in
                FlowOwing(value, owes: [], endingKeys: [.land])
            }
            .prepare("after", resolving: Int.self, yields: Int.self) { _, value in ProbeRequest(gate: "after", value: value) }
            run: { ask, _ in ask.value + 1 }
            validate: { _, _ in .accept(()) } apply: { _, value, _ in value })
        let actor = FlowProbeActor([flow], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        #expect(await answer(call(actor, 5)) == "success 6", "the request the commit filed didn't run")
        #expect(await !landIsLive(actor))
        fixture.open("g")
    }

    /// Row A3: a host step emits for `.land` and begins a flow whose commit ends `.land`, in one
    /// step. The emit came first, while the key was live, so the output is delivered: the key's
    /// end doesn't recall an output already emitted. Pinned: delivered, none dropped.
    @Test("A3: an output emitted for a key before the same step's commit ends it is delivered")
    func emitThenEndInOneStep() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([endingLandFlow()], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let droppedBefore = await actor.turnStats.droppedOutputs
        let begun = Task { try await actor.sendAndWait(.emitThenBegin(output: 9, definition: 0, value: 5), cancellation: .ignoresCancel) }
        #expect(await answer(begun) == "success 5")
        #expect(await !landIsLive(actor), "control: the commit didn't end .land")
        #expect(await actor.flushedOutputs.contains(9), "the output emitted before the end was dropped")
        #expect(await actor.turnStats.droppedOutputs == droppedBefore)
        fixture.open("g")
    }

    /// #1733 nit: one commit names `.land` twice, in one commit's loop: one key ended, its
    /// in-flight request abandoned once, the caller answered, no trap. The loop's `isLive` skip
    /// is not observable here: a second `Turn.end` of a key already ended in the same step
    /// changes nothing (its mutant is equivalent).
    @Test("One commit naming the same key twice ends it once")
    func sameKeyTwiceInOneCommit() async {
        let fixture = Fixture()
        let flow = ended(FlowProbeMachine.flow("EndsTwice", call: Int.self)
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, value in
                FlowOwing(value, owes: [], endingKeys: [.land, .land])
            })
        let actor = FlowProbeActor([flow], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let liveBefore = await actor.turnStats.liveKeys
        #expect(await answer(call(actor, 4)) == "success 4")
        #expect(await !landIsLive(actor))
        #expect(await actor.turnStats.liveKeys == liveBefore - 1, "control: the commit didn't end .land alone")
        #expect(fixture.count(of: "abandoned") <= 1, "the key's request was abandoned more than once")
        fixture.open("g")
        #expect(await fixture.reach("late #1"))
        #expect(fixture.count(of: "late") == 1, "the key's request was closed more than once")
    }

    /// Main's row: two commits in one step both end `.land` (one release wakes both). The second
    /// finds it ended and skips it: one end, no trap, and both callers are answered.
    @Test("Two commits ending the same key in one step end it once")
    func sameKeyTwice() async {
        let fixture = Fixture()
        let flow = ended(FlowProbeMachine.flow("ParkedEnds", call: Int.self)
            .gate("park", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("k") : .open(value) }
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, gated in
                FlowOwing(gated.value, owes: ["owe \(gated.value)"], endingKeys: [.land])
            })
        let actor = FlowProbeActor([flow], fixture: fixture, maxReleasesPerBatch: 16)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        var calls: [Task<Int, any Error>] = []
        for (n, value) in [3, 1].enumerated() {
            calls.append(call(actor, value))
            guard await fixture.reach("barrier wait #\(n + 1)") else { Issue.record("no wait \(n + 1)"); return }
        }
        await actor.send(.release("k"))
        #expect(await answer(calls[0]) == "success 3")
        #expect(await answer(calls[1]) == "success 1")
        #expect(await !landIsLive(actor))
        #expect(await actor.owedRun == ["owe 3", "owe 1"])
        fixture.open("g")
        #expect(await fixture.reach("late #1"))
        #expect(fixture.count(of: "late") == 1, "the key's request was closed more than once")
    }

    /// Row a on a step round (#1733; `endingKeysOneStepLate` kills it): a step round that
    /// answers and ends `.land` ends it in its own step.
    @Test("a (step round): the round's step ends the staged key")
    func stepRoundEndsInItsStep() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([endingLandStep()], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        #expect(await answer(call(actor, 5)) == "success 5")
        #expect(await !landIsLive(actor), "the round's step left .land live")
        #expect(await actor.owedRun == ["ended"])
        fixture.open("g")
    }

    /// Row c on a step round (#1733; `endingKeysBeforeFinalCheck` kills it): the round fails the
    /// land, the step settles and its staged ends are dropped with its owes.
    @Test("c (step round): a settled round drops its staged ends")
    func stepRoundSettledDropsTheEnds() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([endingLandStep(fails: board)], fixture: fixture, board: board)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let result = await answer(call(actor, 5))
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await landIsLive(actor), "a settled round ended its staged key")
        #expect(await actor.owedRun == [])
        fixture.open("g")
    }

    /// #1733 r4997260773, the `decide` path (a typed validate commit link): its ends are staged
    /// like the apply link's, so the key lives through the step's final check and ends in the
    /// commit's step. Mutant: drop `decide`'s staging of `endingKeys` (the key stays live).
    @Test("decide: a validate commit link's ends apply at its commit")
    func validateCommitEndsAtCommit() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([endingLandValidate()], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        #expect(await answer(call(actor, 5)) == "success 5")
        #expect(await !landIsLive(actor), "the validate commit's step left .land live")
        #expect(await actor.owedRun == ["ended"])
        fixture.open("g")
    }

    /// The `decide` path's row c: the apply fails the land, the step settles, and its staged
    /// ends are dropped: the key lives through the failed final check.
    @Test("decide: a settled validate commit drops its staged ends")
    func validateCommitSettledKeepsTheKey() async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([endingLandValidate(fails: board)], fixture: fixture, board: board)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let result = await answer(call(actor, 5))
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await landIsLive(actor), "a settled validate commit ended its staged key")
        #expect(await actor.owedRun == [])
        fixture.open("g")
    }

    /// A refused validate stages nothing: its apply never runs, the key stays live, nothing owed.
    @Test("decide: a refused validate stages no ends")
    func refusedValidateStagesNothing() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([endingLandValidate(refuses: true)], fixture: fixture)
        await actor.send(.holdLand("g"))
        guard await fixture.reach("at g") else { return }
        let result = await answer(call(actor, 5))
        #expect(result == outcome(.failure(ProbeRefusal.superseded)), "\(result)")
        #expect(await landIsLive(actor), "a refused validate ended a key")
        #expect(await actor.owedRun == [])
        #expect(await actor.read { $0.log.contains("apply 5") } == false, "the refused validate's apply ran")
        fixture.open("g")
    }
}
