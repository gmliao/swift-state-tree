# P4: exact tick counts, settling on arrival plus effects in flight

Throwaway, not for merge: a probe-only patch to Sources (reverted right after the run, never committed to a branch), the second version of `Tests/SwiftStateTreeTests/HarnessProbe.swift`, and a suite appended to `Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift`. Run: `swift build --build-tests`, then `swift test --skip-build --filter HarnessProbeTests` (macOS arm64, debug).

The script per run: p1 joins as session a; p1 rejoins as session b, which kicks a (a leave no call owns) whose OnLeave resolver is held on a gate; the gate opens; the rejoin's OnJoin resolver reads the save. `byPhase: false` settles as P1 did. `byPhase: true` settles on: the begun joins were taken at intake, no join or leave resolver effect is in flight, and no input drain is scheduled; it reads the finished count before it steps.

## The Sources patch

```diff
diff --git a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
index d9aec0e5..8b9fc074 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
@@ -119,6 +119,8 @@ enum KeeperWaitCount: Hashable, Sendable {
     case freezeRegistrations
     /// Joins waiting now on `player`'s leave in flight (`waitForLeaveEndWaitersForTesting`).
     case leaveEnd(PlayerID)
+    /// PROBE #1136: join inputs stepped since the start.
+    case joinsTaken
 }
 
 /// What a waiting caller holds; it comes back once, released or ended.
@@ -837,12 +839,14 @@ extension KeeperModel: TurnMachine {
             clientEventStep(behavior, store, &turn, event, who, caller: caller)
         case let .join(call):
             let caller = turn.input
+            joinsTakenForTesting += 1
             joinDrive(behavior, store, &turn, call: call, caller: caller, decided: nil) { m, side, outputs in
                 // Cancelled while queued or during the initialization's wait: void (MF2).
                 if call.callerCancelled { throw CancellationError() }
                 return try m.joinBegin(behavior, &side, &outputs, call)
             }
         case let .joinStepped(stage, caller, result):
+            flowEffectsForTesting -= 1
             joinStepped(behavior, store, &turn, stage, caller: caller, result)
         case let .leave(who):
             let caller = turn.input
@@ -851,6 +855,7 @@ extension KeeperModel: TurnMachine {
             }
             leaveDrive(behavior, store, &turn, request, .reply(caller))
         case let .leaveStepped(capture, continuation, result):
+            flowEffectsForTesting -= 1
             switch result {
             case let .failure(error):
                 step(behavior, store) { m, side, outputs in m.leaveResolversFailed(behavior, &side, &outputs, capture, error: error) }
@@ -1244,6 +1249,7 @@ extension KeeperModel: TurnMachine {
             let initialization = (arrivals.0, didInitialize), freezes = arrivals.1
             if kind == .waitCount, leaveEndWaiters == nil { leaveEndWaiters = leaveEndWaiterCounts(&turn) }
             let counts = leaveEndWaiters ?? [:]
+            let joinsTaken = (flowEffectsForTesting == 0 && !inputDrainScheduled) ? joinsTakenForTesting : -1
             let released = turn.release { key in
                 guard case let .test(wait) = key, wait.kind == kind else { return false }
                 switch wait {
@@ -1251,7 +1257,7 @@ extension KeeperModel: TurnMachine {
                 case .inputDrainIdle: return !drainScheduled
                 case let .requestedSyncWork(atMost): return work <= atMost
                 case let .waitCount(count, atLeast):
-                    return Self.waitCountReached(count, atLeast: atLeast, initialization: initialization, freezes: freezes, leaveEndWaiters: counts)
+                    return Self.waitCountReached(count, atLeast: atLeast, initialization: initialization, freezes: freezes, leaveEndWaiters: counts, joinsTaken: joinsTaken)
                 }
             }
             endTestWaits(released, behavior)
@@ -1561,16 +1567,17 @@ extension KeeperModel: TurnMachine {
     func waitCountReached(_ kind: KeeperWaitCount, atLeast: Int, arrivals: (initialization: Int, freezes: Int), _ turn: inout Turn<KeeperModel<State>>) -> Bool {
         let leaveEndWaiters = leaveEndWaiterCounts(&turn)
         return Self.waitCountReached(kind, atLeast: atLeast, initialization: (arrivals.initialization, didInitialize),
-                                     freezes: arrivals.freezes, leaveEndWaiters: leaveEndWaiters)
+                                     freezes: arrivals.freezes, leaveEndWaiters: leaveEndWaiters, joinsTaken: (flowEffectsForTesting == 0 && !inputDrainScheduled) ? joinsTakenForTesting : -1)
     }
 
     private static func waitCountReached(
-        _ kind: KeeperWaitCount, atLeast: Int, initialization: (arrivals: Int, ended: Bool), freezes: Int, leaveEndWaiters: [PlayerID: Int]
+        _ kind: KeeperWaitCount, atLeast: Int, initialization: (arrivals: Int, ended: Bool), freezes: Int, leaveEndWaiters: [PlayerID: Int], joinsTaken: Int
     ) -> Bool {
         switch kind {
         case .initialization: initialization.arrivals >= atLeast || initialization.ended
         case .freezeRegistrations: freezes >= atLeast
         case let .leaveEnd(player): (leaveEndWaiters[player] ?? 0) >= atLeast
+        case .joinsTaken: joinsTaken >= atLeast
         }
     }
 
@@ -2661,6 +2668,7 @@ extension KeeperModel {
             }
             switch request {
             case .runCanJoinResolvers:
+                flowEffectsForTesting += 1
                 turn.run(.join(request, .canJoinResolvers(call), caller: caller))
                 return
             case let .holdThenKickCheck(made):
@@ -2734,6 +2742,7 @@ extension KeeperModel {
                 })
                 if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
             case let .runOnJoinResolvers(made, capture, _, _):
+                flowEffectsForTesting += 1
                 turn.run(.join(request, .onJoinResolvers(made, capture), caller: caller))
                 return
             case let .awaitInputTurn(outcome, sequence):
@@ -3061,6 +3070,7 @@ extension KeeperModel {
                 m.endJoinArrival(decided.arrival, of: decided.playerID)
             }
         }
+        joinsFinishedForTesting += 1
         if let caller { turn.reply(to: caller, .success(.join(result))) }
     }
 
@@ -3077,6 +3087,7 @@ extension KeeperModel {
         case .done:
             continueAfterLeave(behavior, store, &turn, .success(()), continuation)
         case .runOnLeaveResolvers:
+            flowEffectsForTesting += 1
             turn.run(.leave(request, continuation))
         case let .awaitInputTurn(sequence):
             awaitCoreInputTurn(behavior, store, &turn, sequence, .leave(continuation))
diff --git a/Sources/SwiftStateTree/Runtime/KeeperModel.swift b/Sources/SwiftStateTree/Runtime/KeeperModel.swift
index a6025a13..14a00776 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperModel.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperModel.swift
@@ -210,6 +210,10 @@ struct KeeperModel<State: StateNodeProtocol> {
     var debugFrozen: Bool = false
     /// Tick bodies and tickless input processing currently running.
     var debugInFlightWork: Int = 0
+    /// PROBE #1136: join inputs stepped, and joins finished.
+    var joinsTakenForTesting: Int = 0
+    var joinsFinishedForTesting: Int = 0
+    var flowEffectsForTesting: Int = 0
     var debugNextWaiterID: UInt64 = 0
     /// Generation of the freeze in effect, if any.
     var debugActiveGeneration: UInt64?
diff --git a/Sources/SwiftStateTree/Runtime/LandKeeper.swift b/Sources/SwiftStateTree/Runtime/LandKeeper.swift
index bd702df5..ac81a34b 100644
--- a/Sources/SwiftStateTree/Runtime/LandKeeper.swift
+++ b/Sources/SwiftStateTree/Runtime/LandKeeper.swift
@@ -1934,6 +1934,11 @@ public actor LandKeeper<State: StateNodeProtocol>: LandKeeperProtocol {
         modelCounter("actionSlotIsFilledForTesting", refused: false) { $0.actionSlots[sequence]?.result != nil }
     }
 
+    /// PROBE #1136.
+    package func joinCountsForTesting() -> (taken: Int, finished: Int) {
+        modelCounter("joinCountsForTesting", refused: (0, 0)) { ($0.joinsTakenForTesting, $0.joinsFinishedForTesting) }
+    }
+
     /// Test hook: the in-flight work count `debugFreeze` waits on.
     package func debugInFlightWorkForTesting() -> Int {
         modelCounter("debugInFlightWorkForTesting", refused: 0) { $0.debugInFlightWork }
```

