import Foundation
@testable import SwiftStateTurns
import Testing

// #546 B3-1c (plan `Notes/plans/2026-12-17-flow-commit-owes.md`): a flow's commit link owes
// commands from its apply (`FlowOwing`). The engine stages them with the step and commits them
// through `Turn.owe` after the step's final check, so the entry that ran the commit hands them
// to `runOwed` (0a) once, in commit order; a refused round, a settled step and a fail-stopped
// step owe nothing. `FlowProbeActor.owedHandOffs` holds one element per entry.
//
// A8 (an owing apply on a link that isn't the commit doesn't type-check) is a must-not-compile
// set in `scripts/must-not-compile/flows/owing-*.swift`, run by CI.

/// The commit link's four spellings, each written framed (the closures take the frame) and
/// frameless.
struct CommitSpelling: Sendable, CustomTestStringConvertible {
    enum Link: String, Sendable, CaseIterable { case apply, validate, prepare, carrying }
    let link: Link
    let framed: Bool

    var testDescription: String { "\(link.rawValue)\(framed ? " framed" : "")" }
    /// Whether the commit's decision runs in a later entry than the begin's (a request's result).
    var decidesInResultEntry: Bool { link == .prepare || link == .carrying }

    static let all: [CommitSpelling] = Link.allCases.flatMap { link in [false, true].map { CommitSpelling(link: link, framed: $0) } }
    /// The spellings with a validate, which can refuse.
    static let validating = all.filter { $0.link != .apply }
}

/// What the commit link does. `owes`: nil, the plain overload (A7); otherwise the owing one.
/// `refuses`: its validate refuses (an `.apply` has none). `fails`: its apply fails the land on
/// the board, after it ran, so the step's final check fails.
private struct CommitBody: Sendable {
    var owes: [String]?
    var refuses = false
    var fails: ProbeBoard?
    /// Opens "applied" once the apply ran (A3 waits for it).
    var applied: Fixture?
}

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

private func verdict(_ body: CommitBody, _ value: Int) -> FlowVerdict<Void> {
    body.refuses ? .refuse(ProbeRefusal.refused(value)) : .accept(())
}

/// The apply's effects, before what it returns: it logs and commits `value`, then fails the
/// land when asked.
private func applied(_ model: inout FlowProbeMachine, _ body: CommitBody, _ value: Int) {
    model.log.append("apply \(value)")
    model.committed.append(value)
    body.fails?.fail("failed in the commit's apply")
    body.applied?.open("applied")
}

/// The `.prepare` commit's ask; its worker returns the value at once.
private func request(_ value: Int) -> ProbeRequest { ProbeRequest(gate: "g\(value)", value: value) }

