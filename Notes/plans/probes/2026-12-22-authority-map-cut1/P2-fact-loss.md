# P2-fact-loss

Q3's probe (#1746 §6 Q3): can "session ended" facts, posted as ordinary mail, be lost? It was a throwaway test pair, run at main `d5ca3f8ae` with the two files below added under `Tests/` (macOS, debug). The output is in `P2-fact-loss.out`.

Command: `swift test --no-parallel --filter 'FactLossProbeTests|KeeperFactLossProbeTests'`.

Revision 0.3 reran the keeper rows once with case 2b's arguments extended to `[(9, 0), (100, 0), (200, 0), (9, 200), (100, 200), (200, 200)]`, for the maintainer's size (about 100 people); its lines are appended to the output.

Limits:
- The posts are probe jobs. `.relistEntries` stands in for the leave request, since `KeeperMail` has no leave case on main. This is not the adapter's disconnect path, which cut 1 hasn't built.
- The real path may spread its posts more, so these counts show that a loss can happen, not how often.

## `Tests/SwiftStateTurnsTests/FactLossProbeTests.swift`

```swift
import Foundation
import Synchronization
import Testing
@testable import SwiftStateTurns

// Q3 probe (#1746 §6 Q3): a fact posted as ordinary mail while its receiver is busy in a step.
// The receiver (`OwedActor`, mailbox capacity 8, no mail credits) is held inside a step by a
// semaphore. The test posts N "session ended" mails from outside, the shape cut 1's owed command
// would have without a credit, then releases the step. Each mail that steps owes "mail <name>",
// so the hand-offs show which facts arrived and which were lost.

@Suite("Q3 probe: facts posted as ordinary mail against a held receiver", .timeLimit(.minutes(2)), .serialized)
struct FactLossProbeTests {
    @Test("loss: mailboxCapacity + 1 facts while the receiver is held in a step", arguments: [9, 8])
    func facts(count: Int) async throws {
        let a = OwedActor()
        let fixture = a.fixture
        let gate = DispatchSemaphore(value: 0)
        let hold: @Sendable () -> Void = {
            fixture.open("held in step")
            gate.wait()
        }
        let held = Task { await StepHooks.$duringStep.withValue(hold) { await a.send(.script([.hook])) } }
        guard await fixture.reach("held in step") else { gate.signal(); return }
        var accepted: [String] = []
        var refused: [String] = []
        for i in 1...count {
            let fact = "ended s\(i)"
            if a.post(fact) { accepted.append(fact) } else { refused.append(fact) }
        }
        gate.signal()
        _ = await held.value
        if let last = accepted.last { _ = await fixture.reach("owed mail \(last)") }
        let stepped = await a.handOffs.flatMap { $0 }.filter { $0.hasPrefix("mail ") }.map { String($0.dropFirst(5)) }
        let refusedCount = a.mailbox?.refusedCount ?? -1
        let capacity = a.mailbox?.capacity ?? -1
        print("PROBE facts=\(count) capacity=\(capacity) refusedCount=\(refusedCount) refused=\(refused) stepped=\(stepped.count) lost=\(Set((1...count).map { "ended s\($0)" }).subtracting(stepped).sorted())")
        #expect(refusedCount == max(0, count - capacity))
        #expect(stepped == accepted, "a fact the mailbox accepted wasn't stepped, or stepped out of order")
    }
}
```

## `Tests/SwiftStateTreeTests/KeeperFactLossProbeTests.swift`

