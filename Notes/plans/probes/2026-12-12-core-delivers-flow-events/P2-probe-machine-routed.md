# P2: the core routes the engine's events on one test machine

A throwaway test, not kept: the patch below, applied to bb9bbab7.
- `TurnMachine.routeEngineInput(_:late:_:)`, default `false`; `TurnCore.step` and `stepStale` offer each input to it before `handle` / `handleLateResult`.
- `FlowHost` gets three requirements with defaults: `flowEvent(of:)` (default `nil`: the host still routes by hand), `flowDeliver` (frameless default in `where Frame == FlowNoFrame`; an unconstrained default that traps for a framed host), and `flowStepped` (default empty). They are requirements, not extension-only members, so the default router calls the host's own version (P1 shows the witness rule).
- `FlowProbeMachine`'s `handle` traps on `.resume`, `.timer` and `.result`; its meter wrap and cancel-flag check move to its `flowDeliver`, its board events to `flowStepped`. A late result runs the engine's `flowLateResult` in the router and still reaches the host's `handleLateResult` (returns `false`), which keeps its "late" event.

The first build failed: a frameless `flowDeliver` in the unconstrained extension can't pass `FlowNoFrame` as `Self.Frame` (`Flow.swift: error: cannot convert value of type 'FlowNoFrame' to expected argument type 'Self.Frame'`), so the frameless default lives in the constrained extension.

