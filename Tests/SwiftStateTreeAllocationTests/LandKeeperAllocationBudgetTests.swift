// Tests/SwiftStateTreeAllocationTests/LandKeeperAllocationBudgetTests.swift
//
// Allocation budgets: the exact number of heap allocations one keeper turn makes, asserted as
// an integer. A whole-scenario benchmark's per-iteration mean can't resolve a fraction of an
// allocation from run-to-run spread (#887); a count taken on the turn's own thread, between
// its "turn-begin" and "turn-end" probes, has no spread. The probes bracket one synchronous
// segment, so every allocation counted is the turn's, made on the keeper's executor thread.
//
// What a budget counts: calls to the six interposed functions (malloc, calloc, realloc,
// memalign, aligned_alloc, posix_memalign) made on the turn's thread between its "turn-begin"
// and "turn-end" probes. A `realloc(p, 0)` that only frees counts too. Not counted: free,
// valloc, pvalloc, reallocarray and glibc's internal allocations, other threads, and anything
// after "turn-end" (the record hand-off, the caller's result bookkeeping).
//
// A live keeper runs its turns on the turn core, which fires its own "turn-begin" and
// "turn-end" (KeeperMachine, KeeperModel+Drivers).
//
// Release on Linux (glibc) only: the A/B measures release, debug counts differ, and the counter
// replaces glibc's allocation functions. There the suite runs and requires the counter, so a
// lost interposer fails instead of skipping; elsewhere it is disabled. CI runs it in its release
// keeper step, which also checks that both budget tests passed by name.
//
// A budget that fails low is a saving: lower the budget in the same change. A budget that
// fails high needs the new allocation named in the change and the budget comment updated.
// To name them, rerun with ALLOCATION_COUNTER_TRACE=1: each counted allocation writes its
// backtrace to the runner's stderr, which `swift test` forwards on its stdout (capture with
// `2>&1`; `swift demangle`; `llvm-symbolizer --inlining` for inlined frames).

import CAllocationCounter
import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns

#if canImport(Glibc) && !DEBUG
/// Release on glibc: the budgets run here, and require the counter.
private let budgetsRequired = true
#else
private let budgetsRequired = false
#endif

/// The counter test's allocation, kept in a global so the optimizer can't drop it.
private final class AllocationCounterBox {}
nonisolated(unsafe) private var allocationCounterSink: AllocationCounterBox?

@StateNodeBuilder
struct AllocationBudgetState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@Payload
struct AllocationBudgetAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct AllocationBudgetAction: ActionPayload {
    typealias Response = AllocationBudgetAck
    let value: Int
}

/// Counts each turn's allocations on the thread that runs it: armed at "turn-begin", read at
/// "turn-end". The probe runs synchronously inside the turn, on the keeper's executor. A
/// "turn-begin" on an armed thread (a pair that never closed) or a "turn-end" on an unarmed one
/// (a pair split across threads, or a second end) is counted as a pairing error.
private final class TurnAllocationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int64] = []
    private var pairingErrors: [String] = []

    func probe(_ label: String) {
        switch label {
        case "turn-begin":
            if allocation_counter_arm() != 0 {
                lock.withLock { pairingErrors.append("turn-begin on an armed thread") }
            }
        case "turn-end":
            let count = allocation_counter_disarm()
            lock.withLock {
                if count < 0 {
                    pairingErrors.append("turn-end on an unarmed thread")
                } else {
                    counts.append(count)
                }
            }
        default:
            break
        }
    }

    var all: [Int64] { lock.withLock { counts } }
    var errors: [String] { lock.withLock { pairingErrors } }
}

@Suite("Keeper turn allocation budgets", .enabled(if: budgetsRequired, "release build on Linux (glibc) only"))
struct LandKeeperAllocationBudgetTests {
    /// Turns run before counting: first-turn growth (tables, buffers) is not a turn's cost.
    static let warmupTurns = 8
    /// Turns counted: every one must equal the budget.
    static let countedTurns = 32

    /// One handler call's allocations, the same in every turn that runs a handler:
    /// - `makeContext`'s three output closures (emit, sync now, broadcast-only sync): 3;
    /// - `withHandlerStep`'s `DeterministicRngService`: 1;
    /// - `openStepScope`'s `StepScope`, its `NSLock`, and the lock's mutex storage: 3.
    static let handlerCallBudget: Int64 = 7

    /// An empty tick turn is one handler call and nothing else (Swift 6.4.3, Linux x86_64;
    /// measured on the core in a release build at 6ffa8a00, Review r1 on #1074, MF1).
    static let emptyTickTurnBudget: Int64 = handlerCallBudget