/// `start` → the commit link, in `spelling`, doing what `body` says.
private func commit(_ start: Flow<FlowProbeMachine, FlowCaller, Int, Int, FlowCallerWaits<FlowProbeMachine>, FlowNoSignals>,
                    _ spelling: CommitSpelling, _ body: CommitBody) -> FlowDefinition<FlowProbeMachine> {
    let label = "commit"
    switch (spelling.link, spelling.framed, body.owes) {
    // The owing overloads.
    case (.apply, false, let owes?):
        return ended(start.apply(label, yields: Int.self, commits: .cancelContract) { model, value in
            applied(&model, body, value)
            return FlowOwing(value, owes: owes)
        })
    case (.apply, true, let owes?):
        return ended(start.apply(label, yields: Int.self, commits: .cancelContract) { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int) -> FlowOwing<Int, String, FlowProbeMachine.Key> in
            applied(&model, body, value)
            return FlowOwing(value, owes: owes)
        })
    case (.validate, false, let owes?):
        return ended(start.validate(label, yields: Int.self, commits: .cancelContract) { _, value in verdict(body, value) } apply: { model, value, _ in
            applied(&model, body, value)
            return FlowOwing(value, owes: owes)
        })
    case (.validate, true, let owes?):
        return ended(start.validate(label, yields: Int.self, commits: .cancelContract) { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in
            verdict(body, value)
        } apply: { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int, _: Void) -> FlowOwing<Int, String, FlowProbeMachine.Key> in
            applied(&model, body, value)
            return FlowOwing(value, owes: owes)
        })
    case (.prepare, false, let owes?):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, value in request(value) }
            run: { ask, _ in ask.value }
            validate: { _, value in verdict(body, value) }
            apply: { model, value, _ in
                applied(&model, body, value)
                return FlowOwing(value, owes: owes)
            })
    case (.prepare, true, let owes?):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, commits: .cancelContract) { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in request(value) }
            run: { ask, _ in ask.value }
            validate: { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in verdict(body, value) }
            apply: { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int, _: Void) -> FlowOwing<Int, String, FlowProbeMachine.Key> in
                applied(&model, body, value)
                return FlowOwing(value, owes: owes)
            })
    case (.carrying, false, let owes?):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, carrying: Int.self, commits: .cancelContract) { _, value in FlowAsk(request(value), payload: value) }
            run: { _, payload, _ in payload }
            validate: { _, value in verdict(body, value) }
            apply: { model, value, _ in
                applied(&model, body, value)
                return FlowOwing(value, owes: owes)
            })
    case (.carrying, true, let owes?):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, carrying: Int.self, commits: .cancelContract) { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in FlowAsk(request(value), payload: value) }
            run: { _, payload, _ in payload }
            validate: { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in verdict(body, value) }
            apply: { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int, _: Void) -> FlowOwing<Int, String, FlowProbeMachine.Key> in
                applied(&model, body, value)
                return FlowOwing(value, owes: owes)
            })
    // The plain overloads (A7).
    case (.apply, false, nil):
        return ended(start.apply(label, yields: Int.self, commits: .cancelContract) { model, value in
            applied(&model, body, value)
            return value
        })
    case (.apply, true, nil):
        return ended(start.apply(label, yields: Int.self, commits: .cancelContract) { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int) -> Int in
            applied(&model, body, value)
            return value
        })
    case (.validate, false, nil):
        return ended(start.validate(label, yields: Int.self, commits: .cancelContract) { _, value in verdict(body, value) } apply: { model, value, _ in
            applied(&model, body, value)
            return value
        })
    case (.validate, true, nil):
        return ended(start.validate(label, yields: Int.self, commits: .cancelContract) { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in
            verdict(body, value)
        } apply: { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int, _: Void) -> Int in
            applied(&model, body, value)
            return value
        })
    case (.prepare, false, nil):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, value in request(value) }
            run: { ask, _ in ask.value }
            validate: { _, value in verdict(body, value) }
            apply: { model, value, _ in
                applied(&model, body, value)
                return value
            })
    case (.prepare, true, nil):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, commits: .cancelContract) { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in request(value) }
            run: { ask, _ in ask.value }
            validate: { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in verdict(body, value) }
            apply: { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int, _: Void) -> Int in
                applied(&model, body, value)
                return value
            })
    case (.carrying, false, nil):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, carrying: Int.self, commits: .cancelContract) { _, value in FlowAsk(request(value), payload: value) }
            run: { _, payload, _ in payload }
            validate: { _, value in verdict(body, value) }
            apply: { model, value, _ in
                applied(&model, body, value)
                return value
            })
    case (.carrying, true, nil):
        return ended(start.prepare(label, resolving: Int.self, yields: Int.self, carrying: Int.self, commits: .cancelContract) { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in FlowAsk(request(value), payload: value) }
            run: { _, payload, _ in payload }
            validate: { (_: FlowProbeMachine, _: borrowing FlowNoFrame, value: Int) in verdict(body, value) }
            apply: { (model: inout FlowProbeMachine, _: inout FlowNoFrame, value: Int, _: Void) -> Int in
                applied(&model, body, value)
                return value
            })
    }
}

/// A flow whose first link is its commit.
private func commitFlow(_ spelling: CommitSpelling, _ body: CommitBody) -> FlowDefinition<FlowProbeMachine> {
    commit(FlowProbeMachine.flow("CommitOwes", call: Int.self), spelling, body)
}

/// `definition` hand-built again (`FlowDefinition(…)`, which bypasses the typed builder) with no
/// commit link, so its owing link is an ordinary one.
private func withoutCommitLink(_ definition: FlowDefinition<FlowProbeMachine>) -> FlowDefinition<FlowProbeMachine> {
    FlowDefinition(
        name: definition.name, links: definition.links, call: definition.call, hasCaller: definition.hasCaller,
        refusesDuringDrain: definition.refusesDuringDrain, commitLink: nil, kind: definition.kind,
        onDrain: definition.onDrain, onSuperseded: definition.onSuperseded,
        onCancelled: definition.onCancelled, onFailure: definition.onFailure)
}

/// A flow that parks at a gate on "k" and then commits with an `.apply` that owes "owe <value>".
private func parkedCommitFlow() -> FlowDefinition<FlowProbeMachine> {
    let parked = FlowProbeMachine.flow("ParkedCommit", call: Int.self)
        .gate("park", yields: Int.self, maxRuns: 2) { _, value, wake in wake.isFirst ? .wait("k") : .open(value) }
    return ended(parked.apply("commit", yields: Int.self, commits: .cancelContract) { model, gated in
        model.committed.append(gated.value)
        return FlowOwing(gated.value, owes: ["owe \(gated.value)"])
    })
}