```swift
// Q3 probe, keeper level (#1746 §6 Q3): can "session ended" facts, posted as ordinary keeper
// mail, pile past the keeper's mailbox capacity (8, the default: `LiveLandTurns` passes none)?
//
// KeeperMail has no leave case on main, so `.relistEntries` stands in for the leave request: an
// ordinary post of the same class, harmless when stepped (its credit is armed, so `relistTaken`
// returns, and it queues `.listEntries` behind `.land`).
//
// Case 1, the mechanism: N posts from one synchronous segment on the keeper's own executor
// (the adapter shares it), so the keeper can't step between them.
// Case 2, a burst: N posts, one per task, as N disconnects would; each post may wake the keeper.
// Idle, and with the keeper's executor kept busy for a while (a slow step on a loaded land).
// Each row prints the refusals and the highest queue length seen after a post.

import Foundation
import Synchronization
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTurns

@Suite("Q3 probe: keeper facts as ordinary mail", .serialized, .timeLimit(.minutes(2)))
struct KeeperFactLossProbeTests {
    private func makeKeeper(_ id: String) async throws -> (LandKeeper<RoutingPinState>, LiveLandTurns) {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, landID: id) // keeper-entry: allow a probe of the keeper's mailbox (#1746 Q3)
        try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a probe of the keeper's mailbox (#1746 Q3)
        return (keeper, try #require(keeper.liveTurns))
    }

    /// Posts `count` stand-in facts inside one segment on the keeper's executor.
    private func postInOneSegment(_ core: isolated LiveLandTurns, count: Int) -> (refused: Int, highest: Int) {
        var refused = 0
        var highest = 0
        for _ in 0..<count {
            if !core.post(.relistEntries) { refused += 1 }
            highest = max(highest, core.mailbox?.creditCountsForTesting.ordinaryQueued ?? 0)
        }
        return (refused, highest)
    }

    /// One post as its own segment on the keeper's executor (as one disconnect's commit would run
    /// on the adapter, which shares it).
    private func postOne(_ core: isolated LiveLandTurns) -> (refused: Bool, queued: Int) {
        let refused = !core.post(.relistEntries)
        return (refused, core.mailbox?.creditCountsForTesting.ordinaryQueued ?? 0)
    }

    /// Keeps the keeper's executor busy for `milliseconds`: a slow step.
    private func busy(_ core: isolated LiveLandTurns, milliseconds: UInt32) {
        usleep(milliseconds * 1000)
    }

    @Test("case 1: facts posted from one segment on the keeper's executor", arguments: [9, 8])
    func oneSegment(count: Int) async throws {
        let (keeper, core) = try await makeKeeper("fact-loss-segment-\(count)")
        let result = await postInOneSegment(core, count: count)
        print("PROBE keeper case1 posts=\(count) refused=\(result.refused) highestQueue=\(result.highest) refusedCount=\(core.mailbox?.refusedCount ?? -1)")
        #expect(result.refused == max(0, count - 8))
        await keeper.forceShutdown()
    }

    @Test("case 2b: a burst of facts, each its own segment on the keeper's executor, idle and with a slow keeper step", arguments: [(9, 0), (200, 0), (9, 200), (200, 200)])
    func burstOnExecutor(count: Int, slowMilliseconds: UInt32) async throws {
        let (keeper, core) = try await makeKeeper("fact-loss-exec-\(count)-\(slowMilliseconds)")
        let refused = Mutex(0)
        let highest = Mutex(0)
        let slow = Task { if slowMilliseconds > 0 { await busy(core, milliseconds: slowMilliseconds) } }
        if slowMilliseconds > 0 { try await Task.sleep(for: .milliseconds(10)) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<count {
                group.addTask {
                    let r = await postOne(core)
                    if r.refused { refused.withLock { $0 += 1 } }
                    highest.withLock { $0 = max($0, r.queued) }
                }
            }
        }
        _ = await slow.value
        print("PROBE keeper case2b posts=\(count) slowMs=\(slowMilliseconds) refused=\(refused.withLock { $0 }) highestQueue=\(highest.withLock { $0 }) refusedCount=\(core.mailbox?.refusedCount ?? -1)")
        await keeper.forceShutdown()
    }

    @Test("case 2: a burst of facts, one per task, idle and with a slow keeper step", arguments: [(9, 0), (200, 0), (9, 200), (200, 200)])
    func burst(count: Int, slowMilliseconds: UInt32) async throws {
        let (keeper, core) = try await makeKeeper("fact-loss-burst-\(count)-\(slowMilliseconds)")
        let refused = Mutex(0)
        let highest = Mutex(0)
        let slow = Task { if slowMilliseconds > 0 { await busy(core, milliseconds: slowMilliseconds) } }
        if slowMilliseconds > 0 { try await Task.sleep(for: .milliseconds(10)) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<count {
                group.addTask {
                    if !core.post(.relistEntries) { refused.withLock { $0 += 1 } }
                    let queued = core.mailbox?.creditCountsForTesting.ordinaryQueued ?? 0
                    highest.withLock { $0 = max($0, queued) }
                }
            }
        }
        _ = await slow.value
        print("PROBE keeper case2 posts=\(count) slowMs=\(slowMilliseconds) refused=\(refused.withLock { $0 }) highestQueue=\(highest.withLock { $0 }) refusedCount=\(core.mailbox?.refusedCount ?? -1)")
        await keeper.forceShutdown()
    }
}
```
