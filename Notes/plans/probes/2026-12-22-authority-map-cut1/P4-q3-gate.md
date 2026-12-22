# P4-q3-gate

Revision 0.4, §6.1's prototype run of G-Q3-1: N ends posted with a never-refused post to a real keeper. A throwaway prototype, not for merge, on main `d5ca3f8ae` with the patch below (macOS, debug, Swift 6.4.2). Output: `P4-q3-gate.out`.

The pieces:
- `TurnMailbox.appendFact`, with a ring that every post can grow (Review: growing on the fact's post only let ordinary mail overwrite stored facts);
- `TurnActor.postFactForProbe`;
- a keeper mail `.probeEnd(n)`, queued behind `.land` by the mail step and by an in-step take, and answered `landClosed` when it can't be queued;
- its input `.probeEndApplied(n)`, which records "applied n" and stands in for the end's leave and reply.

Command: `swift test --no-parallel --filter KeeperFactGateProbeTests`.

Limit: the answer is a stand-in record, not a real leave and reply. The gate reruns on the real API in its pull request.

```diff
diff --git a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
index d0679e04c..3896403ae 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
@@ -4,6 +4,7 @@
 // with the keeper's own path, through the very bodies and segments both call.
 
 import Foundation
+import Synchronization
 import SwiftStateTurns
 
 /// The keys the machine's work belongs to (plan §4.1). The ids are today's: an entry is named by
@@ -245,6 +246,8 @@ enum KeeperInput: Sendable {
     /// voids; every other pre-insert step reads the flag itself. A `.control` input.
     case joinCallerCancelled
     case listEntries
+    /// PROBE-Q3 (temporary): a probe end, applied behind `.land`.
+    case probeEndApplied(UInt64)
     /// Drafts submitted by the adapter when it clears a session's sync stream.
     case syncStreamDraft([SyncStreamDraft], outsideTurn: Bool)
 
@@ -359,7 +362,7 @@ enum KeeperInputRoutes {
     static let routed: Set<KeeperInputRoute> = [
         .tickDue, .syncDue, .loopsDue, .loopTickEnded, .recordTaken, .inputDrainDue, .join, .flowStep, .leave, .action, .clientEvent, .startLand,
         .actionResolved, .actionJobReleased, .awaitActionResult,
-        .freeze, .resume, .awaitInitialized, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .listEntries,
+        .freeze, .resume, .awaitInitialized, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .listEntries, .probeEndApplied,
         .syncStreamDraft,
         .initialize,
         .shutdown, .drainStart,
@@ -415,7 +418,7 @@ extension KeeperQuery {
 /// Each `KeeperInput` case by name: `route` is exhaustive, so a new case needs a route here, and
 /// the census checks that every route is routed or deferred.
 enum KeeperInputRoute: String, CaseIterable, Sendable {
-    case action, clientEvent, join, leave, flowStep, tickDue, syncDue, loopsDue, loopTickEnded, freeze, resume, shutdown, awaitInitialized, awaitDrained, endCoreForTesting, joinCallerCancelled, listEntries, syncStreamDraft, actionResolved, actionJobReleased, awaitActionResult, initialize, recordTaken, inputDrainDue, startLand, drainStart, tickRecordTaken, shutdownRecorded, attachTransport, detachTransport, requestJoinSyncTurn, syncFollowUpDue, serverInput, destroyTimerFired, landFailure, awaitActionJobs, failLandForTesting, awaitTest, countLeaveEndWaiters, markDrainingForTesting, takeSequenceWhileLentForTesting, restartLoopsForTesting, flowForTesting
+    case action, clientEvent, join, leave, flowStep, tickDue, syncDue, loopsDue, loopTickEnded, freeze, resume, shutdown, awaitInitialized, awaitDrained, endCoreForTesting, joinCallerCancelled, listEntries, probeEndApplied, syncStreamDraft, actionResolved, actionJobReleased, awaitActionResult, initialize, recordTaken, inputDrainDue, startLand, drainStart, tickRecordTaken, shutdownRecorded, attachTransport, detachTransport, requestJoinSyncTurn, syncFollowUpDue, serverInput, destroyTimerFired, landFailure, awaitActionJobs, failLandForTesting, awaitTest, countLeaveEndWaiters, markDrainingForTesting, takeSequenceWhileLentForTesting, restartLoopsForTesting, flowForTesting
 }
 
 extension KeeperInput {
@@ -439,6 +442,7 @@ extension KeeperInput {
         case .endCoreForTesting: .endCoreForTesting
         case .joinCallerCancelled: .joinCallerCancelled
         case .listEntries: .listEntries
+        case .probeEndApplied: .probeEndApplied
         case .syncStreamDraft: .syncStreamDraft
         case .flowStep: .flowStep
         case .actionResolved: .actionResolved
@@ -725,6 +729,8 @@ enum KeeperMail: Sendable {
     /// `.joinCallerCancelled`, whose scan ends each flagged join's instance (§R6.9).
     case joinVoided
     case relistEntries
+    /// PROBE-Q3 (temporary): a never-refused end, by number.
+    case probeEnd(UInt64)
     /// The first failure of a kind reported to a started keeper (§R6.10), posted through that
     /// kind's credit, which a full mailbox can't refuse. Taken as its kind: a claimed submit as
     /// `.landFailureSubmitted` (queued behind `.land`), a claimed note as `.landFailure` (noted,
@@ -761,7 +767,7 @@ extension KeeperModel {
     /// depends on the input alone, as `TurnMachine.inputPolicy` requires.
     func inputPolicy(for input: KeeperInput) -> InputPolicy<KeeperKey> {
         switch input {
-        case .flowStep, .resume, .shutdown, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .listEntries, .awaitInitialized, .drainStart, .initialize, .attachTransport, .detachTransport, .requestJoinSyncTurn, .syncFollowUpDue, .destroyTimerFired, .loopsDue, .loopTickEnded, .failLandForTesting, .awaitActionResult, .awaitTest, .countLeaveEndWaiters, .markDrainingForTesting, .takeSequenceWhileLentForTesting, .restartLoopsForTesting, .flowForTesting: .control
+        case .flowStep, .resume, .shutdown, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .listEntries, .probeEndApplied, .awaitInitialized, .drainStart, .initialize, .attachTransport, .detachTransport, .requestJoinSyncTurn, .syncFollowUpDue, .destroyTimerFired, .loopsDue, .loopTickEnded, .failLandForTesting, .awaitActionResult, .awaitTest, .countLeaveEndWaiters, .markDrainingForTesting, .takeSequenceWhileLentForTesting, .restartLoopsForTesting, .flowForTesting: .control
         default: .normal(waitsFor: nil, belongsTo: nil)
         }
     }
@@ -1016,6 +1022,8 @@ extension KeeperModel {
             } else if parkPlainWait(caller, on: .initialized, behavior, store, &turn) {
                 store.testHooks.initializationArrivals += 1
             }
+        case .probeEndApplied(let n):
+            ProbeQ3Log.record("applied \(n)")
         case .listEntries:
             // A failure take can run midway through an insert. Only this input reads the
             // complete player map and its generation watermark together.
@@ -1302,6 +1310,8 @@ extension KeeperModel {
         case .relistEntries:
             turn.behavior.flowReads?.credits.relistTaken()
             _ = turn.queue(.listEntries, behind: .land)
+        case .probeEnd(let n):
+            if !turn.queue(.probeEndApplied(n), behind: .land) { ProbeQ3Log.record("landClosed \(n)") }
         case .joinVoided:
             // Re-arm and clear first (§R5.3), then the scan's input (§R6.9). A void credit
             // exists only after `.startLand`, so `.land` was started; after its end the queue
@@ -1330,6 +1340,8 @@ extension KeeperModel {
             case .relistEntries:
                 reads.credits.relistTaken()
                 _ = turn.queue(.listEntries, behind: .land)
+            case .probeEnd(let n):
+                if !turn.queue(.probeEndApplied(n), behind: .land) { ProbeQ3Log.record("landClosed \(n)") }
             case .joinVoided:
                 reads.credits.voidTaken(by: .inStepTake)
                 _ = turn.queue(.joinCallerCancelled, behind: .land)
@@ -3997,3 +4009,9 @@ extension KeeperModel {
         }
     }
 }
+
+// PROBE-Q3 (temporary, not for merge): what the probe ends did, in order.
+package enum ProbeQ3Log {
+    package static let lines = Mutex<[String]>([])
+    package static func record(_ line: String) { lines.withLock { $0.append(line) } }
+}
diff --git a/Sources/SwiftStateTurns/TurnActor.swift b/Sources/SwiftStateTurns/TurnActor.swift
index 45d0d05cf..b2126b7e0 100644
--- a/Sources/SwiftStateTurns/TurnActor.swift
+++ b/Sources/SwiftStateTurns/TurnActor.swift
@@ -367,6 +367,12 @@ extension TurnActor {
         return true
     }
 
+    /// PROBE-Q3 (temporary): a never-refused post.
+    @inlinable package nonisolated func postFactForProbe(_ mail: M.Mail) {
+        guard let mailbox else { fatalError("TurnActor: post on an actor whose machine takes no mail") }
+        if mailbox.appendFact(mail) { Task { await self.ownJob(.edgeWake) } }
+    }
+
     /// Reserves one slot in the core's mailbox past its ordinary capacity (#546 D0), so a mail
     /// that must reach the core (an answer someone waits for) can't be refused: the credit's
     /// `post(_:)` stores it there, and the core takes it in post order, as any mail: an entry's
diff --git a/Sources/SwiftStateTurns/TurnMailbox.swift b/Sources/SwiftStateTurns/TurnMailbox.swift
index 9273b3c7f..42984922c 100644
--- a/Sources/SwiftStateTurns/TurnMailbox.swift
+++ b/Sources/SwiftStateTurns/TurnMailbox.swift
@@ -64,6 +64,8 @@ public final class TurnMailbox<Mail: Sendable>: @unchecked Sendable {
     @usableFromInline struct Slot {
         var mail: Mail
         var credited: Bool
+        /// PROBE-Q3 (temporary): a never-refused fact.
+        var fact = false
     }
 
     /// Appends `mail`, unless the mailbox's ordinary mail is at `capacity`: then it counts a refusal and returns nil.
@@ -82,12 +84,35 @@ public final class TurnMailbox<Mail: Sendable>: @unchecked Sendable {
         return enqueueLocked(mail, credited: false)
     }
 
+    /// PROBE-Q3 (temporary): a fact is never refused; it doesn't count against `capacity`.
+    @usableFromInline package func appendFact(_ mail: Mail) -> Bool {
+        lock.lock()
+        defer { lock.unlock() }
+        factsQueued += 1
+        let wake = enqueueLocked(mail, credited: false, fact: true)
+        highWaterForProbe = max(highWaterForProbe, count)
+        return wake
+    }
+    private var factsQueued = 0
+    /// PROBE-Q3: the queue's highest length.
+    package private(set) var highWaterForProbe = 0
+
     /// Appends under `lock`, held by the caller: the next sequence number, the slot after the
     /// last, and whether this post owns the wake (`append`'s rule).
-    private func enqueueLocked(_ mail: Mail, credited: Bool) -> Bool {
+    private func enqueueLocked(_ mail: Mail, credited: Bool, fact: Bool = false) -> Bool {
+        // PROBE-Q3: every post grows a full ring (Review: growing on the fact's post only let
+        // ordinary mail overwrite stored facts).
+        if count == slots.count {
+            var grown: [Slot?] = []
+            grown.reserveCapacity(slots.count * 2)
+            for i in 0..<count { grown.append(slots[(head + i) % slots.count].take()) }
+            grown.append(contentsOf: repeatElement(nil, count: max(slots.count, 1)))
+            slots = grown
+            head = 0
+        }
         let needsWake = count == 0 && !checking
         lastSequence &+= 1
-        slots[(head + count) % slots.count] = Slot(mail: mail, credited: credited)
+        slots[(head + count) % slots.count] = Slot(mail: mail, credited: credited, fact: fact)
         count += 1
         #if DEBUG
         if needsWake { edgeWakesOwned += 1 }
@@ -147,7 +172,7 @@ public final class TurnMailbox<Mail: Sendable>: @unchecked Sendable {
         head = (head + 1) % slots.count
         count -= 1
         if let slot {
-            if slot.credited { creditedQueued -= 1 } else { ordinaryQueued -= 1 }
+            if slot.fact { factsQueued -= 1 } else if slot.credited { creditedQueued -= 1 } else { ordinaryQueued -= 1 }
         }
         return slot?.mail
     }
diff --git a/Tests/SwiftStateTreeTests/KeeperFactGateProbeTests.swift b/Tests/SwiftStateTreeTests/KeeperFactGateProbeTests.swift
new file mode 100644
index 000000000..ab7d1ace4
--- /dev/null
+++ b/Tests/SwiftStateTreeTests/KeeperFactGateProbeTests.swift
@@ -0,0 +1,93 @@
+// Q3 gate probe G-Q3-1 (#1746 §6.1): N never-refused ends posted to a real keeper, against a
+// prototype of the designated post (a growable ring, `postFactForProbe`), each queued behind
+// `.land` by the keeper's mail step and applied by its own input (`.probeEndApplied`), which
+// stands in for the end's leave and reply. Throwaway: not for merge.
+
+import Foundation
+import Synchronization
+import Testing
+import SwiftStateTreeTestSupport
+@testable import SwiftStateTree
+@testable import SwiftStateTurns
+
+@Suite("Q3 gate probe: never-refused ends on a real keeper", .serialized, .timeLimit(.minutes(2)))
+struct KeeperFactGateProbeTests {
+    private func makeKeeper(_ id: String) async throws -> (LandKeeper<RoutingPinState>, LiveLandTurns) {
+        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, landID: id) // keeper-entry: allow a probe of the keeper's mailbox (#1746 Q3)
+        try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow a probe of the keeper's mailbox (#1746 Q3)
+        return (keeper, try #require(keeper.liveTurns))
+    }
+
+    private func postInOrder(_ core: isolated LiveLandTurns, _ range: ClosedRange<UInt64>) {
+        for n in range { core.postFactForProbe(.probeEnd(n)) }
+    }
+
+    /// One post as its own segment on the keeper's executor; the post order is recorded there.
+    private func postOne(_ core: isolated LiveLandTurns, _ n: UInt64, _ posted: borrowing Mutex<[UInt64]>) {
+        posted.withLock { $0.append(n) }
+        core.postFactForProbe(.probeEnd(n))
+    }
+
+    private func busy(_ core: isolated LiveLandTurns, milliseconds: UInt32) { usleep(milliseconds * 1000) }
+
+    private func stats(_ core: isolated LiveLandTurns) -> (refused: Int, highWater: Int, left: Bool) {
+        (core.mailbox?.refusedCount ?? -1, core.mailbox?.highWaterForProbe ?? -1, !(core.mailbox?.isEmpty ?? true))
+    }
+
+    /// Waits until `count` ends applied or were answered `landClosed` (a bound, not an order).
+    private func waitForAll(_ count: Int) async -> [String] {
+        for _ in 0..<2000 {
+            let lines = ProbeQ3Log.lines.withLock { $0 }
+            if lines.count >= count { return lines }
+            try? await Task.sleep(for: .milliseconds(5))
+        }
+        return ProbeQ3Log.lines.withLock { $0 }
+    }
+
+    @Test("G-Q3-1, one segment: N ends posted in order from one segment", arguments: [100, 200, 1000])
+    func oneSegment(count: Int) async throws {
+        ProbeQ3Log.lines.withLock { $0 = [] }
+        let (keeper, core) = try await makeKeeper("gate-segment-\(count)")
+        await postInOrder(core, 1...UInt64(count))
+        let lines = await waitForAll(count)
+        let applied = lines.compactMap { $0.hasPrefix("applied ") ? UInt64($0.dropFirst(8)) : nil }
+        let s = await stats(core)
+        let inOrder = applied == Array(1...UInt64(count))
+        print("PROBE gate oneSegment posts=\(count) applied=\(applied.count) lost=\(count - applied.count) inOrder=\(inOrder) landClosed=\(lines.count - applied.count) refused=\(s.refused) highWater=\(s.highWater) mailLeft=\(s.left)")
+        #expect(applied.count == count && inOrder && s.refused == 0)
+        await keeper.forceShutdown()
+    }
+
+    @Test("G-Q3-1, burst: N ends, each its own segment, idle and with a slow keeper step", arguments: [(100, 0), (100, 200), (200, 0), (1000, 0), (1000, 200)])
+    func burst(count: Int, slowMilliseconds: UInt32) async throws {
+        ProbeQ3Log.lines.withLock { $0 = [] }
+        let (keeper, core) = try await makeKeeper("gate-burst-\(count)-\(slowMilliseconds)")
+        let posted = Mutex<[UInt64]>([])
+        let slow = Task { if slowMilliseconds > 0 { await busy(core, milliseconds: slowMilliseconds) } }
+        if slowMilliseconds > 0 { try await Task.sleep(for: .milliseconds(10)) }
+        await withTaskGroup(of: Void.self) { group in
+            for n in 1...UInt64(count) { group.addTask { await postOne(core, n, posted) } }
+        }
+        _ = await slow.value
+        let lines = await waitForAll(count)
+        let applied = lines.compactMap { $0.hasPrefix("applied ") ? UInt64($0.dropFirst(8)) : nil }
+        let order = posted.withLock { $0 }
+        let s = await stats(core)
+        print("PROBE gate burst posts=\(count) slowMs=\(slowMilliseconds) applied=\(applied.count) lost=\(count - applied.count) inPostOrder=\(applied == order) landClosed=\(lines.count - applied.count) refused=\(s.refused) highWater=\(s.highWater) mailLeft=\(s.left)")
+        #expect(applied.count == count && applied == order && s.refused == 0)
+        await keeper.forceShutdown()
+    }
+
+    @Test("G-Q3-2 (informative): ends posted after the keeper's shutdown are answered landClosed")
+    func afterShutdown() async throws {
+        ProbeQ3Log.lines.withLock { $0 = [] }
+        let (keeper, core) = try await makeKeeper("gate-after-shutdown")
+        await keeper.forceShutdown()
+        await postInOrder(core, 1...20)
+        let lines = await waitForAll(20)
+        let closed = lines.filter { $0.hasPrefix("landClosed ") }.count
+        let applied = lines.filter { $0.hasPrefix("applied ") }.count
+        let s = await stats(core)
+        print("PROBE gate afterShutdown posts=20 landClosed=\(closed) applied=\(applied) unanswered=\(20 - lines.count) mailLeft=\(s.left)")
+    }
+}
```
