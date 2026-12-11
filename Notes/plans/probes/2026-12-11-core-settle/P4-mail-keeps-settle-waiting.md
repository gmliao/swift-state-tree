# P4: mail pending keeps a settle waiting (#1154)

A throwaway test and its source, run on macOS (dev Mac, Swift 6.4.2, debug), not for merge. The
diff applies on top of P1's (`P1-core-settle-waiter.md`): a settle waiter (one with a predicate)
also requires an empty mailbox and no scheduled continuation. The test,
`SettleProbeTests.mailHoldsTheSettle`, posts mail on `MailCountActor` with its wake held
(`postForTesting(afterAppend:)`), registers a settle, then opens the wake. The continuation term
has no case of its own here (an assumption, carried to the implementation's red-first tests).

Commands: as P3's.

```diff
diff --git a/Sources/SwiftStateTurns/TurnCore.swift b/Sources/SwiftStateTurns/TurnCore.swift
index 4058233e..8cec3f27 100644
--- a/Sources/SwiftStateTurns/TurnCore.swift
+++ b/Sources/SwiftStateTurns/TurnCore.swift
@@ -88,7 +88,11 @@ struct QuiescenceWaiter<M: TurnMachine> {
         var count = core.rt.pendingCount(kinds, of: key)
         if kinds.rawValue & TurnWork.effectsRawValue != 0, key == nil { count -= core.rt.parkedEffects }
         guard count <= atMost else { return false }
-        return predicate?(core.machine) ?? true
+        guard let predicate else { return true }
+        // PROBE #1154 P4: a settle also waits for mail and a scheduled continuation.
+        if let mailbox = core.mailbox, !mailbox.isEmpty { return false }
+        if core.continuationScheduled { return false }
+        return predicate(core.machine)
     }
 }
 
diff --git a/Tests/SwiftStateTurnsTests/SettleProbeTests.swift b/Tests/SwiftStateTurnsTests/SettleProbeTests.swift
index a80734eb..104cb7eb 100644
--- a/Tests/SwiftStateTurnsTests/SettleProbeTests.swift
+++ b/Tests/SwiftStateTurnsTests/SettleProbeTests.swift
@@ -110,4 +110,22 @@ struct SettleProbeTests {
         #expect(await a.effects() == 0)
         print("P1c: release-before-park and releaseAll leave parked == 0; settle answers after the returns")
     }
+
+    @Test("P4: mail posted with its wake held keeps a settle waiting until it steps")
+    func mailHoldsTheSettle() async {
+        let f = Fixture()
+        let a = MailCountActor(fixture: f)
+        defer { f.open("wake") }
+        Task { _ = await a.postForTesting("m", afterAppend: { f.open("posted"); await f.wait("wake") }) }
+        guard await f.reach("posted") else { return }
+        let settled = Task { await a.waitForSettle(.effects, where: { _ in true }) }
+        defer { settled.cancel() }
+        // Mail in the mailbox, its wake held: the settle registers instead of answering.
+        guard await f.reach("registered #1") else { return }
+        print("P4: mail pending -> settle registered, not answered")
+        f.open("wake")
+        #expect(await firstOrBound(settled) == .success(true))
+        #expect(await a.lines() == ["mail m"])
+        print("P4: answered after the mail stepped")
+    }
 }
```