```diff
diff --git a/Sources/SwiftStateTurns/Flow.swift b/Sources/SwiftStateTurns/Flow.swift
index 07bdb205d..d20e80495 100644
--- a/Sources/SwiftStateTurns/Flow.swift
+++ b/Sources/SwiftStateTurns/Flow.swift
@@ -1111,6 +1111,10 @@ package protocol FlowHost: TurnMachine where BarrierPayload == FlowWait<HostWait
     /// The effect that runs a filed request (`FlowCall`): its worker calls the actor's
     /// `flowRun(_:_:behavior:)` and returns the result as the host's input for `flowResult`.
     static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect
+    /// #1238 P2: requirements, so a host's own version is the witness the default router calls.
+    static func flowEvent(of input: Input) -> FlowEvent?
+    mutating func flowDeliver(_ event: FlowEvent, _ turn: inout Turn<Self>)
+    mutating func flowStepped(_ event: FlowEvent, _ turn: inout Turn<Self>)
     static func flowReply(_ value: any FlowValue) -> Reply
     /// The drain predicate (seam check 2). It takes the behavior, as `flowCallerFlag` and
     /// `flowFinalCheck` do: a host's drain state may live outside its plain-data model (the
@@ -3058,3 +3062,47 @@ extension FlowHost where Frame == FlowNoFrame {
         flowInputTurn(sequence, &frame, &turn)
     }
 }
+
+
+// MARK: - #1238 probe P2: the core routes the engine's events
+
+/// An engine event, as the core hands it to a flow host.
+package enum FlowEvent {
+    case resume(FlowInstanceID)
+    case timer(FlowInstanceID, at: TurnInstant)
+    case result(FlowSeam, Result<any FlowValue, any Error>)
+}
+
+extension FlowHost {
+    /// The engine event an input carries, if any. Default: none (the host routes by hand).
+    package static func flowEvent(of input: Input) -> FlowEvent? { nil }
+    /// A framed host lends its frame in its own `flowDeliver`; reaching this one is a host bug.
+    package mutating func flowDeliver(_ event: FlowEvent, _ turn: inout Turn<Self>) {
+        preconditionFailure("#1238: a framed flow host that routes through the core implements flowDeliver")
+    }
+    /// After an event ran: the host's own work. Default: nothing.
+    package mutating func flowStepped(_ event: FlowEvent, _ turn: inout Turn<Self>) {}
+    package mutating func routeEngineInput(_ input: Input, late: Bool, _ turn: inout Turn<Self>) -> Bool {
+        guard let event = Self.flowEvent(of: input) else { return false }
+        if late {
+            guard case let .result(seam, _) = event else { return false }
+            // The engine's part; the host's `handleLateResult` still runs for its own work.
+            flowLateResult(seam)
+            return false
+        }
+        flowDeliver(event, &turn)
+        flowStepped(event, &turn)
+        return true
+    }
+}
+
+extension FlowHost where Frame == FlowNoFrame {
+    /// Runs one engine event, frameless.
+    package mutating func flowDeliver(_ event: FlowEvent, _ turn: inout Turn<Self>) {
+        switch event {
+        case let .resume(id): flowResume(id, &turn)
+        case let .timer(id, at): flowTimer(id, at: at, &turn)
+        case let .result(seam, result): flowResult(seam, result, &turn)
+        }
+    }
+}
diff --git a/Sources/SwiftStateTurns/Machine.swift b/Sources/SwiftStateTurns/Machine.swift
index f534a2e21..ceb1d9c43 100644
--- a/Sources/SwiftStateTurns/Machine.swift
+++ b/Sources/SwiftStateTurns/Machine.swift
@@ -78,6 +78,9 @@ public protocol TurnMachine: Sendable {
     /// too: the input's begin is over, and a later begin is a new decision of the step.
     func admissionStamp(for input: Input, _ behavior: Behavior) -> AdmissionStamp?
     mutating func handle(_ input: Input, _ turn: inout Turn<Self>)
+    /// #1238 probe P2: the core offers each input to this first; `true` means it was the
+    /// engine's, and `handle` isn't called. Default: false.
+    mutating func routeEngineInput(_ input: Input, late: Bool, _ turn: inout Turn<Self>) -> Bool
     /// A request closed without its completion. Default: nothing.
     mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>)
     /// The result of a request that had already closed: its worker has returned. Default: nothing.
@@ -107,6 +110,7 @@ extension TurnMachine {
     @inlinable public func admissionStamp(for input: Input, _ behavior: Behavior) -> AdmissionStamp? { nil }
     @inlinable public mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>) {}
     @inlinable public mutating func handleLateResult(_ input: Input, _ turn: inout Turn<Self>) {}
+    @inlinable public mutating func routeEngineInput(_ input: Input, late: Bool, _ turn: inout Turn<Self>) -> Bool { false }
 }
 
 extension TurnMachine {
diff --git a/Sources/SwiftStateTurns/TurnCore.swift b/Sources/SwiftStateTurns/TurnCore.swift
index 53327b822..d293dad7d 100644
--- a/Sources/SwiftStateTurns/TurnCore.swift
+++ b/Sources/SwiftStateTurns/TurnCore.swift
@@ -681,6 +681,7 @@ public final class TurnCore<M: TurnMachine> {
         enterStep(input)
         defer { leaveStep() }
         var turn = Turn<M>(core: self, input: caller, admission: admission)
+        if machine.routeEngineInput(input, late: false, &turn) { return }
         machine.handle(input, &turn)
     }
 
@@ -689,6 +690,7 @@ public final class TurnCore<M: TurnMachine> {
         enterStep(input)
         defer { leaveStep() }
         var turn = Turn<M>(core: self, input: nil)
+        if machine.routeEngineInput(input, late: true, &turn) { return }
         machine.handleLateResult(input, &turn)
     }
 
diff --git a/Tests/SwiftStateTurnsTests/Support/FlowProbeMachine.swift b/Tests/SwiftStateTurnsTests/Support/FlowProbeMachine.swift
index cb77ebfff..ca2e5ebc3 100644
--- a/Tests/SwiftStateTurnsTests/Support/FlowProbeMachine.swift
+++ b/Tests/SwiftStateTurnsTests/Support/FlowProbeMachine.swift
@@ -209,23 +209,8 @@ struct FlowProbeMachine: FlowHost {
             turn.behavior.board.event("begun")
         case .fire(let start, let value):
             flowBegin(start, value: value, &turn)
-        case .resume(let id):
-            #if DEBUG
-            // A raw cancellation sets the flag synchronously; only its actor hop clears it.
-            if let caller = flows.records[id]?.caller, turn.callerCancelFlag(caller) {
-                turn.behavior.board.event("resume with cancel flag")
-            }
-            #endif
-            HostCallMeter.$current.withValue(turn.behavior.board.meter) {
-                flowResume(id, &turn)
-            }
-            turn.behavior.board.event("resumed")
-        case .timer(let id, let at):
-            flowTimer(id, at: at, &turn)
-            turn.behavior.board.event("timer")
-        case .result(let seam, let result):
-            flowResult(seam, result, &turn)
-            turn.behavior.board.event("result")
+        case .resume, .timer, .result:
+            preconditionFailure("#1238 P2: the core routes engine inputs")
         case .release(let key):
             flowRelease(where: { $0 == key }, &turn)
             // An output, so the actor's flush runs between this step and the resumes it queued.
@@ -278,10 +263,39 @@ struct FlowProbeMachine: FlowHost {
     }
 
     mutating func handleLateResult(_ input: Input, _ turn: inout Turn<FlowProbeMachine>) {
-        if case .result(let seam, _) = input { flowLateResult(seam) }
         turn.behavior.board.event("late")
     }
 
+    // #1238 P2: the core routes; the host keeps only its own work around the event.
+    static func flowEvent(of input: Input) -> FlowEvent? {
+        switch input {
+        case let .resume(id): .resume(id)
+        case let .timer(id, at): .timer(id, at: at)
+        case let .result(seam, result): .result(seam, result)
+        default: nil
+        }
+    }
+    mutating func flowDeliver(_ event: FlowEvent, _ turn: inout Turn<FlowProbeMachine>) {
+        switch event {
+        case let .resume(id):
+            #if DEBUG
+            if let caller = flows.records[id]?.caller, turn.callerCancelFlag(caller) {
+                turn.behavior.board.event("resume with cancel flag")
+            }
+            #endif
+            HostCallMeter.$current.withValue(turn.behavior.board.meter) { flowResume(id, &turn) }
+        case let .timer(id, at): flowTimer(id, at: at, &turn)
+        case let .result(seam, result): flowResult(seam, result, &turn)
+        }
+    }
+    mutating func flowStepped(_ event: FlowEvent, _ turn: inout Turn<FlowProbeMachine>) {
+        switch event {
+        case .resume: turn.behavior.board.event("resumed")
+        case .timer: turn.behavior.board.event("timer")
+        case .result: turn.behavior.board.event("result")
+        }
+    }
+
     mutating func handleWaitEnded(_ ended: ReleasedWait<FlowProbeMachine>, _ why: WaitEnd, _ turn: inout Turn<FlowProbeMachine>) {
         // Every barrier wait of this host is a flow's.
         _ = flowWaitEnded(ended, why, &turn)
```