    /// A tickless action turn: the handler call, plus the action's apply path in
    /// `inputTurnBody` (`applyInputs`, inlined): 2. Removing the executed item from the pending
    /// queue allocates nothing (`removePendingItems`, a linear match for a small batch).
    ///
    /// The 2, traced (#1097, Swift 6.4.3, Linux x86_64, release, at 58d030fa): an `Array.append`
    /// that grows a fresh array in `applyPendingItem`, and a `Dictionary` resize in
    /// `applyInputs`. Both are per-turn growth of a new collection, so a reserved or reused one
    /// would save them. The handler call's 7 traced as listed above (`openStepScope` shows as
    /// its two allocations plus `NSLock.init`).
    static let ticklessActionTurnBudget: Int64 = handlerCallBudget + 2

    /// Runs `turns` awaited turns through `step` and returns the counted samples. Each turn
    /// must leave exactly one sample and no pairing error: an extra pair in one turn and a
    /// missing one in another don't cancel out.
    private static func countTurns(
        _ log: TurnAllocationLog,
        _ step: (Int) async throws -> Void
    ) async throws -> [Int64] {
        var turnsWithoutOneSample: [Int] = []
        for index in 0..<(warmupTurns + countedTurns) {
            let before = log.all.count
            try await step(index)
            if log.all.count != before + 1 { turnsWithoutOneSample.append(index) }
        }
        #expect(turnsWithoutOneSample.isEmpty, "turns without exactly one turn-begin/turn-end pair: \(turnsWithoutOneSample)")
        #expect(log.errors.isEmpty, "\(log.errors)")
        return Array(log.all.dropFirst(warmupTurns))
    }

    @Test("The counter flags a double arm and an unarmed disarm, and counts only while armed")
    func counterPairing() throws {
        try #require(allocation_counter_is_available() == 1, "the allocation functions are not replaced: the budgets would measure nothing")
        #expect(allocation_counter_disarm() == -1, "a disarm with no arm")
        // While armed, only plain calls: an `#expect` allocates, so the results are checked
        // after the disarm.
        let firstArm = allocation_counter_arm()
        let secondArm = allocation_counter_arm()
        // A store to a global can't be optimized away: one object, one allocation.
        allocationCounterSink = AllocationCounterBox()
        let counted = allocation_counter_disarm()
        #expect(firstArm == 0)
        #expect(secondArm == -1, "a second arm on an armed thread")
        #expect(counted == 1, "the one object allocated between arm and disarm")
        #expect(allocation_counter_disarm() == -1, "a second disarm")
    }

    @Test("A tick turn with an empty tick handler, no inputs and no transport allocates its budget")
    func emptyTickTurn() async throws {
        try #require(allocation_counter_is_available() == 1, "the allocation functions are not replaced: the budgets would measure nothing")
        let land = Land("allocation-budget-tick", using: AllocationBudgetState.self) {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
        let keeper = LandKeeper<AllocationBudgetState>(
            definition: land, initialState: AllocationBudgetState(),
            autoStartLoops: false, landID: "allocation-budget-tick:1"
        )
        let log = TurnAllocationLog()
        await keeper.setInTurnProbeForTesting { log.probe($0) }
        let counted = try await Self.countTurns(log) { _ in
            await keeper.stepTickOnce()
        }
        let budget = Self.emptyTickTurnBudget
        // Logged on a pass too, so a measurement run reads the counts without a failure.
        print("allocation budget: empty tick turn: \(counted)")
        #expect(counted == [Int64](repeating: budget, count: Self.countedTurns), "\(counted)")
    }

    @Test("A tickless action turn with a writing handler allocates its budget")
    func ticklessActionTurn() async throws {
        try #require(allocation_counter_is_available() == 1, "the allocation functions are not replaced: the budgets would measure nothing")
        let land = Land("allocation-budget-action", using: AllocationBudgetState.self) {
            Rules {
                HandleAction(AllocationBudgetAction.self) { state, action, _ in
                    state.value = action.value
                    return AllocationBudgetAck(ok: true)
                }
            }
        }
        let keeper = LandKeeper<AllocationBudgetState>(
            definition: land, initialState: AllocationBudgetState(),
            autoStartLoops: false, landID: "allocation-budget-action:1"
        )
        let player = PlayerID("p1"), client = ClientID("c1"), session = SessionID("s1")
        try await keeper.join(playerID: player, clientID: client, sessionID: session)
        let log = TurnAllocationLog()
        await keeper.setInTurnProbeForTesting { log.probe($0) }
        let counted = try await Self.countTurns(log) { index in
            _ = try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: AllocationBudgetAction.self),
                               payload: AnyCodable(AllocationBudgetAction(value: index))),
                playerID: player, clientID: client, sessionID: session
            )
        }
        let budget = Self.ticklessActionTurnBudget
        // Logged on a pass too, so a measurement run reads the counts without a failure.
        print("allocation budget: tickless action turn: \(counted)")
        #expect(counted == [Int64](repeating: budget, count: Self.countedTurns), "\(counted)")
    }
}

extension LandKeeperAllocationBudgetTests {
    @Test("A domain push allocates nothing on first use, nested or repeated")
    func domainPushAllocations() async throws {
        try #require(allocation_counter_is_available() == 1)
        try await Self.checkPushes(on: TurnDomain())
    }

