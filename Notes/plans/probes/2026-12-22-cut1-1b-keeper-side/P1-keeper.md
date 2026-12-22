# Keeper probes for 1b: ending a join by identity, a wait at the core's end, a leave after the drain

Environment: main d63669c38, macOS, debug, Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1), 2026-12-22. `swift test --skip-build --filter K1bProbe`. Run as a throwaway: [`K1bProbe.swift`](K1bProbe.swift) copied into `Tests/SwiftStateTreeTests`, with this hook in the keeper, both removed after the run. Output: [`P1-keeper.out`](P1-keeper.out).

```diff
diff --git a/Sources/SwiftStateTree/Runtime/KeeperFlows.swift b/Sources/SwiftStateTree/Runtime/KeeperFlows.swift
index 46884f24b..1c791a647 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperFlows.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperFlows.swift
@@ -22,6 +22,8 @@ enum KeeperFlowTestCommand: Sendable {
     case beginCalled(definition: Int, value: any FlowValue)
     /// Releases every flow wait (`flowRelease`), so each parked instance resumes.
     case releaseAll
+    /// PROBE: ends every join instance by `flowEnd(where:)`.
+    case endJoins
 }
 
 /// A keeper flow's answer (#954): its value at `.done`, as the caller's `KeeperReply`. A
diff --git a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
index d0679e04c..8a20c789b 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
@@ -1062,6 +1062,9 @@ extension KeeperModel {
                    let caller {
                     turn.reply(to: caller, .failure(LandInputRejection.landClosed))
                 }
+            case .endJoins:
+                flowEnd(where: { _, name in name == "join" }, &turn)
+                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
             case .releaseAll:
                 flowRelease(where: { _ in true }, &turn)
                 if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
```
