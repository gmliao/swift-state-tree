// The keeper's tick counters as a sub-model (#1382, Notes/design/keeper-submodels.md §3, group 6).
// Its fields change only through the methods below: this file holds nothing else, and nothing
// here is `fileprivate`, so the compiler rejects a write from anywhere else.

import SwiftStateTurns

/// The keeper's tick IDs and the ticks in flight: plain data, no framework. Whether a tick may
/// start (the drain, a requested shutdown) is the model's decision; it calls `start()` once it has.
///
/// Invariants (`invariantViolations()`):
/// - T1: the last committed tick is below the next tick's ID.
/// - T2: the last committed tick is at least -1 (none yet), and the next ID at least 0.
/// - T3: the ticks in flight are not negative. Not "at most one": a tick's start and end are
///   split across its record's effect, and a second `.tickDue` while a record is held starts a
///   second tick (KeeperCorePathTests' out-of-order records row; Review r2 on #1063).
@PlainData @SubModel
struct KeeperTicks {
    /// The ID the next tick takes (0-based) for deterministic replay. Int64 for long-running
    /// servers and replay compatibility.
    private(set) var next: Int64 = 0
    /// The most recent tick that completed: the world state's committed tick, which action and
    /// event handlers bind to. -1 until a tick commits.
    private(set) var lastCommitted: Int64 = -1
    /// Ticks with a handler running, possibly suspended in their awaits. A count, not a flag: a
    /// second tick can start while the first one's record is held, and the drain waits for all.
    private(set) var inFlight: Int = 0

    /// Starts a tick: its ID. The tick is in flight until `end()`.
    mutating func start() -> Int64 {
        inFlight += 1
        defer { next += 1 }
        return next
    }

    /// Ends a started tick: `true` when no tick is in flight any more, and the caller wakes
    /// whoever waits for that.
    mutating func end() -> Bool {
        inFlight -= 1
        return inFlight == 0
    }

    /// Takes the next ID for a turn that isn't a started tick (the shutdown turn between ticks).
    mutating func takeTurnID() -> Int64 {
        defer { next += 1 }
        return next
    }

    /// Records `tickId` as the committed tick.
    mutating func commit(tickId: Int64) {
        lastCommitted = tickId
    }

    /// The tick a tickless drain (or a pending-items pass) records under: `next - 1`, after
    /// taking ID 0 when no tick has been taken yet, so records never use -1. With no ID taken,
    /// nothing has committed either (every commit's ID came from `next`), so the old repair from
    /// `lastCommitted` always gave 0; T1 and T2 witness it at every step.
    mutating func executingTickIdForPendingItems() -> Int64 {
        if next == 0 {
            assert(lastCommitted == -1, "KeeperTicks: tick \(lastCommitted) committed with no tick ID taken")
            next = 1
        }
        return next - 1
    }

    func invariantViolations() -> [String] {
        var violations: [String] = []
        if !(lastCommitted < next) {
            violations.append("T1: the last committed tick \(lastCommitted) is not below the next ID \(next)")
        }
        if lastCommitted < -1 || next < 0 {
            violations.append("T2: lastCommitted \(lastCommitted), next \(next)")
        }
        if inFlight < 0 {
            violations.append("T3: \(inFlight) ticks in flight")
        }
        return violations
    }
}
