// Spike for #1083 Review r2 MF-E (throwaway; not for merge). Settles three claims against the
// turn core at 3c728337, with a stand-in for B2's lag sync: a key whose generation is the lag
// timer's epoch, one request per act, and a "keeper" that counts the calls it got.
//
//   1. Cancellation is cooperative: a request abandoned with its key (a restart) still has its
//      worker run to its act, and the act reaches the keeper. A filing-time check doesn't fence.
//   2. `handleAbandoned` steps while that worker is still running, so retiring there is early;
//      the worker's real end reaches the machine only as a late result (`handleLateResult`) or
//      an input the worker sends.
//   3. The fence that holds: the worker hops to the actor and re-checks the key's generation in
//      the same synchronous segment as the keeper call, with no await between them.
//
// Run: copy into Tests/SwiftStateTurnsTests/ on a throwaway branch off spike/1083-mf-bce, then
//   swift test --filter Spike1083LagActFenceTests
// It uses that target's `Fixture` and hang-bound helpers.


import Foundation
import SwiftStateTurns
import Testing

/// The keeper stand-in: counts the acts it was called with, by generation.
final class SpikeActKeeper: @unchecked Sendable {
    private let lock = NSLock()
    private var acts: [Int] = []

    func act(generation: Int) { lock.withLock { acts.append(generation) } }
    var received: [Int] { lock.withLock { acts } }
}

@PlainData
struct SpikeLagMachine: TurnMachine {
    @PlainData
    enum Key: Hashable, Sendable {
        case lagTimer
    }

    enum Input: Sendable {
        /// Starts the key's first generation and files one act under it.
        case start(fenced: Bool)
        /// Ends the key (abandoning its requests) and starts the next generation, as a lag
        /// timer restart does (today's `syncLagTimerEpoch += 1`).
        case restart
        /// An act's completion.
        case acted(generation: Int)
        /// Sent by a worker after its act, abandoned or not (the worker's real end).
        case workerEnded(generation: Int)
    }

    enum Effect: Sendable {
        case act(generation: Int, fenced: Bool)
    }

    typealias Output = String
    typealias Reply = Int

    /// The key's generation as the machine numbers it.
    var generation: Int = 0
    var completions: Int = 0
    var abandoned: Int = 0
    /// `workerEnds` when `handleAbandoned` stepped: 0 means it retired before the worker ended.
    var workerEndsAtAbandon: Int = -1
    var lateResults: Int = 0
    var workerEnds: Int = 0

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<SpikeLagMachine>) {
        switch input {
        case .start(let fenced):
            _ = turn.start(.lagTimer)
            generation += 1
            _ = turn.request(.act(generation: generation, fenced: fenced), for: .lagTimer)
            turn.emit("filed \(generation)", for: .lagTimer)
        case .restart:
            turn.end(.lagTimer)
            _ = turn.start(.lagTimer)
            generation += 1
            turn.emit("restarted \(generation)", for: .lagTimer)
        case .acted(let acted):
            completions += 1
            turn.emit("acted \(acted)", for: .lagTimer)
        case .workerEnded(let ended):
            workerEnds += 1
            turn.emit("worker ended \(ended)", for: .lagTimer)
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<SpikeLagMachine>) {
        abandoned += 1
        workerEndsAtAbandon = workerEnds
        turn.emit("abandoned", for: .lagTimer)
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<SpikeLagMachine>) {
        lateResults += 1
        turn.emit("late result", for: .lagTimer)
    }
}

