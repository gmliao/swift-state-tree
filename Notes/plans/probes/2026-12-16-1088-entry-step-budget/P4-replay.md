# Compare live and replay step grouping

In a disposable checkout at the output header commit, apply the following zero-context patch with `git apply --unidiff-zero`. Run `swift test --filter replayStartsNoRemainderWake` in debug. The output starts at the Swift Testing banner. This instruments the existing MailboxCloseCheckTests case, leaving the mailbox and replay decisions unchanged. Count calls to enterStep between beginEntry calls. Compare nonempty groups to ignore empty wakes. The extra zero from finishReplay is harmless.

```diff
diff --git a/Sources/SwiftStateTurns/TurnActor.swift b/Sources/SwiftStateTurns/TurnActor.swift
index 5d6ac8d04..0b2efe561 100644
--- a/Sources/SwiftStateTurns/TurnActor.swift
+++ b/Sources/SwiftStateTurns/TurnActor.swift
@@ -135,0 +136 @@ extension TurnActor {
+        self.core.entrySizes.append(0)
diff --git a/Sources/SwiftStateTurns/TurnCore.swift b/Sources/SwiftStateTurns/TurnCore.swift
index a439c7659..98103caf7 100644
--- a/Sources/SwiftStateTurns/TurnCore.swift
+++ b/Sources/SwiftStateTurns/TurnCore.swift
@@ -158,0 +159 @@ public final class TurnCore<M: TurnMachine> {
+    @usableFromInline package var entrySizes: [Int] = []
@@ -676,0 +678 @@ public final class TurnCore<M: TurnMachine> {
+        if !entrySizes.isEmpty { entrySizes[entrySizes.count - 1] += 1 }
diff --git a/Tests/SwiftStateTurnsTests/MailboxCloseCheckTests.swift b/Tests/SwiftStateTurnsTests/MailboxCloseCheckTests.swift
index 983632b1b..ce1699a71 100644
--- a/Tests/SwiftStateTurnsTests/MailboxCloseCheckTests.swift
+++ b/Tests/SwiftStateTurnsTests/MailboxCloseCheckTests.swift
@@ -114,0 +115 @@ struct MailboxCloseCheckTests {
+        // Compare the live and replay reset points.
@@ -125,0 +127,5 @@ struct MailboxCloseCheckTests {
+        let a = await live.measuredSizes
+        let b = await replay.measuredSizes
+        print("entry steps live=\(a) replay=\(b)")
+        #expect(a.reduce(0, +) == b.reduce(0, +))
+        #expect(a.filter { $0 > 0 } != b.filter { $0 > 0 })
@@ -131,0 +138,4 @@ struct MailboxCloseCheckTests {
+
+private extension MailboxActor {
+    var measuredSizes: [Int] { core.entrySizes }
+}
```
