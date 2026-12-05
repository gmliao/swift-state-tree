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
// The budgets are per keeper path. Since #700 K2-2's 4d-5 a live keeper runs its turns on the
// turn core, which fires its own "turn-begin" and "turn-end" (KeeperMachine, KeeperModel+Drivers):
// the core's budgets are the production ones. The actor path's budgets stay as the reference the
// cutover's cost is read against, until K2-3 deletes that path.
//
// Release on Linux (glibc) only: the A/B measures release, debug counts differ, and the counter
// replaces glibc's allocation functions. There the suite runs and requires the counter, so a
// lost interposer fails instead of skipping; elsewhere it is disabled. CI runs it in its release
// keeper step, which also checks that both budget tests passed by name.
//
// A budget that fails low is a saving: lower the budget in the same change. A budget that
// fails high needs the new allocation named in the change and the budget comment updated.
// To name them, rerun with ALLOCATION_COUNTER_TRACE=1: each counted allocation writes its
// backtrace to stderr (`swift demangle`; `llvm-symbolizer --inlining` for inlined frames).

import CAllocationCounter
import Foundation
import Testing
@testable import SwiftStateTree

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

/// The keeper path a budget test runs on: the core (production) or the actor (reference).
enum AllocationBudgetPath: String, CaseIterable, Sendable {
    case core, actor
    var path: LandKeeperPath { self == .actor ? .actor : .core }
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

    /// An empty tick turn on the actor path is one handler call and nothing else (Swift 6.4.3,
    /// Linux x86_64).
    static let emptyTickTurnBudget: Int64 = handlerCallBudget

    /// The core path's budgets (Review r1 on #1074, MF1): equal to the actor's, measured in a
    /// release build on Linux x86_64 with Swift 6.4.3 at 6ffa8a00 (empty tick turn 7, tickless
    /// action turn 10, every counted turn on both paths).
    static let coreEmptyTickTurnBudget: Int64 = emptyTickTurnBudget
    static let coreTicklessActionTurnBudget: Int64 = ticklessActionTurnBudget

    /// A tickless action turn: the handler call, plus the action's apply path in
    /// `inputTurnBody` (`applyInputs`, inlined): 3. Removing the executed item from the pending
    /// queue allocates nothing (`removePendingItems`, a linear match for a small batch).
    static let ticklessActionTurnBudget: Int64 = handlerCallBudget + 3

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

    @Test("A tick turn with an empty tick handler, no inputs and no transport allocates its budget", arguments: AllocationBudgetPath.allCases)
    func emptyTickTurn(_ path: AllocationBudgetPath) async throws {
        try await LandKeeperTesting.$path.withValue(path.path) { try await emptyTickTurnBody(path) }
    }

    private func emptyTickTurnBody(_ path: AllocationBudgetPath) async throws {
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
        // The row's path, asserted: the two budgets are equal, so a row that built the other path
        // would pass without it (Review r2 on #1074).
        #expect((keeper.liveTurns != nil) == (path == .core))
        let log = TurnAllocationLog()
        await keeper.setInTurnProbeForTesting { log.probe($0) }
        let counted = try await Self.countTurns(log) { _ in
            await keeper.stepTickOnce()
        }
        let budget = path == .core ? Self.coreEmptyTickTurnBudget : Self.emptyTickTurnBudget
        // Logged on a pass too, so a measurement run reads the counts without a failure.
        print("allocation budget: empty tick turn, \(path): \(counted)")
        #expect(counted == [Int64](repeating: budget, count: Self.countedTurns), "\(path): \(counted)")
    }

    @Test("A tickless action turn with a writing handler allocates its budget", arguments: AllocationBudgetPath.allCases)
    func ticklessActionTurn(_ path: AllocationBudgetPath) async throws {
        try await LandKeeperTesting.$path.withValue(path.path) { try await ticklessActionTurnBody(path) }
    }

    private func ticklessActionTurnBody(_ path: AllocationBudgetPath) async throws {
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
        // The row's path, asserted: the two budgets are equal, so a row that built the other path
        // would pass without it (Review r2 on #1074).
        #expect((keeper.liveTurns != nil) == (path == .core))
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
        let budget = path == .core ? Self.coreTicklessActionTurnBudget : Self.ticklessActionTurnBudget
        // Logged on a pass too, so a measurement run reads the counts without a failure.
        print("allocation budget: tickless action turn, \(path): \(counted)")
        #expect(counted == [Int64](repeating: budget, count: Self.countedTurns), "\(path): \(counted)")
    }
}