## HarnessProbe.swift, second version

```swift
// Probe prototype for #1136 (not for merge): the smallest harness that compiles against main.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

struct StepBound: Sendable {
    let ticks: Int
    static func ticks(_ n: Int) -> StepBound { StepBound(ticks: n) }
}

struct HarnessFailure: Error, CustomStringConvertible {
    let description: String
}

final class HarnessCall<Reply: Sendable>: Sendable {
    let label: String
    let task: Task<Reply, any Error>
    let done: EventLog
    init(label: String, task: Task<Reply, any Error>, done: EventLog) {
        self.label = label; self.task = task; self.done = done
    }
    var ended: Bool { !done.events.isEmpty }
}

final class KeeperTestHarness<State: StateNodeProtocol>: @unchecked Sendable {
    let keeper: LandKeeper<State>
    let hasTicks: Bool
    /// v2: "rest" = the begun joins arrived, and the core has no open request, follow-up or drain.
    let byPhase: Bool
    private let lock = NSLock()
    private var begunJoins = 0
    private(set) var ticksStepped: [String: Int] = [:]
    var tag: String { hasTicks ? "tick" : "tickless" }

    init(_ definition: LandDefinition<State>, initialState: State, landID: String, byPhase: Bool = true) {
        self.byPhase = byPhase
        keeper = LandKeeper<State>(definition: definition, initialState: initialState, autoStartLoops: false, landID: landID)
        hasTicks = definition.lifetimeHandlers.tickHandler != nil
    }

    var state: State { get async { await keeper.currentState() } }

    /// Submits `operation` without awaiting its reply.
    func begin<Reply: Sendable>(
        _ label: String, _ operation: @escaping @Sendable (LandKeeper<State>) async throws -> Reply
    ) -> HarnessCall<Reply> {
        let done = EventLog()
        let keeper = keeper
        let task = Task {
            defer { done.append("ended") }
            return try await operation(keeper)
        }
        return HarnessCall(label: label, task: task, done: done)
    }

    /// Main has no per-call milestone: "settled" is the keeper's two test waits.
    func settle() async {
        guard byPhase, let core = keeper.liveTurns else {
            await keeper.waitForInFlightWorkForTesting()
            await keeper.waitForInputDrainIdleForTesting()
            return
        }
        let begun = lock.withLock { begunJoins }
        await core.waitForWaitCountForTesting(.joinsTaken, atLeast: begun)
        repeat {
            await core.waitForQuiescence([.followUps, .requests])
            await keeper.waitForInputDrainIdleForTesting()
        } while await core.pendingWork([.followUps, .requests]) > 0
    }

    /// v2: whether every begun join has finished in the keeper (its reply is on its way).
    private func joinsAllFinished() async -> Bool {
        guard byPhase else { return false }
        let begun = lock.withLock { begunJoins }
        return await keeper.joinCountsForTesting().finished >= begun
    }

    private func settledOrEnded<Reply>(_ call: HarnessCall<Reply>) async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let a = Task { _ = await call.done.waitFor { !$0.isEmpty }; continuation.yield() }
        let b = Task { await self.settle(); continuation.yield() }
        for await _ in stream { break }
        a.cancel(); b.cancel()
    }

    /// The call's reply. Steps a tick only when the keeper is settled and the call is unanswered.
    func reply<Reply: Sendable>(of call: HarnessCall<Reply>, within bound: StepBound) async throws -> Reply {
        var stepped = 0
        while true {
            await settledOrEnded(call)
            if call.ended {
                lock.withLock { ticksStepped[call.label] = stepped }
                return try await call.task.value
            }
            if await joinsAllFinished() { _ = await call.done.waitFor { !$0.isEmpty }; continue }
            guard hasTicks else {
                guard await call.done.waitFor({ !$0.isEmpty }) else {
                    throw HarnessFailure(description: "awaited \(call.label)'s reply; the tickless land is settled and nothing answered it")
                }
                continue
            }
            guard stepped < bound.ticks else {
                let pending = await keeper.pendingItemSequencesForTesting()
                throw HarnessFailure(description: "awaited \(call.label)'s reply; unanswered after \(stepped) tick(s); pending input sequences \(pending)")
            }
            await keeper.stepTickOnce()
            stepped += 1
        }
    }

    func join(_ player: String, client: String, within bound: StepBound = .ticks(4)) async throws -> JoinDecision {
        let call = beginJoin(player, client: client)
        return try await reply(of: call, within: bound)
    }

    func beginJoin(_ player: String, client: String) -> HarnessCall<JoinDecision> {
        lock.withLock { begunJoins += 1 }
        return begin("join(\(player) as \(client))") { keeper in
            try await keeper.join(
                session: PlayerSession(playerID: player), clientID: ClientID(client),
                sessionID: SessionID(client), services: LandServices()
            )
        }
    }

    func advance(ticks: Int) async {
        for _ in 0..<ticks { await settle(); await keeper.stepTickOnce() }
        await settle()
    }

    /// Settle, check, step: at most `bound.ticks` ticks; the predicate sees a settled state.
    func advanceUntil(_ what: String, within bound: StepBound, _ predicate: @Sendable (State) -> Bool) async throws {
        var stepped = 0
        while true {
            await settle()
            let snapshot = await keeper.currentState()
            if predicate(snapshot) {
                lock.withLock { ticksStepped[what] = stepped }
                return
            }
            guard hasTicks else {
                throw HarnessFailure(description: "awaited \(what); the tickless land is settled and nothing can run; state: \(snapshot)")
            }
            guard stepped < bound.ticks else {
                throw HarnessFailure(description: "awaited \(what); not reached after \(stepped) tick(s); state: \(snapshot)")
            }
            await keeper.stepTickOnce()
            stepped += 1
        }
    }
}
```

