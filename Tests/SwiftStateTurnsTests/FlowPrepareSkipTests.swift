import Foundation
@testable import SwiftStateTurns
import Testing

// #1417: a request link's `prepare` may find nothing to resolve this time and pass its value on
// to the next link in the same entry: no request is filed and no worker runs. The decision is
// made in the turn from the model and the link's input alone (the closure's signature has
// nothing else to read), so replay makes the same one and the skip has no record entry.

/// What the workers ran, in order, and what a drain's exit body saw.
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

/// "first" has nothing to resolve for a value of 0 or 50, "second" for 0 and for a value of 100
/// or more. "first" adds 1, "second" adds 10, and the commit's apply appends the result.
private func twoLinks(_ runs: Runs, holdsSecond: Bool = false) -> FlowDefinition<FlowProbeMachine> {
    FlowProbeMachine.flow("Skip", call: Int.self)
        .prepare("first", resolving: Int.self, yields: Int.self) { _, value -> FlowPrepared<Int, Void, Int> in
            if value == 0 || value == 50 { return .passOn(value) }
            return .request(value)
        } run: { ask, _ in
            runs.note("first \(ask)")
            return ask + 1
        } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, resolved, _ in resolved }
        .prepare("second", resolving: Int.self, yields: Int.self) { _, value -> FlowPrepared<Int, Void, Int> in
            if value == 0 || value >= 100 { return .passOn(value) }
            return .request(value)
        } run: { [fixture = holdsSecond] ask, worker in
            runs.note("second \(ask)")
            if fixture {
                worker.behavior.fixture.open("at second")
                _ = await worker.behavior.fixture.waitUnlessCancelled("second")
            }
            return ask + 10
        } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { model, resolved, _ in
            model.committed.append(resolved)
            return resolved
        }
        .onDrain { _, label in
            runs.note("drain at \(label)")
            return .refused(ProbeRefusal.landShuttingDown)
        }
        .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
        .onCancelled { _, _ in .failed(CancellationError()) }
        .onFailure { _, _, error in .failed(error) }
        .end().definition
}

@Suite("#1417: a request link's prepare may pass its value on", .timeLimit(.minutes(1)))
struct FlowPrepareSkipTests {
    @Test("a link with nothing to resolve runs no worker and files no request; the next link runs in the same entry")
    func nothingToResolveRunsNoWorker() async {
        let runs = Runs()
        let actor = FlowProbeActor([twoLinks(runs)], fixture: Fixture())
        // 0 has nothing for the first link to resolve; the second link's work is asked for... except
        // that 0 has nothing for it either, so no request is filed at all.
        #expect(await answer(call(actor, 0)) == "success 0")
        #expect(runs.all.isEmpty, "a worker ran for nothing: \(runs.all)")
        #expect(await actor.flows.nextFiling == 0, "a request was filed for nothing")
        #expect(await actor.turnStats.openRequests == 0)
        #expect(await actor.flows.isEmpty)
        #expect(await actor.read { $0.committed }.isEmpty, "a skipped link's apply ran")
        await actor.send(.end)
    }

    @Test("the links keep their order, and each link that asks files its request: a value both ask for runs first, then second")
    func linkOrderIsUnchanged() async {
        let runs = Runs()
        let actor = FlowProbeActor([twoLinks(runs)], fixture: Fixture())
        #expect(await answer(call(actor, 5)) == "success 16")
        #expect(runs.all == ["first 5", "second 6"], "\(runs.all)")
        #expect(await actor.flows.nextFiling == 2)
        #expect(await actor.read { $0.committed } == [16])
        await actor.send(.end)
    }

