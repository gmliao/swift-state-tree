import Foundation
@testable import SwiftStateTurns
import Testing

// #1157 (D47, D48): part 3 of an engine step (after the final check) runs nothing of the host's
// at the barrier seam, and after a recorded failure no entry runs a seam or reads a definition.
// The cases began as Codex's design probes on #1157, all red at fdb3b6a2.
//
// The witnesses are a meter the host's code reports to: the barrier key's `==` and `hash`, a
// release predicate, the definitions, the drain predicate, the caller's flag and the final
// check. It is a task local set for one synchronous engine call, so the driver, a later queued
// resume and other test cases add nothing to that call's counts. A call counted after the
// step's final check ran is "late".
final class HostCallMeter: @unchecked Sendable {
    @TaskLocal static var current: HostCallMeter? = nil

    struct Counts: Sendable {
        var checks = 0
        var comparisons = 0
        var lateComparisons = 0
        var lateHashes = 0
        var predicates = 0
        var latePredicates = 0
        var definitions = 0
        var drains = 0
        var flags = 0
    }

    private let lock = NSLock()
    private var counts = Counts()

    var snapshot: Counts { lock.withLock { counts } }
    func update(_ body: (inout Counts) -> Void) { lock.withLock { body(&counts) } }
}

actor MeteredFlowActor: TurnActor {
    let core: TurnCore<MeteredFlowMachine>
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    nonisolated let behavior: MeteredFlowBehavior

    init() {
        let fixture = Fixture()
        let clock = TestClock(fixture: fixture)
        let behavior = MeteredFlowBehavior(fixture)
        self.fixture = fixture
        self.clock = clock
        self.behavior = behavior
        let core = TurnCore(machine: MeteredFlowMachine(), behavior: behavior, queueLimit: 4096,
                            maxReleasesPerBatch: 16, clock: clock)
        core.onDiagnostic = { fixture.observe($0) }
        self.core = core
    }

    @concurrent nonisolated func perform(_ seam: FlowSeam) async -> MeteredFlowMachine.Input? {
        fixture.open("worker started")
        await fixture.wait("return result")
        return .result(seam)
    }
    func flush(_: consuming [Int]) {}

    var caller: InputID? { core.read { $0.flows.records.values.first?.caller } }
    var recordCount: Int { core.read { $0.flows.records.count } }
    var lost: Int { core.read { $0.flows.lostWaits } }
    var waitingForEnd: Bool { core.read { $0.flows.records.values.first?.awaitingEnd == true } }
    var failure: String? { core.read { $0.flows.landFailure } }
    var registrations: Int { core.barrierWaitersForTesting }
    var unanswered: Int { core.stats.pendingWaiters }
    var sequence: UInt64? { core.read { $0.pending.first } }
    var retiring: Int { core.read { $0.flows.retiring.count } }
    var strays: Int { core.read { $0.flows.strayFlowWaits } }
    /// The key-count changes the core holds for later.
    var pendingCountChanges: Int { core.barrierCountChangesForTesting }
    /// The caller of an instance on record that isn't one of `known`.
    func caller(notIn known: [InputID]) -> InputID? {
        core.read { $0.flows.records.values.compactMap(\.caller).first { !known.contains($0) } }
    }
    var lostWaitLooks: Int { core.read { $0.flows.lostWaitLooks } }

    func recordFailure() {
        send(.step { host, turn in
            host.failsCheck = true
            host.flowRelease(where: { _ in false }, &turn)
            host.failsCheck = false
        })
    }

    func end() { send(.step { host, turn in host.flowEndAll(&turn) }) }
}

@Suite("#1157: part 3 runs nothing of the host's, and a recorded failure stops the seams", .timeLimit(.minutes(1)))
struct FlowPartThreeTests {
    private func park(_ actor: MeteredFlowActor, value: Int = 7) -> Task<Int, any Error> {
        Task {
            try await actor.sendAndWait(.step { host, turn in
                host.flowBegin(0, caller: turn.input, value: value, &turn)
            }, cancellation: .ignoresCancel)
        }
    }

