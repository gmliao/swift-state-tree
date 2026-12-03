// Tests/SwiftStateTreeAllocationTests/LandKeeperAllocationBudgetTests.swift
//
// Allocation budgets: the exact number of heap allocations one keeper turn makes, asserted as
// an integer. A whole-scenario benchmark's per-iteration mean can't resolve a fraction of an
// allocation from run-to-run spread (#887); a count taken on the turn's own thread, between
// its "turn-begin" and "turn-end" probes, has no spread. The probes bracket one synchronous
// segment, so every allocation counted is the turn's, made on the keeper's executor thread.
//
// Release only (the A/B measures release; debug counts differ) and Linux only (the counter
// replaces glibc's allocation functions). CI runs this target in its release keeper step.
//
// A budget that fails low is a saving: lower the budget in the same change. A budget that
// fails high needs the new allocation named in the change and the budget comment updated.
// To name them, rerun with ALLOCATION_COUNTER_TRACE=1: each counted allocation writes its
// backtrace to stderr (`swift demangle`; `llvm-symbolizer --inlining` for inlined frames).

import CAllocationCounter
import Foundation
import Testing
@testable import SwiftStateTree

#if DEBUG
private let isReleaseBuild = false
#else
private let isReleaseBuild = true
#endif

/// Whether the budgets can be measured here: release, on a platform with the counter.
private let budgetsMeasurable = isReleaseBuild && allocation_counter_is_available() == 1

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
/// "turn-end". The probe runs synchronously inside the turn, on the keeper's executor.
private final class TurnAllocationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int64] = []

    func probe(_ label: String) {
        switch label {
        case "turn-begin":
            allocation_counter_arm()
        case "turn-end":
            let count = allocation_counter_disarm()
            lock.withLock { counts.append(count) }
        default:
            break
        }
    }

    var all: [Int64] { lock.withLock { counts } }
}

@Suite("Keeper turn allocation budgets", .enabled(if: budgetsMeasurable, "release build on Linux (glibc) only"))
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

    /// An empty tick turn is one handler call and nothing else (Swift 6.4.3, Linux x86_64).
    static let emptyTickTurnBudget: Int64 = handlerCallBudget

    /// A tickless action turn: the handler call, plus
    /// - the action's apply path in `inputTurnBody` (`applyInputs`, inlined): 3;
    /// - `removePendingItems`: 6 (`Set(items.map(\.sequence))` builds a key path at run time (2),
    ///   the mapped array, the set's storage; the line's and `removeAll(where:)`'s 2 more).
    static let ticklessActionTurnBudget: Int64 = handlerCallBudget + 3 + 6

    @Test("A tick turn with an empty tick handler, no inputs and no transport allocates its budget")
    func emptyTickTurn() async throws {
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
        for _ in 0..<(Self.warmupTurns + Self.countedTurns) {
            await keeper.stepTickOnce()
        }
        let counted = Array(log.all.dropFirst(Self.warmupTurns))
        #expect(counted.count == Self.countedTurns)
        #expect(counted == [Int64](repeating: Self.emptyTickTurnBudget, count: Self.countedTurns), "\(counted)")
    }

    @Test("A tickless action turn with a writing handler allocates its budget")
    func ticklessActionTurn() async throws {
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
        for index in 0..<(Self.warmupTurns + Self.countedTurns) {
            _ = try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: AllocationBudgetAction.self),
                               payload: AnyCodable(AllocationBudgetAction(value: index))),
                playerID: player, clientID: client, sessionID: session
            )
        }
        let counted = Array(log.all.dropFirst(Self.warmupTurns))
        #expect(counted.count == Self.countedTurns)
        #expect(counted == [Int64](repeating: Self.ticklessActionTurnBudget, count: Self.countedTurns), "\(counted)")
    }
}