    @Test("a skip followed by a real request: the first link passes on, the second asks, with the value passed on")
    func skipThenRequest() async {
        let runs = Runs()
        // The first link passes on only 0, which the second passes on too; so here the first
        // link's skip is followed by the second's request through a flow whose second link asks.
        let definition = FlowProbeMachine.flow("SkipThenAsk", call: Int.self)
            .prepare("first", resolving: Int.self, yields: Int.self) { _, value -> FlowPrepared<Int, Void, Int> in
                .passOn(value + 7)
            } run: { ask, _ in
                runs.note("first \(ask)")
                return ask
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, resolved, _ in resolved }
            .prepare("second", resolving: Int.self, yields: Int.self) { _, value in value }
            run: { ask, _ in
                runs.note("second \(ask)")
                return ask * 2
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { model, resolved, _ in
                model.committed.append(resolved)
                return resolved
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .onSuperseded { _, _ in .refused(ProbeRefusal.superseded) }
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .end().definition
        let actor = FlowProbeActor([definition], fixture: Fixture())
        #expect(await answer(call(actor, 1)) == "success 16")
        #expect(runs.all == ["second 8"], "\(runs.all)")
        #expect(await actor.flows.nextFiling == 1)
        await actor.send(.end)
    }

    @Test("the last link passing on ends the flow normally, with the value it passed")
    func lastLinkSkips() async {
        let runs = Runs()
        let actor = FlowProbeActor([twoLinks(runs)], fixture: Fixture())
        // 99: the first link asks (99 → 100), the second passes 100 on and the flow ends with it.
        #expect(await answer(call(actor, 99)) == "success 100")
        #expect(runs.all == ["first 99"], "\(runs.all)")
        #expect(await actor.flows.nextFiling == 1)
        #expect(await actor.flows.isEmpty, "the instance stayed after the last link passed on")
        await actor.send(.end)
    }

    @Test("a drain lands where the instance is parked, never between a skip and the next link: the instance is at the second link, not the first")
    func noSeamBetweenASkipAndTheNextLink() async {
        let runs = Runs()
        let fixture = Fixture()
        let actor = FlowProbeActor([twoLinks(runs, holdsSecond: true)], fixture: fixture)
        defer { fixture.open("second") }
        // 50: the first link passes on and the second asks for it, held in its worker.
        let task = call(actor, 50)
        guard await fixture.reach("at second") else { return }
        let records = await actor.flows.records
        #expect(records.count == 1)
        #expect(records.values.first?.link == 1, "the instance is parked at link \(String(describing: records.values.first?.link)), not at the second")
        #expect(runs.all == ["second 50"], "the first link's worker ran: \(runs.all)")
        #expect(await actor.flows.nextFiling == 1)
        await actor.send(.end)
        #expect(await answer(task) == outcome(.failure(ProbeRefusal.landShuttingDown)))
        #expect(runs.all.contains("drain at second"), "the drain's exit saw another link: \(runs.all)")
    }

    @Test("a record and replay of a skipping flow takes the same path: the same calls, filings and model, and no divergence")
    func replayTakesTheSamePath() async throws {
        func run(_ actor: FlowProbeActor) async -> (answers: [String], committed: [Int], filings: UInt64) {
            var answers: [String] = []
            for value in [0, 5, 99] { answers.append(await answer(call(actor, value))) }
            let committed = await actor.read { $0.committed }
            return (answers, committed, await actor.flows.nextFiling)
        }
        let live = FlowProbeActor([twoLinks(Runs())], fixture: Fixture())
        await live.recordMail()
        let liveResult = await run(live)
        let tape = await live.recordedMail
        await live.send(.end)
        let replay = FlowProbeActor([twoLinks(Runs())], fixture: Fixture())
        await replay.replay(tape)
        let replayResult = await run(replay)
        await replay.finishReplay()
        #expect(liveResult.answers == ["success 0", "success 16", "success 100"])
        #expect(replayResult.answers == liveResult.answers)
        #expect(replayResult.committed == liveResult.committed)
        #expect(replayResult.filings == liveResult.filings, "the replay filed a different set of requests")
        #expect(await replay.replayDivergences.isEmpty)
        await replay.send(.end)
    }
}
