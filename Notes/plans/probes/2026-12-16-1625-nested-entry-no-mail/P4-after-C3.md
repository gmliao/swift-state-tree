# C-3 comparison

Use a clean detached checkout of the output header revision. Apply the fenced diff as a temporary patch, restoring a single context space on blank context lines if needed. Build debug tests and run the SwiftStateTreeTransportTests filter serially (--no-parallel, --skip-build). Restore all patch paths afterwards.

Keep every P1625 line, the preceding suite and test starts where available, selected suite verdicts and the run verdict. Attribution uses the last serial start, so an escaped job could be misattributed. One reviewer identifier is stripped from test titles. Count by caller step, site, query, head case and result. Count occurrences, including repeated heads. The diagnostic stack observes synchronous borrow extent only. It cannot establish domain membership. A lock protects the head sample, which precedes the query and can miss a subsequent post.

Leave .build/control1625 absent. Under the mailbox lock compute the head sequence from the last accepted sequence and queue length. Compare to the previous sampled head of this very mailbox. A true repeat therefore identifies another observation of one undrained item.

```diff
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index 945b96bea..9900ba983 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -4539,5 +4539,19 @@ package actor TransportAdapter: TransportDelegate {
     func lagQuery(_ entry: String, _ query: AdapterMachine.Query) -> AdapterMachine.Answer? {
         guard !refusesNestedCoreEntry(entry, .query) else { return nil }
-        return self.query(query)
+        let caller = Probe1625.stack.last
+        let inSegment = core.isInSegment
+        let pending = caller == nil ? nil : mailbox?.probeHead
+        let answer = self.query(query)
+        if let caller, let pending {
+            func tag<T>(_ x: T) -> String { Mirror(reflecting: x).children.first?.label ?? String(describing: x) }
+            let result: String
+            switch answer {
+            case .count(let n): result = "count=\(n)"
+            case .applied(let b): result = "applied=\(b)"
+            default: result = tag(answer)
+            }
+            print("P1625", caller, entry, tag(query), tag(pending.0), result, "repeat", pending.1, "segment", inSegment, "skip", Probe1625.skip)
+        }
+        return answer
     }

diff --git a/Sources/SwiftStateTurns/TurnActor.swift b/Sources/SwiftStateTurns/TurnActor.swift
index 5d6ac8d04..cb5f24161 100644
--- a/Sources/SwiftStateTurns/TurnActor.swift
+++ b/Sources/SwiftStateTurns/TurnActor.swift
@@ -136,5 +136,5 @@ extension TurnActor {
         let core = self.core
         core.cachedNow = nil
-        if TurnCore<M>.usesMailbox, let mailbox = core.mailbox {
+        if TurnCore<M>.usesMailbox, !core.skipping1625, let mailbox = core.mailbox {
             #if DEBUG
             // No span is open between entries, so none owes the mailbox's close (#1093).
@@ -1011,5 +1011,5 @@ extension TurnActor {
             // The mailbox before every step, a capped segment's included; a check that stepped a
             // mail comes round again, so a mail its step posted is checked before the next.
-            if TurnCore<M>.usesMailbox, let mailbox = core.mailbox,
+            if TurnCore<M>.usesMailbox, !core.skipping1625, let mailbox = core.mailbox,
                core.mailReplay != nil ? takeStaged() : (!mailbox.isEmpty && takeMail(mailbox)) { continue }
             if !core.rt.abandoned.isEmpty {
@@ -1078,5 +1078,5 @@ extension TurnActor {
         // never removes physical mail, so it keeps that test too.
         var mailLeft = false
-        if TurnCore<M>.usesMailbox, let mailbox = core.mailbox {
+        if TurnCore<M>.usesMailbox, !core.skipping1625, let mailbox = core.mailbox {
             #if DEBUG
             core.hooks.onBeforeCloseCheckForTesting?()
@@ -1090,5 +1090,5 @@ extension TurnActor {
         }
         #if DEBUG
-        if TurnCore<M>.usesMailbox, let mailbox = core.mailbox, mailbox.checkingForTesting {
+        if TurnCore<M>.usesMailbox, !core.skipping1625, let mailbox = core.mailbox, mailbox.checkingForTesting {
             assertionFailure("TurnActor: a segment ended with the mailbox's close owed (#1093)")
         }
diff --git a/Sources/SwiftStateTurns/TurnCore.swift b/Sources/SwiftStateTurns/TurnCore.swift
index a439c7659..ee6a98f97 100644
--- a/Sources/SwiftStateTurns/TurnCore.swift
+++ b/Sources/SwiftStateTurns/TurnCore.swift
@@ -1,2 +1,23 @@
+import Foundation
+
+@usableFromInline package enum Probe1625 {
+    package static let skip = !FileManager.default.fileExists(atPath: URL(fileURLWithPath: #filePath)
+        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
+        .appendingPathComponent(".build/control1625").path)
+    @usableFromInline package static var stack: [String] {
+        get { Thread.current.threadDictionary["probe1625"] as? [String] ?? [] }
+        set { Thread.current.threadDictionary["probe1625"] = newValue }
+    }
+}
+extension TurnCore {
+    package var probeState: String { "budget=\(mailBudget) remainder=\(mailboxWakeScheduled) owed=\(tookMailThisSpan)" }
+    package func outerProbe(_ body: () -> Void) {
+        enterStep(nil)
+        defer { leaveStep() }
+        body()
+    }
+    @usableFromInline var skipping1625: Bool { Probe1625.skip && !Probe1625.stack.isEmpty }
+}
+
 // The machine, the runtime and the step.

@@ -680,4 +701,5 @@ public final class TurnCore<M: TurnMachine> {
         #if DEBUG
         stepCase = input.map(Self.caseName)
+        Probe1625.stack.append(String(String(describing: M.self).prefix(24)) + "/" + (stepCase ?? "nonInput"))
         #endif
     }
@@ -689,4 +711,5 @@ public final class TurnCore<M: TurnMachine> {
         if !settleWaiters.isEmpty, !rt.dirty { checkSettleWaiters() }
         #if DEBUG
+        Probe1625.stack.removeLast()
         stepCase = nil
         if rt.flowDeciding { flowDecidingTrap("leaving the step") }
diff --git a/Sources/SwiftStateTurns/TurnMailbox.swift b/Sources/SwiftStateTurns/TurnMailbox.swift
index 6e7f35e25..72ae87db6 100644
--- a/Sources/SwiftStateTurns/TurnMailbox.swift
+++ b/Sources/SwiftStateTurns/TurnMailbox.swift
@@ -20,4 +20,13 @@ public final class TurnMailbox<Mail: Sendable>: @unchecked Sendable {
     /// it has handed out. Every index is modulo the physical slot count, `slots.count`: the
     /// ordinary quota `capacity` is a count, not the ring's size.
+    private var observed1625: UInt64?
+    package var probeHead: (Mail, Bool)? {
+        lock.lock()
+        defer { lock.unlock() }
+        guard count > 0, let mail = slots[head]?.mail else { return nil }
+        let sequence = lastSequence - UInt64(count) + 1
+        defer { observed1625 = sequence }
+        return (mail, observed1625 == sequence)
+    }
     private var slots: [Slot?]
     private var head = 0
diff --git a/Tests/SwiftStateTurnsTests/MailboxTests.swift b/Tests/SwiftStateTurnsTests/MailboxTests.swift
index 565a8698d..61cdc154c 100644
--- a/Tests/SwiftStateTurnsTests/MailboxTests.swift
+++ b/Tests/SwiftStateTurnsTests/MailboxTests.swift
@@ -6,6 +6,45 @@ import Testing
 /// Numbers follow the plan's §5 (`Notes/plans/2026-11-21-turn-core-mailbox.md`). Every
 /// interleaving is ordered by a gate or a hook, never by timing.
+extension MailboxActor {
+    func simulate1625(_ nested: Bool) {
+        let outer = TurnCore(MailboxMachine(), queueLimit: 64, maxReleasesPerBatch: 64, clock: clock, mailboxCapacity: 2)
+        let before = core.probeState
+        if nested {
+            outer.outerProbe {
+                _ = query(.ask("B"))
+                send(.script([.note("dirty")]))
+            }
+        }
+        print("P2 before", before, "after", core.probeState)
+        #expect(before == core.probeState)
+        #expect(!log.contains("mail target"))
+    }
+}
 @Suite("Mailbox")
 struct MailboxTests {
+    @Test func wake1625() async {
+        for remainder in [false,true] {
+            for nested in [false,true] {
+                let a = await MailboxActor.started(mailboxCapacity: 2)
+                if remainder {
+                    await a.holdRemainderWakes()
+                    await Self.heldPost(a, MailNote("one", then: [.post("target", then: [.note("done")])]))
+                    _ = a.post(MailNote("two"))
+                    a.fixture.open("wake one")
+                    await a.fixture.reach("remainder #1")
+                } else {
+                    await a.holdEdgeWakes()
+                    _ = a.post(MailNote("target", then: [.note("done")]))
+                    await a.fixture.reach("edge #1")
+                }
+                await a.simulate1625(nested)
+                a.fixture.open(remainder ? "remainder go" : "edge go")
+                await a.fixture.reach("flushed done")
+                let count = await a.log.filter { $0 == "mail target" }.count
+                print("P2 remainder", remainder, "nested", nested, "deliveries", count)
+                #expect(count == 1)
+            }
+        }
+    }
     /// Posts `note` from a task of its own, held between the append and the wake: "appended
     /// `label`" opens after the append, and the wake waits for "wake `label`".
```
