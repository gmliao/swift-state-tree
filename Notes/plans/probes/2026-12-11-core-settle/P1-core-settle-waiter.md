# P1: a core-owned settle on the existing quiescence waiter (#1154)

A throwaway test and its source, run on macOS (dev Mac, Swift 6.4.2, debug), not for merge. The
diff below applies to `e8aeb23d`. It adds to `SwiftStateTurns`:

- `QuiescenceWaiter.predicate` (the machine's part of a settle, read on the actor) and
  `holds(core)`, which credits parked untracked effects against `.effects`;
- `Runtime.parkedEffects`, `TurnCore.parkedWorkers` / `releasedBeforePark`;
- `TurnActor.waitForSettle(_:atMost:where:)`, `parkUntrackedWorker(_:)` (credit, re-check and
  continuation in one actor entry), `releaseParked(_:)` (credit retired, then resume, in one
  entry), `releaseAllParked()`;
- in run 2 only: `enterStep` marks the segment dirty while a quiescence waiter is registered.

The test is `Tests/SwiftStateTurnsTests/SettleProbeTests.swift` (P1a–P1c), on `CountMachine`.

Commands: `swift build --build-tests`, then run 1 `swift test --skip-build --filter
"SettleProbeTests|UntrackedEffectCountTests"`, run 2 (with the `enterStep` line)
`swift test --skip-build --filter "SwiftStateTurnsTests"`.

```diff
diff --git a/Sources/SwiftStateTurns/Runtime.swift b/Sources/SwiftStateTurns/Runtime.swift
index b884c360..3d273666 100644
--- a/Sources/SwiftStateTurns/Runtime.swift
+++ b/Sources/SwiftStateTurns/Runtime.swift
@@ -174,6 +174,8 @@ struct Runtime<M: TurnMachine> {
     /// `run` until the actor processes the worker's return (after that entry's mailbox take, if
     /// any, and before the result's step, if any).
     @usableFromInline var untrackedEffects: Int = 0
+    /// PROBE #1154 P1: of those, parked on a test gate (`parkUntrackedWorker`).
+    @usableFromInline var parkedEffects: Int = 0
     @usableFromInline var outputs: [M.Output] = []
     @usableFromInline var replies: [(InputID, Result<M.Reply, any Error>)] = []
     @usableFromInline var repliesAfter: [RequestID: [(InputID, Result<M.Reply, any Error>)]] = [:]
diff --git a/Sources/SwiftStateTurns/TurnActor.swift b/Sources/SwiftStateTurns/TurnActor.swift
index 78965008..f816c17d 100644
--- a/Sources/SwiftStateTurns/TurnActor.swift
+++ b/Sources/SwiftStateTurns/TurnActor.swift
@@ -946,7 +946,7 @@ extension TurnActor {
             waiter.continuation.resume(returning: false)
             return
         }
-        if core.rt.pendingCount(waiter.kinds, of: waiter.key) <= waiter.atMost {
+        if waiter.holds(core) {
             waiter.continuation.resume(returning: true)
             return
         }
@@ -954,6 +954,62 @@ extension TurnActor {
         core.quiescenceWaiters[id] = waiter
     }
 
+    /// PROBE #1154 P1: a settle wait: `kinds` pending at most `atMost` (parked untracked
+    /// effects credited) and the machine's predicate true, checked where the quiescence
+    /// waiters are.
+    @inlinable @discardableResult
+    package func waitForSettle(_ kinds: TurnWork, atMost: Int = 0, where predicate: @escaping @Sendable (M) -> Bool) async -> Bool {
+        let core = self.core
+        core.nextQuiescenceWaiter &+= 1
+        let id = core.nextQuiescenceWaiter
+        return await withTaskCancellationHandler {
+            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
+                self.registerQuiescenceWaiter(id, QuiescenceWaiter(kinds: kinds, key: nil, atMost: atMost, continuation: continuation, predicate: predicate))
+            }
+        } onCancel: {
+            Task { await self.quiescenceWaiterCancelled(id) }
+        }
+    }
+
+    /// PROBE #1154 P1: an untracked worker parks on a test gate, in one actor entry: the credit,
+    /// the waiters' re-check and the continuation. Returns when `releaseParked(run)` runs.
+    @inlinable package func parkUntrackedWorker(_ run: UInt64) async {
+        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
+            self.registerParked(run, continuation)
+        }
+    }
+
+    @inlinable func registerParked(_ run: UInt64, _ continuation: CheckedContinuation<Void, Never>) {
+        self.preconditionIsolated("TurnCore: a park registered off its actor")
+        let core = self.core
+        if core.releasedBeforePark.remove(run) != nil {
+            continuation.resume()
+            return
+        }
+        core.parkedWorkers[run] = continuation
+        core.rt.parkedEffects += 1
+        if !core.quiescenceWaiters.isEmpty { settleQuiescence() }
+    }
+
+    /// PROBE #1154 P1: retires the credit, then resumes the worker; in one entry, so no
+    /// waiter reads a released run as parked.
+    @inlinable package func releaseParked(_ run: UInt64) {
+        let core = self.core
+        guard let continuation = core.parkedWorkers.removeValue(forKey: run) else {
+            core.releasedBeforePark.insert(run)
+            return
+        }
+        core.rt.parkedEffects -= 1
+        continuation.resume()
+    }
+
+    /// PROBE #1154 P1: every parked run let go (a harness dropped, a teardown).
+    @inlinable package func releaseAllParked() {
+        for run in core.parkedWorkers.keys.sorted() { releaseParked(run) }
+    }
+
+    package var parkedEffectsForTesting: Int { core.rt.parkedEffects }
+
     @inlinable func quiescenceWaiterCancelled(_ id: UInt64) {
         core.quiescenceWaiters.removeValue(forKey: id)?.continuation.resume(returning: false)
     }
@@ -962,7 +1018,7 @@ extension TurnActor {
     @inlinable func settleQuiescence() {
         let core = self.core
         if core.quiescenceWaiters.isEmpty { return }
-        let reached = core.quiescenceWaiters.filter { core.rt.pendingCount($0.value.kinds, of: $0.value.key) <= $0.value.atMost }
+        let reached = core.quiescenceWaiters.filter { $0.value.holds(core) }
         for id in reached.keys.sorted() {
             core.quiescenceWaiters.removeValue(forKey: id)?.continuation.resume(returning: true)
         }
diff --git a/Sources/SwiftStateTurns/TurnCore.swift b/Sources/SwiftStateTurns/TurnCore.swift
index 53327b82..4058233e 100644
--- a/Sources/SwiftStateTurns/TurnCore.swift
+++ b/Sources/SwiftStateTurns/TurnCore.swift
@@ -72,12 +72,23 @@ struct QuiescenceWaiter<M: TurnMachine> {
     @usableFromInline var key: M.Key?
     @usableFromInline var atMost: Int
     @usableFromInline var continuation: CheckedContinuation<Bool, Never>
+    /// PROBE #1154 P1: the machine's own part of a settle, read on the actor.
+    @usableFromInline var predicate: (@Sendable (M) -> Bool)?
 
-    @inlinable init(kinds: TurnWork, key: M.Key?, atMost: Int, continuation: CheckedContinuation<Bool, Never>) {
+    @inlinable init(kinds: TurnWork, key: M.Key?, atMost: Int, continuation: CheckedContinuation<Bool, Never>, predicate: (@Sendable (M) -> Bool)? = nil) {
         self.kinds = kinds
         self.key = key
         self.atMost = atMost
         self.continuation = continuation
+        self.predicate = predicate
+    }
+
+    /// PROBE #1154 P1: an untracked effect parked on a test gate is credited.
+    @inlinable func holds(_ core: TurnCore<M>) -> Bool {
+        var count = core.rt.pendingCount(kinds, of: key)
+        if kinds.rawValue & TurnWork.effectsRawValue != 0, key == nil { count -= core.rt.parkedEffects }
+        guard count <= atMost else { return false }
+        return predicate?(core.machine) ?? true
     }
 }
 
@@ -327,6 +338,10 @@ public final class TurnCore<M: TurnMachine> {
     @exclusivity(unchecked)
     #endif
     @usableFromInline var nextQuiescenceWaiter: UInt64 = 0
+    /// PROBE #1154 P1: untracked workers parked on a test gate, by the gate's run ID.
+    @usableFromInline var parkedWorkers: [UInt64: CheckedContinuation<Void, Never>] = [:]
+    /// PROBE #1154 P1: releases that reached the core before their run parked.
+    @usableFromInline var releasedBeforePark: Set<UInt64> = []
     /// Tests: how many quiescence waiters are registered.
     package var quiescenceWaitersForTesting: Int { quiescenceWaiters.count }
     /// How much more mail this entry may step: `mailbox.capacity` at each entry, spent by
@@ -649,6 +664,9 @@ public final class TurnCore<M: TurnMachine> {
         if borrows < 0 { fatalError("TurnCore: a step was entered from inside a step") }
         if borrows > 0 { fatalError("TurnCore: a step was entered while a read is open") }
         borrows = -1
+        // PROBE #1154 P1: a step that only edits the model leaves no products and runs no
+        // segment; with a settle waiter registered it must still reach the segment's check.
+        if !quiescenceWaiters.isEmpty { rt.dirty = true }
         #if DEBUG
         stepCase = input.map(Self.caseName)
         #endif
diff --git a/Tests/SwiftStateTurnsTests/SettleProbeTests.swift b/Tests/SwiftStateTurnsTests/SettleProbeTests.swift
new file mode 100644
index 00000000..a80734eb
--- /dev/null
+++ b/Tests/SwiftStateTurnsTests/SettleProbeTests.swift
@@ -0,0 +1,113 @@
+import Foundation
+import SwiftStateTurns
+import Testing
+
+// PROBE #1154 P1 (throwaway, not for merge): a settle wait in the core with a machine predicate,
+// and untracked workers parked on a core-owned test gate credited against `.effects`.
+
+actor ParkActor: TurnActor {
+    let core: TurnCore<CountMachine>
+    nonisolated let fixture: Fixture
+
+    init(fixture: Fixture) {
+        self.fixture = fixture
+        core = TurnCore(CountMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
+        core.hooks.onQuiescenceRegistrationForTesting = { fixture.openCounted("registered") }
+    }
+
+    /// A label starting with "p<n>" parks on the core's gate as run n, then waits at "finish
+    /// <label>"; any other label works as `countPerform`.
+    @concurrent nonisolated func perform(_ effect: CountEffect) async -> CountInput? {
+        guard case let .work(label, returns, chain) = effect, label.hasPrefix("p"), let run = UInt64(label.dropFirst()) else {
+            return await countPerform(effect, fixture)
+        }
+        await parkTraced(run, label)
+        fixture.open("resumed \(label)")
+        await fixture.wait("finish \(label)")
+        return returns ? .done(label, chain: chain) : nil
+    }
+
+    /// Opens "parked <label>" in the same actor segment as the park's registration.
+    func parkTraced(_ run: UInt64, _ label: String) async {
+        fixture.open("parked \(label)")
+        await parkUntrackedWorker(run)
+    }
+
+    func flush(_ outputs: consuming [String]) {}
+    func go(_ input: CountInput) async { await send(input) }
+    func effects() -> Int { pendingWork(.effects) }
+    func parked() -> Int { parkedEffectsForTesting }
+    func waiters() -> Int { core.quiescenceWaitersForTesting }
+    func settle(_ predicate: @escaping @Sendable (CountMachine) -> Bool = { _ in true }) async -> Bool {
+        await waitForSettle(.effects, where: predicate)
+    }
+    func release(_ run: UInt64) { releaseParked(run) }
+    func releaseAll() { releaseAllParked() }
+}
+
+@Suite("PROBE #1154 P1: a core-owned settle", .timeLimit(.minutes(1)))
+struct SettleProbeTests {
+    @Test("P1a: the machine's predicate holds a quiet core's settle until a step makes it true")
+    func predicateHoldsTheWaiter() async {
+        let f = Fixture()
+        let a = ParkActor(fixture: f)
+        let settled = Task { await a.settle { m in m.log.contains { $0.hasPrefix("count") } } }
+        defer { settled.cancel() }
+        guard await f.reach("registered #1") else { return }
+        #expect(await a.effects() == 0)
+        #expect(await a.waiters() == 1, "a quiet core answered a settle whose predicate is false")
+        await a.go(.read(running: nil))
+        #expect(await firstOrBound(settled) == .success(true))
+        #expect(await a.waiters() == 0)
+        print("P1a: predicate false at quiet -> waiting; answered at the step that made it true")
+    }
+
+    @Test("P1b: a run parked on the core's gate settles; after its release it is counted until it returns")
+    func parkedRunSettles() async {
+        let f = Fixture()
+        let a = ParkActor(fixture: f)
+        defer { f.open("finish p1") }
+        await a.go(.run("p1", returns: false, chain: false))
+        guard await f.reach("parked p1") else { return }
+        #expect(await a.effects() == 1)
+        #expect(await a.parked() == 1)
+        // Parked: credited, so the settle answers at once.
+        #expect(await firstOrBound(Task { await a.settle() }) == .success(true))
+        // Released: the credit goes in the release's entry, before the worker resumes.
+        await a.release(1)
+        #expect(await a.parked() == 0)
+        guard await f.reach("resumed p1") else { return }
+        let after = Task { await a.settle() }
+        defer { after.cancel() }
+        guard await f.reach("registered #1") else { return }
+        #expect(await a.waiters() == 1, "a released run still out was read as settled")
+        f.open("finish p1")
+        #expect(await firstOrBound(after) == .success(true))
+        #expect(await a.effects() == 0)
+        print("P1b: parked -> settled at once; released -> waiter held until the worker returned")
+    }
+
+    @Test("P1c: a release before the park, and releasing every parked run, leave no credit")
+    func noCreditLeft() async {
+        let f = Fixture()
+        let a = ParkActor(fixture: f)
+        defer { for l in ["p7", "p8", "p9"] { f.open("finish \(l)") } }
+        // Released before it parked: the park returns at once, with no credit.
+        await a.release(9)
+        await a.go(.run("p9", returns: false, chain: false))
+        guard await f.reach("resumed p9") else { return }
+        #expect(await a.parked() == 0)
+        // Two parked, then the owner is gone: every run let go, every credit retired.
+        await a.go(.run("p7", returns: false, chain: false))
+        await a.go(.run("p8", returns: false, chain: false))
+        guard await f.reach("parked p7"), await f.reach("parked p8") else { return }
+        #expect(await a.parked() == 2)
+        await a.releaseAll()
+        #expect(await a.parked() == 0)
+        guard await f.reach("resumed p7"), await f.reach("resumed p8") else { return }
+        for l in ["p7", "p8", "p9"] { f.open("finish \(l)") }
+        #expect(await firstOrBound(Task { await a.settle() }) == .success(true))
+        #expect(await a.effects() == 0)
+        print("P1c: release-before-park and releaseAll leave parked == 0; settle answers after the returns")
+    }
+}
```
