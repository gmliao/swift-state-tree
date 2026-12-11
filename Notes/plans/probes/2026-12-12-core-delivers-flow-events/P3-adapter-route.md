# P3: in-switch routing (`flowRoute`) on the adapter, inside its step wrapper

A throwaway test, not kept: the patch below, on origin/main 8919214e.
- `FlowEvent`, `FlowHost.flowEvent(of:)` (a requirement; a probe-only default `nil` keeps the other hosts building unchanged), and `flowRoute(_:_:_:)` (framed), `flowRoute(_:_:)` (frameless) and `flowRouteLate(_:)` as extension members, called by the host.
- The adapter's three engine cases become `case .result, .resume, .timer: _ = flowRoute(input, &turn)` inside its wrapper (`checkLanesDrained` before the switch, `drainLanes` + `releaseSettledWaits` after); its `handleLateResult` calls `flowRouteLate(input)` inside the same wrapper.

Green: all of SwiftStateTreeTransportTests with the patch. Its 4 known issues are main's own: `JoinPlayerIdentityTests:731`'s `withKnownIssue` (#1040, a reused session ID with no connection generation). Full runs on main-based heads the same night show the same `1290 tests in 191 suites passed … with 4 known issues`. Red variant: the adapter's `flowEvent(of:)` returns `nil` (the cases route nothing): the same run fails 1062 issues within 600 s (time limits and unanswered joins) and was stopped there. So the suites exercise the route.

```diff
diff --git a/Sources/SwiftStateTreeTransport/AdapterMachine.swift b/Sources/SwiftStateTreeTransport/AdapterMachine.swift
index 7f66402d4..d6ef43b03 100644
--- a/Sources/SwiftStateTreeTransport/AdapterMachine.swift
+++ b/Sources/SwiftStateTreeTransport/AdapterMachine.swift
@@ -276,12 +276,8 @@ package struct AdapterMachine: FlowHost {
             lagTimerInterval = nil
         case .lagWake:
             if lagTimerInterval != nil { turn.emit(.lagViewNeeded(epoch: lagTimerEpoch), for: .lagTimer) }
-        case .result(let seam, let result):
-            flowResult(seam, result, &turn)
-        case .resume(let id):
-            flowResume(id, &turn)
-        case .timer(let id, let at):
-            flowTimer(id, at: at, &turn)
+        case .result, .resume, .timer:
+            _ = flowRoute(input, &turn)
         case .membership(let item), .disconnect(let item), .register(let item):
             beginMembership(item, &turn)
         case .membershipTeardown:
@@ -429,7 +425,7 @@ package struct AdapterMachine: FlowHost {
 
     package mutating func handleLateResult(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
         checkLanesDrained()
-        if case .result(let seam, _) = input { flowLateResult(seam) }
+        _ = flowRouteLate(input)
         drainLanes(&turn)
         // An ended flow's worker returned: the waits that counted it may be settled now.
         releaseSettledWaits(&turn)
@@ -451,6 +447,14 @@ package struct AdapterMachine: FlowHost {
     package static func flowKey(_ instance: FlowInstanceID) -> Key { .flow(instance) }
     package static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
     package static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at: at) }
+    package static func flowEvent(of input: Input) -> FlowEvent? {
+        switch input {
+        case let .resume(id): .resume(id)
+        case let .timer(id, at): .timer(id, at: at)
+        case let .result(seam, result): .result(seam, result)
+        default: nil
+        }
+    }
     package static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect { .flow(seam, call) }
     /// The background syncs are triggers; a membership item's caller is answered `true` once its
     /// body ran (its exits refuse it instead).
diff --git a/Sources/SwiftStateTurns/Flow.swift b/Sources/SwiftStateTurns/Flow.swift
index 07bdb205d..0dfc0dd78 100644
--- a/Sources/SwiftStateTurns/Flow.swift
+++ b/Sources/SwiftStateTurns/Flow.swift
@@ -1111,6 +1111,8 @@ package protocol FlowHost: TurnMachine where BarrierPayload == FlowWait<HostWait
     /// The effect that runs a filed request (`FlowCall`): its worker calls the actor's
     /// `flowRun(_:_:behavior:)` and returns the result as the host's input for `flowResult`.
     static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect
+    /// The engine event `input` carries, if any: the inverse of the builders above.
+    static func flowEvent(of input: Input) -> FlowEvent?
     static func flowReply(_ value: any FlowValue) -> Reply
     /// The drain predicate (seam check 2). It takes the behavior, as `flowCallerFlag` and
     /// `flowFinalCheck` do: a host's drain state may live outside its plain-data model (the
@@ -3058,3 +3060,43 @@ extension FlowHost where Frame == FlowNoFrame {
         flowInputTurn(sequence, &frame, &turn)
     }
 }
+
+
+// MARK: - #1344 rev 2 probe: one routing call a host makes inside its own step wrapper
+
+/// An engine event a host's input carries.
+package enum FlowEvent {
+    case resume(FlowInstanceID)
+    case timer(FlowInstanceID, at: TurnInstant)
+    case result(FlowSeam, Result<any FlowValue, any Error>)
+}
+
+extension FlowHost {
+    /// Runs the engine's event `input` carries, with the host's frame. False for a host input.
+    package mutating func flowRoute(_ input: Input, _ frame: inout Frame, _ turn: inout Turn<Self>) -> Bool {
+        guard let event = Self.flowEvent(of: input) else { return false }
+        switch event {
+        case let .resume(id): _ = flowResume(id, &frame, &turn)
+        case let .timer(id, at): _ = flowTimer(id, at: at, &frame, &turn)
+        case let .result(seam, result): _ = flowResult(seam, result, &frame, &turn)
+        }
+        return true
+    }
+    /// A late result's engine part (`flowLateResult`); false for any other input.
+    package mutating func flowRouteLate(_ input: Input) -> Bool {
+        guard case let .result(seam, _)? = Self.flowEvent(of: input) else { return false }
+        flowLateResult(seam)
+        return true
+    }
+}
+
+extension FlowHost where Frame == FlowNoFrame {
+    package mutating func flowRoute(_ input: Input, _ turn: inout Turn<Self>) -> Bool {
+        var frame = FlowNoFrame()
+        return flowRoute(input, &frame, &turn)
+    }
+}
+
+extension FlowHost {
+    package static func flowEvent(of input: Input) -> FlowEvent? { nil }
+}
```