actor SpikeLagActor: TurnActor {
    let core: TurnCore<SpikeLagMachine>
    nonisolated let fixture: Fixture
    nonisolated let keeper: SpikeActKeeper
    private(set) var staleActsRefused = 0
    private(set) var cancelledAtAct: [Bool] = []

    init(fixture: Fixture, keeper: SpikeActKeeper) {
        self.fixture = fixture
        self.keeper = keeper
        core = TurnCore(SpikeLagMachine(), queueLimit: 64, maxReleasesPerBatch: 8, clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: SpikeLagMachine.Effect) async -> SpikeLagMachine.Input? {
        guard case .act(let generation, let fenced) = effect else { return nil }
        fixture.open("acting \(generation)")
        // The worker's await before its act (today's `holds.at(.syncLagTimerSync)`), which
        // ignores cancellation as a hold does.
        await fixture.wait("release \(generation)")
        if fenced {
            await actIfCurrent(generation)
        } else {
            // No fence: the act follows the hold, whatever happened meanwhile.
            recordCancelled(Task.isCancelled)
            keeper.act(generation: generation)
        }
        await send(.workerEnded(generation: generation))
        return .acted(generation: generation)
    }

    /// The fence: the generation check and the keeper call in one synchronous segment on the
    /// actor's executor, so no restart can step between them.
    private func actIfCurrent(_ generation: Int) {
        cancelledAtAct.append(Task.isCancelled)
        guard core.read({ $0.generation }) == generation else {
            staleActsRefused += 1
            return
        }
        keeper.act(generation: generation)
    }

    private nonisolated func recordCancelled(_ cancelled: Bool) {
        fixture.record("cancelled at act: \(cancelled)")
    }

    func flush(_ outputs: consuming [String]) {
        for output in outputs {
            fixture.record(output)
            fixture.open(output)
        }
    }

    var abandoned: Int { core.read { $0.abandoned } }
    var workerEnds: Int { core.read { $0.workerEnds } }
    var workerEndsAtAbandon: Int { core.read { $0.workerEndsAtAbandon } }
    var lateResults: Int { core.read { $0.lateResults } }
    var completions: Int { core.read { $0.completions } }
}

@Suite("Spike #1083 MF-E: a lag act after a restart, on the turn core", .timeLimit(.minutes(1)))
struct Spike1083LagActFenceTests {
    @Test("Unfenced: the abandoned worker still acts with the stale generation, and handleAbandoned steps before it ends")
    func staleActBindsWithoutAFenceAtTheAct() async {
        let fixture = Fixture()
        let keeper = SpikeActKeeper()
        let lag = SpikeLagActor(fixture: fixture, keeper: keeper)

        await lag.send(.start(fenced: false))
        #expect(await fixture.reach("acting 1"))
        // The restart steps while the worker waits at its hold: the request is abandoned with
        // its key, and its worker cancelled.
        await lag.send(.restart)
        #expect(await fixture.reach("abandoned"))
        let endsAtAbandon = await lag.workerEnds
        fixture.open("release 1")
        #expect(await fixture.reach("worker ended 1"))
        #expect(await fixture.reach("late result"))

        let abandoned = await lag.abandoned
        let workerEndsAtAbandon = await lag.workerEndsAtAbandon
        let lateResults = await lag.lateResults
        let completions = await lag.completions
        let workerEnds = await lag.workerEnds
        print("P1083-E unfenced keeper=\(keeper.received) abandoned=\(abandoned) workerEndsAtAbandon=\(workerEndsAtAbandon) lateResults=\(lateResults) completions=\(completions) trace=\(fixture.trace)")
        // (1) The stale act reached the keeper: the request's cancellation didn't stop it.
        #expect(keeper.received == [1], "the abandoned worker's act should still reach the keeper (cooperative cancel)")
        #expect(fixture.trace.contains("cancelled at act: true"), "the worker was cancelled, and ran to its act anyway")
        // (2) handleAbandoned stepped before the worker ended; its real end came later, as a
        // late result and as the worker's own input.
        #expect(abandoned == 1)
        #expect(endsAtAbandon == 0)
        #expect(workerEndsAtAbandon == 0)
        #expect(lateResults == 1)
        #expect(completions == 0)
        #expect(workerEnds == 1)
    }

    @Test("Fenced at the act: the generation re-check in the act's segment refuses the stale act")
    func fenceAtTheActRefusesTheStaleAct() async {
        let fixture = Fixture()
        let keeper = SpikeActKeeper()
        let lag = SpikeLagActor(fixture: fixture, keeper: keeper)

        await lag.send(.start(fenced: true))
        #expect(await fixture.reach("acting 1"))
        await lag.send(.restart)
        #expect(await fixture.reach("abandoned"))
        fixture.open("release 1")
        #expect(await fixture.reach("worker ended 1"))

        let refused = await lag.staleActsRefused
        let cancelled = await lag.cancelledAtAct
        print("P1083-E fenced keeper=\(keeper.received) staleActsRefused=\(refused) cancelledAtAct=\(cancelled)")
        #expect(keeper.received.isEmpty, "the stale act must not reach the keeper")
        #expect(refused == 1)
        #expect(cancelled == [true], "the worker was cancelled, and ran to its act anyway")
    }

    @Test("Fenced, current generation: the act goes through and its completion steps")
    func fenceLetsTheCurrentActThrough() async {
        let fixture = Fixture()
        let keeper = SpikeActKeeper()
        let lag = SpikeLagActor(fixture: fixture, keeper: keeper)

        await lag.send(.start(fenced: true))
        #expect(await fixture.reach("acting 1"))
        fixture.open("release 1")
        #expect(await fixture.reach("worker ended 1"))
        #expect(await fixture.reach("acted 1"))
        #expect(await lag.completions == 1)
        #expect(keeper.received == [1])
        #expect(await lag.staleActsRefused == 0)
    }
}