    @Test("The end's walk takes an intact wait with no key comparison or hash after its final check, on the commit and on the settlement", arguments: [false, true])
    func endWalkRunsNoKeyCodeAfterTheCheck(settles: Bool) async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.measured { host, turn in
            host.failsCheck = settles
            host.flowEndAll(&turn)
        })
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == 1)
        #expect(counts.lateComparisons == 0)
        #expect(counts.lateHashes == 0)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) ==
                (settles ? "\(FlowError.landFailed("first failure"))" : "\(TurnError.closed)"))
        // The walk took the wait itself: none was left for the driver to end through the hook.
        #expect(await actor.registrations == 0)
        #expect(await actor.strays == 0)
    }

    @Test("A caller's wake takes its key's waits and files the peer's again with no key comparison or hash after its final check")
    func wakeRunsNoKeyCodeAfterTheCheck() async throws {
        let actor = MeteredFlowActor()
        let first = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.caller)
        let peer = park(actor, value: 5)
        try #require(await actor.fixture.reach("barrier wait #2"))
        await actor.send(.measured { host, turn in
            host.cancelled = caller
            host.flowCallerWake(caller, &turn)
        })
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == 1)
        #expect(counts.lateComparisons == 0)
        #expect(counts.lateHashes == 0)
        try #require(await actor.registrations == 1)
        try #require(await actor.caller != caller)
        try #require(await actor.unanswered == 1)
        #expect(await raceHangBound(first).map(outcome) == "cancelled")
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(peer).map(outcome) == "\(FlowError.deadline(link: 0))")
    }

    /// Each wake's commit leaves its count changes for later (a take per wait on the key, a
    /// filing per peer), and the next wake's part 1 applies them: the list holds one step's
    /// changes, however many wakes follow each other with no other step between.
    @Test("Consecutive wakes on one key leave only the last wake's count changes for later")
    func wakesKeepTheDeferredCountsToOneStep() async throws {
        let actor = MeteredFlowActor()
        var calls: [Task<Int, any Error>] = []
        var callers: [InputID] = []
        for n in 1...3 {
            calls.append(park(actor))
            try #require(await actor.fixture.reach("barrier wait #\(n)"))
            let known = callers
            callers.append(try #require(await actor.caller(notIn: known)))
        }
        func wake(_ caller: InputID) async {
            await actor.send(.step { host, turn in
                host.cancelled = caller
                host.flowCallerWake(caller, &turn)
            })
        }
        await wake(callers[0])
        // Three takes and two peers filed again.
        #expect(await actor.pendingCountChanges == 5)
        await wake(callers[1])
        // The first wake's five were applied in this wake's part 1: two takes, one filing.
        #expect(await actor.pendingCountChanges == 3)
        try #require(await actor.registrations == 1)
        #expect(await raceHangBound(calls[0]).map(outcome) == "cancelled")
        #expect(await raceHangBound(calls[1]).map(outcome) == "cancelled")
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(calls[2]).map(outcome) == "\(TurnError.closed)")
    }

    @Test("A release runs its predicate once, before its final check, and takes with no key code after it")
    func releasePredicateRunsBeforeTheCheck() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.measured { host, turn in
            host.flowRelease(where: { key in
                HostCallMeter.current?.update {
                    $0.predicates += 1
                    if $0.checks > 0 { $0.latePredicates += 1 }
                }
                return key == MeteredKey(raw: 1)
            }, &turn)
        })
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == 1 && counts.predicates == 1)
        #expect(counts.latePredicates == 0)
        #expect(counts.lateComparisons == 0)
        #expect(counts.lateHashes == 0)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "success 7")
    }

    @Test("After a recorded failure a wait's timeout runs no seam: no drain predicate, caller flag or definition; the instance waits for the end")
    func recordedFailureRunsNoSeamInTheWaitHook() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor, value: 5)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        let counts = actor.behavior.meter.snapshot
        #expect(counts.drains == 0)
        #expect(counts.flags == 0)
        #expect(counts.definitions == 0)
        try #require(await actor.waitingForEnd)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure"))")
    }

    @Test("After a recorded failure a later begin compares no barrier key")
    func recordedFailureRunsNoKeyCodeInALaterBegin() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        await actor.send(.measured { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(actor.behavior.meter.snapshot.comparisons == 0)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure"))")
    }

    // Use a real open request, its worker's delivered input, or its deadline. Each event must
    // reach the live-record branch. An unmatched result would also make zero definition calls.
    enum Delivery: CaseIterable, Sendable { case result, inputTurn, abandoned }

    @Test("After a recorded failure a live delivery is consumed with no definition read and no drain predicate", arguments: Delivery.allCases)
    func recordedFailureReadsNoDefinitionForADelivery(_ delivery: Delivery) async throws {
        let actor = MeteredFlowActor()
        await actor.send(.step { host, turn in host.flowBegin(2, caller: nil, value: 7, &turn) })
        try #require(await actor.fixture.reach("worker started"))
        defer { actor.fixture.open("return result") }
        if delivery == .inputTurn {
            actor.fixture.open("return result")
            try #require(await actor.fixture.reach("result stepped"))
        }
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        switch delivery {
        case .result:
            actor.fixture.open("return result")
            try #require(await actor.fixture.reach("result stepped"))
        case .inputTurn:
            let sequence = try #require(await actor.sequence)
            await actor.send(.measured { host, turn in
                host.pending.removeAll()
                host.flowInputTurn(sequence, &turn)
            })
        case .abandoned:
            actor.clock.release(through: 10)
            try #require(await actor.fixture.reach("abandonment stepped"))
        }
        try #require(await actor.waitingForEnd)
        let counts = actor.behavior.meter.snapshot
        #expect(counts.definitions == 0)
        #expect(counts.drains == 0)
        if delivery == .abandoned {
            try #require(await actor.retiring == 1)
            actor.fixture.open("return result")
            try #require(await actor.fixture.reach("late result stepped"))
            #expect(await actor.retiring == 0)
        }
        await actor.end()
    }

    @Test("After a recorded failure a typed start reads no definition, and a caller's is answered the failure", arguments: [false, true])
    func recordedFailureReadsNoDefinitionForATypedStart(caller: Bool) async throws {
        let actor = MeteredFlowActor()
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        if caller {
            let call = Task {
                try await actor.sendAndWait(.measured { host, turn in
                    if let id = turn.input { host.flowBegin(turn.behavior.callerStart, caller: id, value: 7, &turn) }
                    turn.behavior.fixture.open("typed call stepped")
                }, cancellation: .ignoresCancel)
            }
            try #require(await actor.fixture.reach("typed call stepped"))
            try #require(await actor.unanswered == 0)
            #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure"))")
        } else {
            await actor.send(.measured { host, turn in host.flowBegin(turn.behavior.triggerStart, value: 7, &turn) })
        }
        #expect(actor.behavior.meter.snapshot.definitions == 0)
    }

    @Test("A release that commits finds a wait lost before it: the instance ends waitLost in the release's step", .enabled(if: lostWaitCheckIsBuilt))
    func releaseFindsALostWait() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { _, turn in _ = turn.release(where: { $0.raw == 1 }) })
        try #require(await actor.registrations == 0)
        try #require(await actor.recordCount == 1)
        await actor.send(.step { host, turn in host.flowRelease(where: { $0.raw == 1 }, &turn) })

        // Sample before cleanup. End unconditionally so the failing base also returns the call.
        let lost = await actor.lost
        let records = await actor.recordCount
        let unanswered = await actor.unanswered
        await actor.end()
        #expect(lost == 1)
        #expect(records == 0)
        try #require(unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.waitLost(link: 0))")
    }

    @Test("2,000 begins next to 2,000 intact parked callers compare no more than one key each: the lost-wait check reads what changed")
    func idleStepsDontWalkTheParkedWaits() async throws {
        let actor = MeteredFlowActor()
        let n = 2_000
        let parked = (0..<n).map { _ in park(actor) }
        try #require(await actor.fixture.reach("barrier wait #\(n)"))
        try #require(await actor.registrations == n)
        // Empty trigger flows complete in their begin. The measured interval has no barrier
        // inserts, releases, timeouts, hand-offs or cleanup. Count operations, not duration.
        for _ in 0..<n {
            await actor.send(.measured { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        }
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == n)
        #expect(counts.comparisons <= n)
        // Nothing was removed, so the check had nothing to look at: no walk of the parked waits.
        #expect(await actor.lostWaitLooks == 0)
        await actor.end()
        try #require(await actor.unanswered == 0)
        for task in parked { _ = await task.result }
    }

    /// The instance's own wait is the registration the engine filed (D47): a host that takes
    /// it with the core's release by key and waits the handed-back payload again made another
    /// registration, which is no instance's own, on another key (2) and on the same key (1)
    /// alike. So the end's walk leaves it, deciding by the registration's numbers before its
    /// final check and comparing no key after it, and the walk's reply to the caller then
    /// claims it. Read inside the walk's step, before the driver publishes that reply.
    @Test("A flow's payload waited again by the host for the same caller is another registration: the end's walk leaves it, on either key",
          arguments: [1, 2])
    func aWaitFiledAgainIsNotTheInstancesOwn(refiledKey: Int) async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.caller)
        await actor.send(.step { _, turn in
            if let own = turn.release(where: { $0.raw == 1 }).first {
                #expect(own.caller == caller)
                #expect(own.payload.flow != nil)
                _ = turn.wait(own.caller, on: MeteredKey(raw: refiledKey), holding: own.payload)
            }
        })
        try #require(await actor.registrations == 1)
        await actor.send(.measured { host, turn in
            host.flowEndAll(&turn)
            // Raw values, so the assertion compares no metered key.
            let remaining = turn.core.barrierKeysForTesting.map(\.raw)
            #expect(remaining == [refiledKey])
        })
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == 1)
        #expect(counts.lateComparisons == 0)
        #expect(counts.lateHashes == 0)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(TurnError.closed)")
        // The wait filed again ended `.answered` through the hook, as a flow's wait that is no
        // instance's own.
        #expect(await actor.strays == 1)
    }

    /// The hook's guard matches the registration too. The wait the host filed again for the
    /// same caller times out while the instance is still on record: it is a flow's wait and not
    /// the instance's own, so the hook counts and answers it and the instance doesn't move. A
    /// guard that matched the caller alone would end the instance on the stray's timeout.
    @Test("A flow's payload waited again for the same caller that times out is counted and answered by the hook, and its instance doesn't move")
    func aWaitFiledAgainThatTimesOutDoesNotMoveTheInstance() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { _, turn in
            if let own = turn.release(where: { $0.raw == 1 }).first {
                _ = turn.wait(own.caller, on: MeteredKey(raw: 2), holding: own.payload, timeout: .seconds(5))
            }
        })
        try #require(await actor.registrations == 1)
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        #expect(await actor.strays == 1)
        #expect(await actor.recordCount == 1, "the stray's timeout moved the instance")
        #expect(await actor.waitingForEnd == false)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "timedOut")
        await actor.end()
    }

    @Test("After a recorded failure the lost-wait check doesn't run: a wait lost then is the end's to answer")
    func recordedFailureRunsNoLostWaitCheck() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        await actor.send(.step { _, turn in _ = turn.release(where: { $0.raw == 1 }) })
        await actor.send(.step { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(await actor.lost == 0)
        #expect(await actor.recordCount == 1)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure"))")
    }

    /// The other way a host loses a flow's wait (`FlowHost`'s second rule): its hook doesn't
    /// forward. The removal stays undecided while the hook is pending and is a loss once the
    /// hook has returned without the engine: the next engine step ends the instance.
    @Test("A wait whose hook the host didn't forward is found lost at the next engine step, not while its hook is pending",
          .enabled(if: lostWaitCheckIsBuilt))
    func anUnforwardedHookIsFoundLost() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor, value: 5)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { host, _ in host.forwardsWaitEnded = false })
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        #expect(await actor.lost == 0)
        try #require(await actor.recordCount == 1)
        await actor.send(.step { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(await actor.lost == 1)
        #expect(await actor.recordCount == 0)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.waitLost(link: 0))")
        await actor.end()
    }
}

/// Whether the engine's lost-wait check is compiled in (`FlowHost.endLostWaits`, debug builds).
#if DEBUG
private let lostWaitCheckIsBuilt = true
#else
private let lostWaitCheckIsBuilt = false
#endif
