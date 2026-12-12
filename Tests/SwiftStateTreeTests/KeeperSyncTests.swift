// Tests/SwiftStateTreeTests/KeeperSyncTests.swift
//
// The sync bookkeeping's sub-model (#1382, Notes/design/keeper-submodels.md §3, group 5): its
// methods keep S1–S3, and a seeded run of random calls keeps them after every call.

import Testing
@testable import SwiftStateTree

@Suite("The sync bookkeeping's sub-model keeps its invariants (#1382)")
struct KeeperSyncTests {
    @Test("A fold counts once, and an overdue one among the folds (S1)")
    func folds() {
        var sync = KeeperSync()
        sync.noteFold(overdue: false)
        sync.noteFold(overdue: true)
        #expect(sync.foldedSyncs == 2 && sync.overdueFoldedSyncs == 1)
        sync.noteLateFold()
        #expect(sync.lateFoldedSyncs == 1)
        #expect(sync.invariantViolations().isEmpty)
    }

    @Test("A late fold with no fold before it breaks S2")
    func lateWithoutFold() {
        var sync = KeeperSync()
        sync.noteLateFold()
        #expect(sync.invariantViolations() == ["S2: 1 late folds of 0 folds"])
    }

    @Test("A deferred join-only phase waits for the next commit")
    func deferredJoinOnlyWaitsForCommit() {
        var sync = KeeperSync()
        sync.noteDeferred(joinSyncOnly: false)
        #expect(sync.inTurnDeferredTurns == 1 && !sync.joinSyncWaitsForCommit)
        sync.noteDeferred(joinSyncOnly: true)
        #expect(sync.inTurnDeferredTurns == 2 && sync.joinSyncWaitsForCommit)
        sync.noteCommitted()
        #expect(!sync.joinSyncWaitsForCommit)
    }

    @Test("One join sync turn per binding; its end clears only its own binding")
    func joinSyncTurnPerBinding() {
        var binding = KeeperSyncBinding()
        var sync = KeeperSync()
        let first = binding.current
        let scheduled = sync.scheduleJoinSyncTurn(binding: first)
        let again = sync.scheduleJoinSyncTurn(binding: first)
        #expect(scheduled && !again, "a second turn under the same binding")
        #expect(sync.joinSyncTurnsScheduled == 1)
        binding.rebind()
        let second = binding.current
        let rescheduled = sync.scheduleJoinSyncTurn(binding: second)
        #expect(rescheduled)
        sync.endJoinSyncTurn(binding: first)
        #expect(sync.joinSyncTurnBinding == second, "an older turn's end cleared the newer one")
        sync.noteJoinSyncTurnRan()
        sync.endJoinSyncTurn(binding: second)
        #expect(sync.joinSyncTurnBinding == nil)
        #expect(sync.invariantViolations().isEmpty)
    }

    @Test("A committed phase can schedule a turn that no request asked for (S3 is not \"scheduled ≤ requested\")")
    func scheduledWithoutRequest() {
        var sync = KeeperSync()
        _ = sync.scheduleJoinSyncTurn(binding: KeeperSyncBinding().current)
        sync.noteJoinSyncTurnRan()
        #expect(sync.joinSyncRequests == 0 && sync.joinSyncTurnsScheduled == 1)
        #expect(sync.invariantViolations().isEmpty)
    }

    @Test("A seeded run of random calls keeps every invariant after every call", arguments: [UInt64(1), 7, 1382, 0xDEAD_BEEF])
    func randomCalls(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var binding = KeeperSyncBinding()
        var sync = KeeperSync()
        // The callers' side: a pending fold (taken once by its tick turn) and the scheduled turn.
        var foldPending = false
        for step in 0..<500 {
            let call: String
            switch random.next() % 9 {
            case 0:
                guard !foldPending else { continue }
                sync.noteFold(overdue: random.next() % 2 == 0)
                foldPending = true
                call = "fold"
            case 1:
                // The tick turn takes the pending fold; a late one is counted then.
                guard foldPending else { continue }
                foldPending = false
                if random.next() % 2 == 0 { sync.noteLateFold() }
                call = "take fold"
            case 2:
                foldPending = false
                call = "freeze drops the fold"
            case 3:
                sync.noteCommitted()
                _ = sync.scheduleJoinSyncTurn(binding: binding.current)
                call = "commit"
            case 4:
                sync.noteDeferred(joinSyncOnly: random.next() % 2 == 0)
                call = "defer"
            case 5:
                // The scheduled turn runs: its binding ends, and it may run its phase.
                guard let scheduled = sync.joinSyncTurnBinding else { continue }
                sync.endJoinSyncTurn(binding: scheduled)
                if random.next() % 2 == 0 { sync.noteJoinSyncTurnRan() }
                call = "join sync turn"
            case 6:
                sync.noteJoinSyncTurnRequested()
                call = "request"
            case 7:
                binding.rebind()
                call = "rebind"
            default:
                sync.noteJoinOnlySyncTick()
                call = "join-only tick"
            }
            let violations = sync.invariantViolations()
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
