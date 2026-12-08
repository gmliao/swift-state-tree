// P15 (#1157): Codex's design probes, as run. Two files in the run: this one's first part is
// Tests/SwiftStateTurnsTests/Design1157ProbeTests.swift, and the part after the marker below is
// Tests/SwiftStateTurnsTests/Support/Design1157ProbeMachine.swift.
#if DEBUG
import Foundation
@testable import SwiftStateTurns
import Testing

// Test-only witnesses are scoped to one synchronous engine invocation. The driver, the
// next queued resume and parallel test cases cannot contribute to that invocation's counts.
final class Design1157Meter: @unchecked Sendable {
    @TaskLocal static var current: Design1157Meter? = nil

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

actor Design1157Actor: TurnActor {
    let core: TurnCore<Design1157Machine>
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    nonisolated let behavior: Design1157Behavior

    init() {
        let fixture = Fixture()
        let clock = TestClock(fixture: fixture)
        let behavior = Design1157Behavior(fixture)
        self.fixture = fixture
        self.clock = clock
        self.behavior = behavior
        let core = TurnCore(machine: Design1157Machine(), behavior: behavior, queueLimit: 4096,
                            maxReleasesPerBatch: 16, clock: clock)
        core.onDiagnostic = { fixture.observe($0) }
        self.core = core
    }

    @concurrent nonisolated func perform(_ seam: FlowSeam) async -> Design1157Machine.Input? {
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

    func recordFailure() {
        send(.step { host, turn in
            host.failsCheck = true
            host.flowRelease(where: { _ in false }, &turn)
            host.failsCheck = false
        })
    }

    func end() { send(.step { host, turn in host.flowEndAll(&turn) }) }
}

@Suite("Design1157Probe")
struct Design1157ProbeTests {
    private func park(_ actor: Design1157Actor, value: Int = 7) -> Task<Int, any Error> {
        Task {
            try await actor.sendAndWait(.step { host, turn in
                host.flowBegin(0, caller: turn.input, value: value, &turn)
            }, cancellation: .ignoresCancel)
        }
    }

    @Test("Design1157Probe intact wait through either end walk", arguments: [false, true])
    func Design1157ProbeIntactWaitDoesNotCompareHostKeysAfterFinalCheck(settles: Bool) async throws {
        let actor = Design1157Actor()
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
    }

    @Test("Design1157Probe wake takes and re-files without calling the host key")
    func Design1157ProbeWakeTakesBeforeTheFinalCheck() async throws {
        let actor = Design1157Actor()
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

    @Test("Design1157Probe release predicate runs before the final check")
    func Design1157ProbeReleasePredicateRunsBeforeTheFinalCheck() async throws {
        let actor = Design1157Actor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        await actor.send(.measured { host, turn in
            host.flowRelease(where: { key in
                Design1157Meter.current?.update {
                    $0.predicates += 1
                    if $0.checks > 0 { $0.latePredicates += 1 }
                }
                return key == Design1157Key(raw: 1)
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

    @Test("Design1157Probe recorded failure stops user code in the wait hook")
    func Design1157ProbeRecordedFailureStopsUserCodeInWaitHook() async throws {
        let actor = Design1157Actor()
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

    @Test("Design1157Probe recorded failure stops key comparisons in a later begin")
    func Design1157ProbeRecordedFailureStopsHostKeyComparisonsInLaterSteps() async throws {
        let actor = Design1157Actor()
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

    @Test("Design1157Probe live deliveries skip eager definition lookups after failure", arguments: Delivery.allCases)
    func Design1157ProbeRecordedFailureStopsDefinitionLookups(_ delivery: Delivery) async throws {
        let actor = Design1157Actor()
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

    @Test("Design1157Probe halted typed starts skip their owner lookup", arguments: [false, true])
    func Design1157ProbeRecordedFailureStopsTypedStartLookup(caller: Bool) async throws {
        let actor = Design1157Actor()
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

    @Test("Design1157Probe a successful release detects a lost wait")
    func Design1157ProbeASuccessfulFlowReleaseDetectsALostWait() async throws {
        let actor = Design1157Actor()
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

    @Test("Design1157Probe scan cost with 2,000 intact parked callers")
    func Design1157ProbeScanCost() async throws {
        let actor = Design1157Actor()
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
        await actor.end()
        try #require(await actor.unanswered == 0)
        for task in parked { _ = await task.result }
    }

    @Test("Design1157Probe distinguishes keys for the same caller and handed-back payload", arguments: [1, 2])
    func Design1157ProbeOwnsWaitDistinguishesKeysForTheSameCallerAndPayload(refiledKey: Int) async throws {
        let actor = Design1157Actor()
        let call = park(actor)
        try #require(await actor.fixture.reach("barrier wait #1"))
        let caller = try #require(await actor.caller)
        await actor.send(.step { _, turn in
            if let own = turn.release(where: { $0.raw == 1 }).first {
                #expect(own.caller == caller)
                #expect(own.payload.flow != nil)
                _ = turn.wait(own.caller, on: Design1157Key(raw: refiledKey), holding: own.payload)
            }
        })
        try #require(await actor.registrations == 1)
        await actor.send(.measured { host, turn in
            host.flowEndAll(&turn)
            // In this step, before the driver publishes the caller's reply and steps the hook.
            // Reading the raw values avoids comparing our instrumented key in the assertion.
            let remaining = turn.core.barrierKeysForTesting.map(\.raw)
            // Both arms have a fresh registration. Only the original key still matches.
            #expect(remaining == (refiledKey == 1 ? [] : [2]))
        })
        let counts = actor.behavior.meter.snapshot
        try #require(counts.checks == 1)
        #expect(counts.lateComparisons == 0)
        try #require(await actor.unanswered == 0)
        #expect(await raceHangBound(call).map(outcome) == "\(TurnError.closed)")
    }
}
#endif

// ===== Support/Design1157ProbeMachine.swift =====
#if DEBUG
@testable import SwiftStateTurns

@PlainData
struct Design1157Key: Hashable, Sendable {
    var raw: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
        Design1157Meter.current?.update {
            $0.comparisons += 1
            if $0.checks > 0 { $0.lateComparisons += 1 }
        }
        return lhs.raw == rhs.raw
    }

    func hash(into hasher: inout Hasher) {
        Design1157Meter.current?.update { if $0.checks > 0 { $0.lateHashes += 1 } }
        hasher.combine(raw)
    }
}

struct Design1157Behavior: Sendable {
    typealias Host = Design1157Machine
    let fixture: Fixture
    let meter = Design1157Meter()
    let definitions: [FlowDefinition<Host>]
    let callerStart: FlowStart<Host, FlowCaller, Int>
    let triggerStart: FlowStart<Host, FlowTrigger, Int>

    init(_ fixture: Fixture) {
        self.fixture = fixture
        func definition(_ name: String, _ links: [FlowLink<Host>], caller: Bool) -> FlowDefinition<Host> {
            FlowDefinition(name: name, links: links, call: FlowTypeCheck(Int.self), hasCaller: caller,
                           onDrain: { _, _ in .failed(TurnError.closed) },
                           onSuperseded: { _, _ in .failed(TurnError.closed) },
                           onCancelled: { _, _ in .failed(CancellationError()) },
                           onFailure: { _, _, error in .failed(error) })
        }
        var set = FlowSet<Host>()
        callerStart = set.add(TypedFlow<Host, FlowCaller, Int>(definition: definition("park", [
            .gate("wait", maxRuns: 2) { _, value, wake in
                let timed = (value as? Int) == 5
                return wake.isFirst ? .wait(Design1157Key(raw: 1), timeout: timed ? .seconds(5) : nil) : .open(value)
            },
        ], caller: true)))
        triggerStart = set.add(TypedFlow<Host, FlowTrigger, Int>(definition: definition("unrelated", [], caller: false)))
        let prepare: FlowLink<Host> = .prepare("work", deadline: .seconds(10), runsIn: .inputTurn,
                                               prepare: { _, _ in 7 },
                                               decision: FlowDecision(validate: { _, value in .accept(value) },
                                                                      apply: { _, value, _ in value }))
        definitions = set.definitions + [definition("delivery", [prepare], caller: false)]
    }
}

@PlainData
@TurnMachine
struct Design1157Machine: FlowHost {
    typealias Step = @Sendable (inout Design1157Machine, inout Turn<Design1157Machine>) -> Void
    enum Input: Sendable {
        case step(Step)
        case measured(Step)
        case resume(FlowInstanceID)
        case result(FlowSeam)
    }
    typealias Effect = FlowSeam
    typealias Output = Int
    typealias Key = FlowInstanceID
    typealias Reply = Int
    typealias BarrierKey = Design1157Key
    typealias BarrierPayload = FlowWait<Never>
    typealias FlowRequest = Int
    typealias Behavior = Design1157Behavior

    var flows: FlowTable<Design1157Machine> = FlowTable()
    var failsCheck: Bool = false
    var cancelled: InputID?
    var pending: [UInt64] = []

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .step(let step): step(&self, &turn)
        case .measured(let step):
            Design1157Meter.$current.withValue(turn.behavior.meter) { step(&self, &turn) }
        case .resume(let instance): flowResume(instance, &turn)
        case .result(let seam):
            Design1157Meter.$current.withValue(flows.landFailure == nil ? nil : turn.behavior.meter) {
                flowResult(seam, .success(7), &turn)
            }
            turn.behavior.fixture.open("result stepped")
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>) {
        Design1157Meter.$current.withValue(flows.landFailure == nil ? nil : turn.behavior.meter) {
            _ = flowAbandoned(request, why, &turn)
        }
        turn.behavior.fixture.open("abandonment stepped")
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<Self>) {
        if case .result(let seam) = input { flowLateResult(seam) }
        turn.behavior.fixture.open("late result stepped")
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>) {
        Design1157Meter.$current.withValue(flows.landFailure == nil ? nil : turn.behavior.meter) {
            _ = flowWaitEnded(ended, why, &turn)
        }
        turn.behavior.fixture.open("wait hook stepped")
    }

    static func flowDefinitions(_ behavior: Behavior) -> [FlowDefinition<Self>] {
        Design1157Meter.current?.update { $0.definitions += 1 }
        return behavior.definitions
    }
    static func flowKey(_ instance: FlowInstanceID) -> Key { instance }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .resume(instance) }
    static func flowEffect(_ seam: FlowSeam, _ request: Int) -> Effect { seam }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining() -> Bool {
        Design1157Meter.current?.update { $0.drains += 1 }
        return false
    }
    func flowCallerFlag(_ caller: InputID, _ behavior: Behavior) -> Bool {
        Design1157Meter.current?.update { $0.flags += 1 }
        return caller == cancelled
    }
    func flowFinalCheck(_ behavior: Behavior) -> String? {
        Design1157Meter.current?.update { $0.checks += 1 }
        return failsCheck ? "first failure" : nil
    }
    mutating func flowReleaseHold(_: String, of _: FlowInstanceID) {}
    mutating func flowAppendInputTurn(_ sequence: UInt64) { pending.append(sequence) }
    mutating func flowTakePendingInputTurns() -> [UInt64] {
        defer { pending.removeAll() }
        return pending
    }
}
#endif