    private static func checkPushes(on domain: isolated TurnDomain) throws {
        // Construction allocates the links. Measure the first push before any warm-up.
        let outer = DomainBinding(domain), sibling = DomainBinding(domain)
        var control: AllocationCounterBox?
        for index in 0...Self.countedTurns {
            try measurePush(outer, parent: nil, index: index, control: &control)
            try measurePush(sibling, parent: outer, index: index, control: &control)
            sibling.pop()
            #expect(domain.delivery.top == ObjectIdentifier(outer))
            outer.pop()
            #expect(domain.delivery.top == nil)
        }
        try measurePush(outer, parent: nil, index: -1, control: &control)
        #expect(control != nil)
        outer.pop()
    }

    // Keep the pushed identity observable by the caller. The control stores
    // one escaping object while armed, with the assertions after disarm.
    @inline(never)
    private static func measurePush(
        _ link: DomainBinding, parent: DomainBinding?, index: Int, control: inout AllocationCounterBox?
    ) throws {
        let armed = allocation_counter_arm()
        link.push()
        if index == -1 { control = AllocationCounterBox() }
        let count = allocation_counter_disarm()
        try #require(armed == 0)
        #expect(count == (index == -1 ? 1 : 0), "push \(index), nested \(parent != nil)")
        #expect(link.previous == parent.map(ObjectIdentifier.init))
        #expect(link.delivery.top == ObjectIdentifier(link))
    }
}

// MARK: - 0a R15: an empty hand-off allocates nothing (#546 B3-1c 0a)

extension LandKeeperAllocationBudgetTests {
    @Test("R15: an owing core's entry with nothing owed allocates exactly what a Never core's entry does")
    func emptyHandOffAllocatesNothing() async throws {
        try #require(allocation_counter_is_available() == 1)
        let owing = OwingNothingActor(), never = NeverOwesActor()
        for _ in 0..<8 { _ = await owing.countEntry(); _ = await never.countEntry() }
        var owingCounts: [Int64] = [], neverCounts: [Int64] = []
        for _ in 0..<Self.countedTurns {
            owingCounts.append(await owing.countEntry())
            neverCounts.append(await never.countEntry())
        }
        print("allocation budget: empty hand-off: owing \(owingCounts.first ?? -1), never \(neverCounts.first ?? -1)")
        #expect(owingCounts == neverCounts, "owing \(owingCounts) vs never \(neverCounts)")
        #expect(await owing.handOffs == 8 + Self.countedTurns, "one hand-off per entry")
    }
}

extension LandKeeperAllocationBudgetTests {
    @Test("Host work registration, transfer, observation and parks allocate nothing on first use or reuse")
    func hostWorkAllocations() throws {
        try #require(allocation_counter_is_available() == 1)
        let registry = HostWorkRegistry()
        let a = HostWorkCategory(), b = HostWorkCategory()
        var control: AllocationCounterBox?
        for index in 0...Self.countedTurns {
            // Also cover transferring with an installed observer, without a waiter wake.
            if index == 1 { registry.observeTransfers({}) }
            try Self.measureHostWork(registry, a, b, index: index, control: &control)
        }
        try Self.measureHostWork(registry, a, b, index: -1, control: &control)
        #expect(control != nil)
    }

    @inline(never)
    private static func measureHostWork(
        _ registry: HostWorkRegistry, _ a: HostWorkCategory, _ b: HostWorkCategory,
        index: Int, control: inout AllocationCounterBox?
    ) throws {
        // Keep the same registrations and snapshots alive across measurements.
        // Assertions and failure messages run only after the counter stops.
        func measure<T>(_ operation: String, expected: Int64 = 0, _ body: () -> T) throws -> T {
            let armed = allocation_counter_arm()
            let value = body()
            let count = allocation_counter_disarm()
            try #require(armed == 0)
            #expect(count == expected, "host work sample \(index), \(operation)")
            return value
        }

        let first = try measure("begin first") { registry.begin(a) }
        let second = try measure("begin second") { registry.begin(b) }
        let accepted = try measure("accepted") { first.accepted() }
        let park = try measure("park") { registry.park(second, owner: 1, while: { true }) }
        let held = try measure("observe held") { registry.observe() }
        let released = try measure("release") { park.map { registry.release($0) } }
        let replied = try measure("replied") { first.replied() }
        let busy = try measure("observe busy") { registry.observe() }
        let counts = try measure("category reads") { (busy[a].busy, busy[b].busy) }
        let endedFirst = try measure("end first") { registry.end(first) }
        let endedSecond = try measure("end second") { registry.end(second) }
        if index == -1 {
            try measure("positive control", expected: 1) { control = AllocationCounterBox() }
        }
        #expect(accepted && released == true && replied && endedFirst && endedSecond)
        #expect(held.outstanding == 2 && held.isAtRest)
        #expect(counts.0 == 1 && counts.1 == 1)
    }
}
