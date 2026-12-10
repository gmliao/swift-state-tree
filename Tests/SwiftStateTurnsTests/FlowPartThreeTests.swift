import Foundation
@testable import SwiftStateTurns
import Testing

// #1157 (D47, D48): part 3 of an engine step (after the final check) runs no host predicate
// at the barrier seam (the key's `==` and `hash` may run there: a `TurnKey`'s are generated
// and structural, D47 as decided; extra key calls are the benches' to catch, #1180), and after
// a recorded failure no entry runs a seam or reads a definition.
// The cases began as Codex's design probes on #1157, all red at fdb3b6a2.
//
// The witnesses are a meter the host's code reports to: a release predicate, the definitions, the drain predicate, the caller's flag and the final
// check. It is a task local set for one synchronous engine call, so the driver, a later queued
// resume and other test cases add nothing to that call's counts. A call counted after the
// step's final check ran is "late".
final class HostCallMeter: @unchecked Sendable {
    @TaskLocal static var current: HostCallMeter? = nil

    struct Counts: Sendable {
        var checks = 0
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
    var endedTwice: Int { core.read { $0.flows.endedTwice } }
    /// The engine's exit log, a debug build's witness (empty in a release build).
    var exitLog: [String] {
        #if DEBUG
        core.read { $0.flows.exitLog.filter { !$0.contains("done") } }
        #else
        []
        #endif
    }
    /// The key-count changes the core holds for later.
    var pendingCountChanges: Int { core.rt.barrierCountChanges.count }
    /// What the lost-wait check holds in the core: its watches and both of its lists.
    var lostWaitState: Int { core.rt.watchedBarriers.count + core.rt.barrierRemovals.count + core.rt.barrierRemovalsHeld.values.reduce(0) { $0 + $1.count } }
    /// Whether the watched serials are exactly the serials of the waits registered now (every
    /// wait of this host is a flow's).
    var watchMatchesLiveWaits: Bool { core.rt.watchedBarriers == Set(core.rt.barrierWaiters.values.map(\.serial)) }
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

extension Turn {
    /// `caller`'s registration now, if it waits: the cases' own lookup, through `@testable`
    /// (the engine needs none: it keeps the serial of each wait it files).
    func registration(of caller: InputID) -> BarrierRegistrationID? {
        core.rt.barrierWaiters[caller].map { BarrierRegistrationID(caller: caller, serial: $0.serial) }
    }
}

/// What a case does when a wait's hook has run, by the wait's caller.
final class MailStepHooks: @unchecked Sendable {
    private let lock = NSLock()
    private var onWaitEnded: (@Sendable (InputID) -> Void)?
    func onWaitEnded(_ hook: @escaping @Sendable (InputID) -> Void) { lock.withLock { onWaitEnded = hook } }
    func waitEnded(_ caller: InputID) { lock.withLock { onWaitEnded }?(caller) }
}

/// Runs `MailStepFlowMachine`: a flow host that takes mail.
actor MailStepFlowActor: TurnActor {
    let core: TurnCore<MailStepFlowMachine>
    nonisolated let fixture: Fixture
    nonisolated let mailbox: TurnMailbox<MailStepFlowMachine.Mail>?
    nonisolated let hooks = MailStepHooks()

    init() {
        let fixture = Fixture()
        self.fixture = fixture
        let behavior = MailStepBehavior(definitions: MailStepFlowMachine.definitions(), hooks: hooks)
        let core = TurnCore(machine: MailStepFlowMachine(), behavior: behavior, queueLimit: 32,
                            maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
        core.onDiagnostic = { fixture.observe($0) }
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: Never) async -> MailStepFlowMachine.Input? { switch effect {} }
    func flush(_: consuming [Never]) {}

    var firstCaller: InputID? { core.read { $0.flows.records.values.first?.caller } }
    var unanswered: Int { core.stats.pendingWaiters }
    var lost: Int { core.read { $0.flows.lostWaits } }
    var lossesInMail: Int { core.read { $0.lossesInMail } }
    var looksInMail: [Int] { core.read { $0.looksInMail } }
    func end() { send(.step { host, turn in host.flowEndAll(&turn) }) }

    /// Replies to `caller` from a step (the reply claims its wait, and the `.answered` hook is
    /// queued) and posts a mail in the same step. The driver publishes the reply, steps the
    /// mail, then the hook: so the mail's two begins run while the hook is pending.
    /// After the two begins the mail runs `then`, still before the hook.
    func claimThenStepMail(_ caller: InputID, then: @escaping MailStepFlowMachine.Step = { _, _ in }) {
        send(.step { [self] _, turn in
            turn.reply(to: caller, .success(73))
            let posted = post { host, turn in
                #expect(turn.core.rt.settling[caller] != nil, "the mail didn't step before the hook")
                let before = host.flows.lostWaitLooks
                host.flowBegin(1, caller: nil, value: 0, &turn)
                let first = host.flows.lostWaitLooks
                host.flowBegin(1, caller: nil, value: 0, &turn)
                host.looksInMail = [first - before, host.flows.lostWaitLooks - first]
                host.lossesInMail = host.flows.lostWaits
                then(&host, &turn)
            }
            #expect(posted)
        })
    }

    var failure: String? { core.read { $0.flows.landFailure } }
    var callers: [InputID] { core.read { $0.flows.records.values.compactMap(\.caller).sorted { $0.raw < $1.raw } } }
    var seenFromAHook: [Int] { core.read { $0.seenFromAHook } }

    /// Replies to both callers from one step (each reply claims its wait and queues its
    /// `.answered` hook) and posts a mail that begins a flow: the check reads both removals
    /// there and holds each for its hook.
    func claimBothThenStepMail(_ first: InputID, _ second: InputID) {
        send(.step { [self] _, turn in
            turn.reply(to: first, .success(73))
            turn.reply(to: second, .success(74))
            let posted = post { host, turn in
                host.flowBegin(1, caller: nil, value: 0, &turn)
                #expect(turn.core.rt.barrierRemovalsHeld[first]?.count == 1)
                #expect(turn.core.rt.barrierRemovalsHeld[second]?.count == 1)
            }
            #expect(posted)
        })
    }

    /// What the lost-wait check holds in the core: its watches and both of its lists.
    var lostWaitState: Int { core.rt.watchedBarriers.count + core.rt.barrierRemovals.count + core.rt.barrierRemovalsHeld.values.reduce(0) { $0 + $1.count } }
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

    @Test("The end's walk takes an intact wait itself, on the commit and on the settlement", arguments: [false, true])
    func endWalkTakesAnIntactWait(settles: Bool) async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.measured { host, turn in
            host.failsCheck = settles
            host.flowEndAll(&turn)
            // In the walk's own step: the staged answer would mask a missing take once the
            // driver's reply claims the same wait.
            #expect(turn.core.barrierWaitersForTesting == 0)
        })
        let counts = actor.behavior.meter.snapshot
        // The end reads the host's check before its walk (#1263 r1, MF3), before the instance's
        // exit body (r2), and at its step's final check; a failed first read is recorded, and
        // nothing reads it again.
        try #require(counts.checks == (settles ? 1 : 3))
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) ==
                (settles ? "\(FlowError.landFailed("first failure", at: FlowPlace(link: 0, phase: .wait)))" : "\(TurnError.closed)"))
        // The walk took the wait itself: none was left for the driver to end through the hook.
        #expect(await actor.registrations == 0)
        #expect(await actor.strays == 0)
        // The check stopped for good at the end: no watch and no journaled removal is left.
        #expect(await actor.lostWaitState == 0)
    }

    @Test("A caller's wake takes its key's waits and files the peer's again")
    func wakeTakesAndFilesAgain() async throws {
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
        // Before the cancelled instance's exit body (#1263 r2, MF3), then the final check.
        try #require(counts.checks == 2)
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

    @Test("A release runs its predicate once, before its final check")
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
                return key == FlowBarrierKey(raw: 1)
            }, &turn)
        })
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == 1 && counts.predicates == 1)
        #expect(counts.latePredicates == 0)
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
        // No check ran in the hook's step, so nothing is "late" there: the totals.
        try #require(await actor.waitingForEnd)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure", at: FlowPlace(link: 0, phase: .running)))")
    }

    /// The hook's other arm: the caller's cancellation withdraws its wait after the failure
    /// was recorded. The caller has its cancellation from the core; the instance waits for the
    /// land's end like the timed-out one. What this pins is the arm's outcome and that the
    /// meter is on in it. It doesn't tell the halted branch from its absence: a withdrawal runs
    /// no seam either way (its exit is `.cancelled` with no seam read), and `exit` answers a
    /// recorded failure without the definitions. The timed-out case
    /// (`recordedFailureRunsNoSeamInTheWaitHook`) is the one that fails when the branch goes.
    @Test("After a recorded failure a withdrawn wait runs no seam either: the caller is cancelled, and the instance waits for the end")
    func recordedFailureRunsNoSeamForAWithdrawnWait() async throws {
        let actor = MeteredFlowActor()
        let call = Task {
            try await actor.sendAndWait(.step { host, turn in
                host.flowBegin(0, caller: turn.input, value: 7, &turn)
            }, cancellation: .cancelsCall)
        }
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        call.cancel()
        try #require(await actor.fixture.reach("wait hook stepped"))
        let counts = actor.behavior.meter.snapshot
        #expect(counts.drains == 0)
        #expect(counts.flags == 0)
        #expect(counts.definitions == 0)
        try #require(await actor.waitingForEnd)
        #expect(await raceHangBound(call).map(outcome) == "cancelled")
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await actor.recordCount == 0)
    }

    @Test("#1208: a default caller's begin doesn't read the drain predicate; a default trigger's reads it once")
    func aDefaultCallersBeginDoesntReadTheDrain() async throws {
        let actor = MeteredFlowActor()
        let call = Task {
            try await actor.sendAndWait(.measured { host, turn in
                host.flowBegin(0, caller: turn.input, value: 7, &turn)
            }, cancellation: .ignoresCancel)
        }
        defer { call.cancel() }
        try #require(await actor.fixture.reach("barrier wait #1"))
        let afterCaller = actor.behavior.meter.snapshot
        #expect(afterCaller.drains == 0)
        await actor.send(.measured { host, turn in
            host.flowBegin(turn.behavior.triggerStart, value: 7, &turn)
        })
        #expect(actor.behavior.meter.snapshot.drains - afterCaller.drains == 1)
        await actor.end()
        _ = await call.result
    }

    @Test("After a recorded failure a later begin leaves the parked caller to the end, which answers the failure")
    func recordedFailureLeavesAParkedCallerInALaterBegin() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.recordFailure()
        try #require(await actor.failure == "first failure")
        await actor.send(.measured { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        // The begin answered nobody: the parked caller still waits, for the end.
        #expect(await actor.unanswered == 1)
        // D48: no definition, drain predicate, cancel flag or final check is read.
        let counts = actor.behavior.meter.snapshot
        #expect(counts.definitions == 0)
        #expect(counts.drains == 0)
        #expect(counts.flags == 0)
        #expect(counts.checks == 0)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure", at: FlowPlace(link: 0, phase: .wait)))")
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
            #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure", at: nil))")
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

    @Test("2,000 begins next to 2,000 intact parked callers: the lost-wait check reads what changed")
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
                _ = turn.wait(own.caller, on: FlowBarrierKey(raw: refiledKey), holding: own.payload)
            }
        })
        try #require(await actor.registrations == 1)
        await actor.send(.measured { host, turn in
            host.flowEndAll(&turn)
                let remaining = turn.core.barrierKeysForTesting.map(\.raw)
            #expect(remaining == [refiledKey])
        })
        let counts = actor.behavior.meter.snapshot
        // Before the walk, before the exit body, and the step's final check (#1263 r1 and r2, MF3).
        try #require(counts.checks == 3)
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
    /// On key 1, the instance's own key, only the serial tells the two waits apart: a guard on
    /// the caller and the key would take the stray for the instance's wait there.
    @Test("A flow's payload waited again for the same caller that times out is counted and answered by the hook, and its instance doesn't move, on either key",
          arguments: [1, 2])
    func aWaitFiledAgainThatTimesOutDoesNotMoveTheInstance(refiledKey: Int) async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { _, turn in
            if let own = turn.release(where: { $0.raw == 1 }).first {
                _ = turn.wait(own.caller, on: FlowBarrierKey(raw: refiledKey), holding: own.payload, timeout: .seconds(5))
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
        // The step that recorded the failure dropped the watches: a wait that ends after it
        // (here the host's release takes it) is journaled nowhere, with no engine step needed.
        #expect(await actor.lostWaitState == 0)
        await actor.send(.step { _, turn in _ = turn.release(where: { $0.raw == 1 }) })
        #expect(await actor.lostWaitState == 0)
        await actor.send(.step { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(await actor.lost == 0)
        #expect(await actor.recordCount == 1)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure", at: FlowPlace(link: 0, phase: .wait)))")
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

    /// An engine step inside the hook, before it forwards: the ended wait's caller is still
    /// settling, so its removal is undecided there, not a loss. The hook then forwards, and
    /// the timeout ends the instance with its own exit.
    @Test("An engine step that runs inside a wait's hook before it forwards doesn't find that wait lost: the timeout's own exit answers",
          .enabled(if: lostWaitCheckIsBuilt))
    func anEngineStepInsideTheHookFindsNoLoss() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor, value: 5)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { host, _ in host.beginsBeforeForwarding = true })
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        #expect(await actor.lost == 0)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.deadline(link: 0))")
        // The removal held for the hook came back and is dropped: its record is gone.
        await actor.send(.step { host, turn in
            host.beginsBeforeForwarding = false
            host.flowBegin(1, caller: nil, value: 0, &turn)
        })
        #expect(await actor.lost == 0)
        #expect(await actor.recordCount == 0)
        await actor.end()
    }

    // The order only the driver makes: a reply claims a flow's wait (its `.answered` hook is
    // queued), and a mail's step runs before the hook.

    @Test("A removal whose hook is pending is read once by the lost-wait check and not again by the next step",
          .enabled(if: lostWaitCheckIsBuilt))
    func aPendingHooksRemovalIsNotReadAgain() async throws {
        let actor = MailStepFlowActor()
        let call = Task { try await actor.sendAndWait(.begin(1), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.firstCaller)
        await actor.claimThenStepMail(caller)
        #expect(await actor.looksInMail == [1, 0])
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "success 73")
    }

    /// Where the check stops for good while a removal is held for its hook: the end's step, or
    /// a step that records the first failure. The held removal goes with the rest, and the hook
    /// that returns afterwards hands nothing back.
    @Test("An end or a first failure while a removal is held for its hook drops it: the hook hands nothing back",
          .enabled(if: lostWaitCheckIsBuilt), arguments: [false, true])
    func aHeldRemovalIsDroppedWhereTheCheckStops(ends: Bool) async throws {
        let actor = MailStepFlowActor()
        let call = Task { try await actor.sendAndWait(.begin(1), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.firstCaller)
        await actor.claimThenStepMail(caller) { host, turn in
            #expect(turn.core.rt.barrierRemovals.isEmpty)
            #expect(turn.core.rt.barrierRemovalsHeld[caller]?.count == 1)
            if ends {
                host.flowEndAll(&turn)
            } else {
                host.failsCheck = true
                host.flowBegin(1, caller: nil, value: 0, &turn)
            }
            #expect(turn.core.rt.barrierRemovalsHeld.isEmpty)
        }
        if !ends { #expect(await actor.failure == "mail failure") }
        // The hook has returned by now.
        #expect(await actor.lostWaitState == 0)
        #expect(await actor.lost == 0)
        if !ends { await actor.end() }
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "success 73")
    }

    /// Two callers' removals are held, one per caller. The first caller's hook returns and
    /// posts a mail, which the driver steps before the second hook: only the first caller's
    /// entry has come back, and that mail's begin reads one entry, not two. A hand-back of
    /// every caller's entries would read the second's again while its hook is still pending.
    @Test("A hook hands back its own caller's held removal only: the other caller's stays held until its hook",
          .enabled(if: lostWaitCheckIsBuilt))
    func aHookHandsBackItsOwnCallersRemovalOnly() async throws {
        let actor = MailStepFlowActor()
        let one = Task { try await actor.sendAndWait(.begin(1), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("barrier wait #1"))
        let two = Task { try await actor.sendAndWait(.begin(1), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("barrier wait #2"))
        let callers = await actor.callers
        try #require(callers.count == 2)
        let (first, second) = (callers[0], callers[1])
        actor.hooks.onWaitEnded { [actor] caller in
            guard caller == first else { return }
            // Posted from the first hook: steps after it returns, before the second hook.
            _ = actor.post { host, turn in
                let ready = turn.core.rt.barrierRemovals.count
                let held = turn.core.rt.barrierRemovalsHeld[second]?.count ?? 0
                let before = host.flows.lostWaitLooks
                host.flowBegin(1, caller: nil, value: 0, &turn)
                host.seenFromAHook = [ready, held, host.flows.lostWaitLooks - before]
            }
        }
        await actor.claimBothThenStepMail(first, second)
        await actor.send(.step { _, _ in })
        // One entry ready (the first caller's), one still held (the second's), one read.
        #expect(await actor.seenFromAHook == [1, 1, 1])
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(one).map(outcome) == "success 73")
        #expect(await raceHangBound(two).map(outcome) == "success 74")
    }

    @Test("A step's record of what it ended keeps no set for one exit, and answers the same for one and for many")
    func stagingIndexesFromTheSecondExit() {
        var staging = FlowStaging<MeteredFlowMachine>()
        let ids = (1...3).map { FlowInstanceID(raw: $0) }
        let record = FlowRecord<MeteredFlowMachine>(definition: 1, link: 0, value: 7, call: 7)
        #expect(!staging.hasRemoved(ids[0]))
        staging.remove(ids[0], record)
        // One exit: the array answers, and nothing was allocated for the set.
        #expect(staging.hasRemoved(ids[0]) && !staging.hasRemoved(ids[1]))
        #expect(staging.removedIndexCount == 0)
        staging.remove(ids[1], record)
        staging.remove(ids[2], record)
        #expect(staging.removed.map(\.0) == ids)
        #expect(staging.removedIndexCount == 3)
        #expect(ids.allSatisfy(staging.hasRemoved))
        #expect(!staging.hasRemoved(FlowInstanceID(raw: 4)))
    }

    /// The step's own record of what it ended is what keeps the check off an instance the
    /// step is ending: the host took the flow's wait outside the engine, and the caller's wake
    /// then exits the instance as cancelled, in a step with no write and no consumed wait for
    /// it. The check must not find the same instance lost and exit it a second time.
    @Test("A wake that ends an instance whose wait was taken outside the engine ends it once: one exit, one answer, no loss")
    func aWakeAfterAnOutsideReleaseEndsTheInstanceOnce() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.caller)
        await actor.send(.step { _, turn in _ = turn.release(where: { $0.raw == 1 }) })
        try #require(await actor.registrations == 0)
        await actor.send(.step { host, turn in
            host.cancelled = caller
            host.flowCallerWake(caller, &turn)
        })
        #expect(await actor.lost == 0)
        #expect(await actor.recordCount == 0)
        #expect(await actor.exitLog.count <= 1, "the instance exited twice")
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "cancelled")
        // The removal the wake's step had in hand is dropped at the next step: no late loss.
        await actor.send(.step { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(await actor.lost == 0)
        #expect(await actor.endedTwice == 0)
        await actor.end()
    }

    /// A removal held inside its own timeout's hook (the hook begins a flow before it forwards,
    /// or instead of forwarding) is handed back once: read once in the hook, once at the next
    /// engine step, and by no step after that. Forwarded, the timeout's exit answered and the
    /// second read drops it; not forwarded, the second read finds the loss.
    @Test("A removal held inside its timeout's hook is handed back exactly once",
          .enabled(if: lostWaitCheckIsBuilt), arguments: [false, true])
    func aHeldRemovalIsHandedBackOnce(forwards: Bool) async throws {
        let actor = MeteredFlowActor()
        let call = park(actor, value: 5)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { host, _ in
            host.beginsBeforeForwarding = true
            host.forwardsWaitEnded = forwards
        })
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        #expect(await actor.lost == 0)
        #expect(await actor.lostWaitLooks == 1)
        #expect(await actor.watchMatchesLiveWaits)
        await actor.send(.step { host, turn in
            host.beginsBeforeForwarding = false
            host.flowBegin(1, caller: nil, value: 0, &turn)
        })
        #expect(await actor.lostWaitLooks == 2)
        #expect(await actor.lost == (forwards ? 0 : 1))
        await actor.send(.step { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(await actor.lostWaitLooks == 2)
        #expect(await actor.lost == (forwards ? 0 : 1))
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == (forwards ? "\(FlowError.deadline(link: 0))" : "\(FlowError.waitLost(link: 0))"))
        await actor.end()
    }

    /// The timeout's own step records the first failure: its removal was held for the hook in
    /// that step's part 1, and the settlement that records the failure drops it, so the hook's
    /// return revives nothing.
    @Test("A timeout whose step records the first failure leaves no journal entry behind",
          .enabled(if: lostWaitCheckIsBuilt))
    func aTimeoutThatRecordsTheFailureLeavesNoJournal() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor, value: 5)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { host, _ in host.failsCheck = true })
        actor.clock.release(through: 5)
        try #require(await actor.fixture.reach("wait hook stepped"))
        #expect(await actor.failure == "first failure")
        #expect(await actor.waitingForEnd)
        #expect(await actor.lostWaitState == 0)
        #expect(await actor.lost == 0)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(FlowError.landFailed("first failure", at: FlowPlace(link: 0, phase: .running)))")
    }

    /// A reply to a flow's caller from outside the engine claims its wait: the hook leaves the
    /// instance on record, so its wait is lost. Not while the hook is pending (the mail's
    /// begins), and not forgotten after it: the first engine step after the hook finds it. The
    /// caller's first reply stays its answer.
    @Test("A removal whose hook is pending is neither found lost early nor forgotten: the step after the hook finds it",
          .enabled(if: lostWaitCheckIsBuilt))
    func aPendingHooksRemovalIsDecidedAfterTheHook() async throws {
        let actor = MailStepFlowActor()
        let call = Task { try await actor.sendAndWait(.begin(1), cancellation: .ignoresCancel) }
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.firstCaller)
        await actor.claimThenStepMail(caller)
        #expect(await actor.lossesInMail == 0)
        await actor.send(.step { host, turn in host.flowBegin(1, caller: nil, value: 0, &turn) })
        #expect(await actor.lost == 1)
        await actor.end()
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "success 73")
    }

    /// The commit files a peer again only when it took that peer's wait. The registration is
    /// removed here between the selection and the commit, which no engine step can do; a
    /// commit that filed the peer anyway would leave a wait nobody picked.
    @Test("A peer whose staged take missed isn't filed again by the commit")
    func aPeerWhoseTakeMissedIsNotFiledAgain() async throws {
        let actor = MeteredFlowActor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.step { host, turn in
            guard let (id, record) = host.flows.records.first, let caller = record.caller,
                  let picked = turn.registration(of: caller) else {
                Issue.record("no parked instance to pick")
                return
            }
            #expect(turn.take([picked]).count == 1)
            var staging = FlowStaging<MeteredFlowMachine>()
            staging.takes = [picked]
            staging.rewaits = [id]
            host.commit(&staging, &turn)
            #expect(turn.registration(of: caller) == nil)
        })
        await actor.end()
        try #require(await actor.unanswered == 0)
        _ = await raceHangBound(call)
    }

    /// The table is seeded so that the records' order is the reverse of their callers' order,
    /// whatever the dictionary's hash seed: the two parked instances swap callers.
    @Test("A release queues its resumes oldest caller first, not in the table's order")
    func releaseQueuesItsResumesOldestCallerFirst() async throws {
        let actor = MeteredFlowActor()
        let first = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let second = park(actor)
        try #require(await actor.fixture.reach("barrier wait #2"))
        await actor.send(.step { host, turn in
            let encounter = host.flows.records.map(\.key)
            let callers = host.flows.records.values.compactMap(\.caller).sorted { $0.raw > $1.raw }
            let picked = callers.compactMap { turn.registration(of: $0) }
            guard encounter.count == 2, picked.count == 2 else {
                Issue.record("expected two parked instances and their registrations")
                return
            }
            #expect(turn.take(picked).count == 2)
            for (id, caller) in zip(encounter, callers) {
                guard var record = host.flows.records[id], let key = record.waitKey,
                      case .waiting = turn.registerWait(caller, on: key, holding: .flow(id), limit: nil),
                      let registration = turn.registration(of: caller) else {
                    Issue.record("could not seed the swapped registration")
                    return
                }
                record.caller = caller
                record.waitSerial = registration.serial
                host.flows.records[id] = record
            }
            host.flowRelease(where: { _ in true }, &turn)
            #expect(turn.core.rt.releasable == Array(encounter.reversed()))
        })
        await actor.end()
        try #require(await actor.unanswered == 0)
        _ = await raceHangBound(first)
        _ = await raceHangBound(second)
    }
}

/// Whether the engine's lost-wait check is compiled in (`FlowHost.endLostWaits`, debug builds).
#if DEBUG
private let lostWaitCheckIsBuilt = true
#else
private let lostWaitCheckIsBuilt = false
#endif
