// Tests/SwiftStateTreeTests/KeeperTicksTests.swift
//
// The tick counters' sub-model (#1382, Notes/design/keeper-submodels.md §3, group 6): its methods
// keep T1–T3, and a seeded run of random calls keeps them after every call.

import Testing
@testable import SwiftStateTree

@Suite("The tick counters' sub-model keeps its invariants (#1382)")
struct KeeperTicksTests {
    @Test("A started tick takes the next ID and is in flight until its end")
    func startAndEnd() {
        var ticks = KeeperTicks()
        let id = ticks.start()
        #expect(id == 0)
        #expect(ticks.inFlight == 1)
        #expect(ticks.next == 1)
        let idle = ticks.end()
        #expect(idle, "the only tick in flight ended")
        #expect(ticks.inFlight == 0)
        #expect(ticks.invariantViolations().isEmpty)
    }

    @Test("A second tick can start while the first is in flight (T3 is not \"at most one\")")
    func overlappingTicks() {
        var ticks = KeeperTicks()
        let first = ticks.start()
        let second = ticks.start()
        #expect(first == 0 && second == 1)
        #expect(ticks.inFlight == 2)
        #expect(ticks.invariantViolations().isEmpty)
        let idleAfterOne = ticks.end()
        #expect(!idleAfterOne, "one tick is still in flight")
        ticks.commit(tickId: 1)
        let idleAfterTwo = ticks.end()
        #expect(idleAfterTwo)
        ticks.commit(tickId: 0)
        #expect(ticks.lastCommitted == 0)
        #expect(ticks.invariantViolations().isEmpty)
    }

    @Test("A committed tick stays below the next ID (T1)")
    func commitBelowNext() {
        var ticks = KeeperTicks()
        let id = ticks.start()
        ticks.commit(tickId: id)
        _ = ticks.end()
        #expect(ticks.lastCommitted == 0 && ticks.next == 1)
        #expect(ticks.invariantViolations().isEmpty)
        let turn = ticks.takeTurnID()
        #expect(turn == 1 && ticks.next == 2 && ticks.inFlight == 0, "a turn's ID isn't a tick in flight")
        ticks.commit(tickId: turn)
        #expect(ticks.invariantViolations().isEmpty)
    }

    @Test("A pass before any tick records under tick 0 and takes it; after a tick, under the last ID")
    func executingTickForPendingItems() {
        var fresh = KeeperTicks()
        let firstPass = fresh.executingTickIdForPendingItems()
        #expect(firstPass == 0)
        #expect(fresh.next == 1, "the pass took ID 0, so records never use -1")
        let secondPass = fresh.executingTickIdForPendingItems()
        #expect(secondPass == 0, "a second pass doesn't take another")
        #expect(fresh.invariantViolations().isEmpty)

        var ticked = KeeperTicks()
        _ = ticked.start()
        _ = ticked.start()
        let pass = ticked.executingTickIdForPendingItems()
        #expect(pass == 1)
        #expect(ticked.next == 2)
    }

    @Test("A seeded run of random calls keeps every invariant after every call", arguments: [UInt64(1), 7, 1382, 0xDEAD_BEEF])
    func randomCalls(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var ticks = KeeperTicks()
        // The callers' side: the IDs started and not yet committed, as each driver holds its own.
        var started: [Int64] = []
        for step in 0..<500 {
            let call: String
            switch random.next() % 5 {
            case 0:
                started.append(ticks.start())
                call = "start"
            case 1:
                // Only a started tick ends.
                guard ticks.inFlight > 0 else { continue }
                _ = ticks.end()
                call = "end"
            case 2:
                // Records can be taken out of order: commit any started ID.
                guard !started.isEmpty else { continue }
                let id = started.remove(at: Int(random.next() % UInt64(started.count)))
                ticks.commit(tickId: id)
                call = "commit(\(id))"
            case 3:
                ticks.commit(tickId: ticks.takeTurnID())
                call = "turn"
            default:
                _ = ticks.executingTickIdForPendingItems()
                call = "pending pass"
            }
            let violations = ticks.invariantViolations()
            #expect(violations.isEmpty, "seed \(seed), step \(step) (\(call)): \(violations)")
            if !violations.isEmpty { return }
        }
    }
}

/// A seeded generator (SplitMix64): the run repeats from its seed.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