## The suite appended to TakeoverHandoffTests.swift

```diff
diff --git a/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift b/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
index 37b96e5d..6e4e050c 100644
--- a/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
+++ b/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
@@ -163,3 +163,50 @@ struct TakeoverHandoffTests {
         #expect(await keeper.currentState().loaded == ["p1:a=none", "p1:b=saved-by-a"])
     }
 }
+
+// PROBE #1136 (not for merge): exact tick counts of the handoff through the harness, many runs.
+@Suite("PROBE harness tick counts", .timeLimit(.minutes(5)), .resolverDeadlinesOff, .serialized)
+struct HarnessProbeTests {
+    static func run(tick: Bool, byPhase: Bool, heldRejoin: Bool) async throws -> String {
+        let landID = "harness-probe:\(UUID().uuidString)"
+        let land = KeeperTestHarness(makeHandoffDefinition(tick: tick), initialState: HandoffState(), landID: landID, byPhase: byPhase)
+        let store = HandoffStores.store(for: landID)
+        defer { store.gate.open() }
+        _ = try await land.join("p1", client: "a")
+        try await land.advanceUntil("load a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
+        let rejoin = land.beginJoin("p1", client: "b")
+        #expect(await store.gate.waitForArrivals(1))
+        if heldRejoin {
+            // The old session's save is still held: a settle must not return, so no tick is stepped.
+            let settled = EventLog()
+            let waiter = Task { await land.settle(); settled.append("settled") }
+            try? await Task.sleep(for: .milliseconds(50))
+            let early = !settled.events.isEmpty
+            store.gate.open()
+            await waiter.value
+            return "settle returned while the save was held: \(early)"
+        }
+        store.gate.open()
+        _ = try await land.reply(of: rejoin, within: .ticks(4))
+        try await land.advanceUntil("load b", within: .ticks(2)) { $0.loaded.count == 2 }
+        #expect(await land.state.loaded == ["p1:a=none", "p1:b=saved-by-a"])
+        let t = land.ticksStepped
+        return "join a \(t["join(p1 as a)"]!), load a \(t["load a"]!), join b \(t["join(p1 as b)"]!), load b \(t["load b"]!)"
+    }
+
+    @Test("tick counts over 300 runs", arguments: [false, true], [false, true])
+    func counts(tick: Bool, byPhase: Bool) async throws {
+        var seen: [String: Int] = [:]
+        for _ in 0..<300 { seen[try await Self.run(tick: tick, byPhase: byPhase, heldRejoin: false), default: 0] += 1 }
+        for (line, n) in seen.sorted(by: { $0.key < $1.key }) {
+            print("probe[\(tick ? "tick" : "tickless"), settle by \(byPhase ? "phase" : "idleness")]: \(n) x  \(line)")
+        }
+    }
+
+    @Test("a held resolver keeps the land unsettled", arguments: [false, true])
+    func held(byPhase: Bool) async throws {
+        var seen: [String: Int] = [:]
+        for _ in 0..<20 { seen[try await Self.run(tick: true, byPhase: byPhase, heldRejoin: true), default: 0] += 1 }
+        for (line, n) in seen.sorted(by: { $0.key < $1.key }) { print("probe[tick, settle by \(byPhase ? "phase" : "idleness")]: \(n) x  \(line)") }
+    }
+}
```