private func call(_ actor: FlowProbeActor, _ value: Int, definition: Int = 0) -> Task<Int, any Error> {
    Task { try await actor.sendAndWait(.begin(definition: definition, value: value), cancellation: .ignoresCancel) }
}

private func answer(_ task: Task<Int, any Error>) async -> String {
    guard let result = await raceHangBound(task) else { return "hung" }
    return outcome(result)
}

@Suite("#546 B3-1c: a flow's commit link owes commands from its apply", .timeLimit(.minutes(2)))
struct FlowCommitOwesTests {
    /// A1: the entry that ran the commit hands its owes off once, in order; the caller gets the
    /// flow's answer, which is the value the commit passed on. A `.prepare` commit decides in the
    /// result's entry, so the begin's entry hands off nothing.
    @Test("A1: the commit link's apply owes; the entry that ran it hands them off once, in order", arguments: CommitSpelling.all)
    func commitOwes(_ spelling: CommitSpelling) async {
        let actor = FlowProbeActor([commitFlow(spelling, CommitBody(owes: ["a", "b"]))], fixture: Fixture())
        #expect(await answer(call(actor, 5)) == "success 5")
        #expect(await actor.read { $0.committed } == [5])
        let handOffs = await actor.owedHandOffs
        #expect(handOffs.filter { !$0.isEmpty } == [["a", "b"]], "\(handOffs)")
        if spelling.decidesInResultEntry {
            #expect(handOffs.first == [], "the begin's entry handed off the result entry's owes: \(handOffs)")
        } else {
            #expect(handOffs.first == ["a", "b"], "the commit's entry didn't hand its owes off: \(handOffs)")
        }
    }

    /// A2: the commit link's validate refuses, so its apply doesn't run and the round owes
    /// nothing. No mutant of its own: with owes returned by apply, a refusal has nothing to stage.
    @Test("A2: a refused commit owes nothing, and its apply doesn't run", arguments: CommitSpelling.validating)
    func refusedOwesNothing(_ spelling: CommitSpelling) async {
        let actor = FlowProbeActor([commitFlow(spelling, CommitBody(owes: ["refused owe"], refuses: true))], fixture: Fixture())
        #expect(await answer(call(actor, 5)) == outcome(.failure(ProbeRefusal.refused(5))))
        #expect(await actor.read { $0.log } == [], "a refused commit's apply ran")
        let handOffs = await actor.owedHandOffs
        #expect(!handOffs.isEmpty && handOffs.allSatisfy(\.isEmpty), "\(handOffs)")
    }

    /// A3 (O1's killer): the commit's apply owes and then fails the land, so the step's final
    /// check fails and the step settles. Its owes are dropped with the step: nothing reaches
    /// `runOwed`, and the caller gets the land's failure. A begin's settled step answers the
    /// caller at once; a result's settled step leaves the instance to the land's end, which
    /// answers it (as F5-core's ordinary flow beside the teardown).
    @Test("A3: a commit whose step settles drops its owes", arguments: CommitSpelling.all)
    func settledDropsCommitOwes(_ spelling: CommitSpelling) async {
        let fixture = Fixture()
        let board = ProbeBoard()
        let actor = FlowProbeActor([commitFlow(spelling, CommitBody(owes: ["a"], fails: board, applied: fixture))], fixture: fixture, board: board)
        let task = call(actor, 5)
        guard await fixture.reach("applied") else { return }
        #expect(await actor.read { $0.flows.settlements } == 1)
        #expect(await actor.read { $0.log } == ["apply 5"])
        #expect(await actor.owedRun == [], "a settled step's commit owes reached runOwed")
        if spelling.decidesInResultEntry { await actor.send(.end) }
        let result = await answer(task)
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await actor.owedRun == [], "a settled step's commit owes reached runOwed")
    }

    /// A4: the land's failure was recorded before the entry (a `.check` step's final check). The
    /// engine fail-stops before any link runs, so the commit's apply never runs and nothing is owed.
    @Test("A4: a fail-stopped step owes nothing", arguments: CommitSpelling.all)
    func failStoppedOwesNothing(_ spelling: CommitSpelling) async {
        let board = ProbeBoard()
        let actor = FlowProbeActor([commitFlow(spelling, CommitBody(owes: ["a"]))], fixture: Fixture(), board: board)
        board.fail("failed before the entry")
        // A step's final check records the failure; the engine's fail-stop reads that record.
        await actor.send(.check)
        let result = await answer(call(actor, 5))
        #expect(result.contains("landFailed"), "\(result)")
        #expect(await actor.read { $0.log } == [], "a link ran on a failed land")
        #expect(await actor.owedRun == [])
    }

    /// A5 (O4's killer): two instances parked at a gate, released by one release within the
    /// batch budget. Their commits run in caller order in the release entry, whose one hand-off
    /// carries their owes in that order.
    @Test("A5: one release's commits hand their owes off in commit order, in one hand-off")
    func commitOrder() async {
        let fixture = Fixture()
        let actor = FlowProbeActor([parkedCommitFlow()], fixture: fixture, maxReleasesPerBatch: 16)
        var calls: [Task<Int, any Error>] = []
        for (n, value) in [3, 1].enumerated() {
            calls.append(call(actor, value))
            guard await fixture.reach("barrier wait #\(n + 1)") else { Issue.record("no wait \(n + 1)"); return }
        }
        let before = await actor.owedHandOffs.count
        await actor.send(.release("k"))
        #expect(await answer(calls[0]) == "success 3")
        #expect(await answer(calls[1]) == "success 1")
        #expect(await actor.read { $0.committed } == [3, 1])
        let handOffs = Array(await actor.owedHandOffs.dropFirst(before)).filter { !$0.isEmpty }
        #expect(handOffs == [["owe 3", "owe 1"]], "\(handOffs)")
    }

    /// A6: one release entry runs a step link's round that owes "s" and another instance's
    /// commit apply that owes "c". They share the one staged list: one hand-off, in staging order.
    @Test("A6: a step round's owes and a commit's owes share one hand-off, in staging order")
    func stepAndCommitShareTheList() async {
        let fixture = Fixture()
        let stepping = ended(FlowProbeMachine.flow("StepOwes", call: Int.self)
            .step("wait", yields: Int.self) { _, _, step, wake, _ in
                let start = step.call as! Int
                let kind = wake.kind
                _ = consume wake
                if kind == .first { return .wait("k") }
                return .exit(.done(start), owes: ["s"])
            })
        let committing = parkedCommitFlow()
        let actor = FlowProbeActor([stepping, committing], fixture: fixture, maxReleasesPerBatch: 16)
        let first = call(actor, 1, definition: 0)
        guard await fixture.reach("barrier wait #1") else { return }
        let second = call(actor, 2, definition: 1)
        guard await fixture.reach("barrier wait #2") else { return }
        let before = await actor.owedHandOffs.count
        await actor.send(.release("k"))
        #expect(await answer(first) == "success 1")
        #expect(await answer(second) == "success 2")
        let handOffs = Array(await actor.owedHandOffs.dropFirst(before)).filter { !$0.isEmpty }
        #expect(handOffs == [["s", "owe 2"]], "\(handOffs)")
    }

    /// A9 (#546 B3-1c, Review E1/E2; mutant `owesOutsideCommitStaged`): a hand-built definition
    /// whose owing link isn't its commit link. The `.apply` form fails in `advance`; the
    /// `.validate` and both `.prepare` forms in `decide`, which the begin's and the result's
    /// entries share. The link's apply ran (its model writes stay, as for any framework end),
    /// the caller gets the framework's answer, and its owes never reach `turn.owe`.
    @Test("A9: an owing link that isn't the commit link fails, and its owes are dropped", arguments: CommitSpelling.all)
    func owesOutsideCommitFail(_ spelling: CommitSpelling) async {
        let actor = FlowProbeActor([withoutCommitLink(commitFlow(spelling, CommitBody(owes: ["stray"])))], fixture: Fixture())
        let result = await answer(call(actor, 5))
        #expect(result.contains("owesOutsideCommit"), "\(result)")
        #expect(await actor.read { $0.log } == ["apply 5"])
        let handOffs = await actor.owedHandOffs
        #expect(!handOffs.isEmpty && handOffs.allSatisfy(\.isEmpty), "a non-commit link's owes reached runOwed: \(handOffs)")
        #expect(await actor.owedRun == [], "a non-commit link's owes reached runOwed")
    }

    /// A7: on `FlowProbeMachine` (`Owed = String`, not `Never`), a commit written with the plain
    /// overload owes nothing: every entry hands off `[]`.
    @Test("A7: a plain commit owes nothing", arguments: CommitSpelling.all)
    func plainCommitOwesNothing(_ spelling: CommitSpelling) async {
        let actor = FlowProbeActor([commitFlow(spelling, CommitBody(owes: nil))], fixture: Fixture())
        #expect(await answer(call(actor, 5)) == "success 5")
        #expect(await actor.read { $0.log } == ["apply 5"])
        let handOffs = await actor.owedHandOffs
        #expect(!handOffs.isEmpty && handOffs.allSatisfy(\.isEmpty), "\(handOffs)")
    }
}
