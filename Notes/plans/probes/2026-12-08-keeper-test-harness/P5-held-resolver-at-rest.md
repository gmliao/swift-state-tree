# P5: a resolver held by the harness is at rest; one settle wait in one segment

Throwaway, not for merge. It ran on main plus pull request #1142's commit (the turn core's count of untracked effects in flight), plus the probe-only patch below, which was reverted right after the run and never committed to a branch. Test code: the third version of `Tests/SwiftStateTreeTests/HarnessProbe.swift`, and a suite appended to `Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift`.

The settle is one test wait on the keeper's core, checked at the end of a step: the begun joins were taken at intake, no input drain is scheduled, and the untracked effects in flight minus the resolver runs parked on a harness hold is 0. A run tells the core it is parked in a step of its own, so the wait is re-checked there. A release lowers that count in a step before the hold opens.

Two scripts, 300 runs each per batch, on a tickless and a tick land:
- **Held.** p1 joins; the harness holds OnLeave resolver runs; p1 rejoins on a second session, which kicks the first. The harness reads the state (which settles first), the player count and the store's reads, and the ticks stepped since the hold. Then it releases, awaits the rejoin's reply and the second load.
- **Running, unheld (the control).** The same rejoin with no harness hold; the save waits on the test's own gate, so for the harness it is running. A settle is started, five reads of the keeper's core follow (each is a segment, and the wait is checked at each segment's end), and the test records whether the settle had returned.

Limit found while writing it: this wait lives in the keeper's barrier and is checked at the end of the keeper's steps. A worker that returns no input runs no step, so it would not be re-checked there. This script has no such worker. The design's entry is therefore a wait of the turn core, as #1142's quiescence check is.

## The probe-only patch (on #1142's head)

```diff
diff --git a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
index d9aec0e5..92375ec7 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
@@ -91,6 +91,11 @@ enum KeeperTestWait: Hashable, Sendable {
     /// Once `KeeperWaitCount`'s count is at least `atLeast`; `.initialization` also when the
     /// initialization has ended (Review r1 on #1074).
     case waitCount(KeeperWaitCount, atLeast: Int)
+    /// PROBE #1136: the begun joins arrived, no drain is scheduled, and every untracked effect
+    /// in flight is parked on a harness hold.
+    case settled(joinsBegun: Int)
+    /// PROBE #1136: adds to the count of resolver runs parked on a harness hold; never waits.
+    case noteHeld(Int)
 
     var kind: KeeperTestWaitKind {
         switch self {
@@ -98,6 +103,7 @@ enum KeeperTestWait: Hashable, Sendable {
         case .inputDrainIdle: .inputDrainIdle
         case .requestedSyncWork: .requestedSyncWork
         case .waitCount: .waitCount
+        case .settled, .noteHeld: .settled
         }
     }
 }
@@ -105,7 +111,7 @@ enum KeeperTestWait: Hashable, Sendable {
 /// A `KeeperTestWait`'s case, without its bound: what `answerTestWaits` releases at each of its
 /// call sites, and the per-kind witness's key.
 enum KeeperTestWaitKind: Hashable, Sendable {
-    case inFlightWorkIdle, inputDrainIdle, requestedSyncWork, waitCount
+    case inFlightWorkIdle, inputDrainIdle, requestedSyncWork, waitCount, settled
 }
 
 /// The waiter counts a test can wait for (`.awaitWaitCount`), each the core's twin of a keeper
@@ -837,6 +843,7 @@ extension KeeperModel: TurnMachine {
             clientEventStep(behavior, store, &turn, event, who, caller: caller)
         case let .join(call):
             let caller = turn.input
+            joinsTakenForTesting += 1
             joinDrive(behavior, store, &turn, call: call, caller: caller, decided: nil) { m, side, outputs in
                 // Cancelled while queued or during the initialization's wait: void (MF2).
                 if call.callerCancelled { throw CancellationError() }
@@ -1190,6 +1197,7 @@ extension KeeperModel: TurnMachine {
     /// (`answerTestWaits`), or withdrawn when cancelled.
     mutating func awaitTest(_ wait: KeeperTestWait, _ behavior: KeeperBehavior<State>, _ turn: inout Turn<KeeperModel<State>>) {
         guard let caller = turn.input else { return }
+        if case let .noteHeld(delta) = wait { heldRunsForTesting += delta }
         if testWaitHolds(wait, behavior, &turn) || !turn.isLive(.land) {
             turn.reply(to: caller, .success(.done))
             return
@@ -1204,6 +1212,7 @@ extension KeeperModel: TurnMachine {
                 case .waitCount: hooks.waitCountWaitParked?()
                 case .inFlightWorkIdle: hooks.inFlightWorkWaitParked?()
                 case .inputDrainIdle: hooks.inputDrainIdleWaitParked?()
+                case .settled: break
                 }
             }
         case .refused(_, .cancelled):
@@ -1223,6 +1232,9 @@ extension KeeperModel: TurnMachine {
         case .inFlightWorkIdle: debugInFlightWork == 0
         case .inputDrainIdle: !inputDrainScheduled
         case let .requestedSyncWork(atMost): requestedSyncWork <= atMost
+        case let .settled(joinsBegun):
+            joinsTakenForTesting >= joinsBegun && !inputDrainScheduled && turn.untrackedEffectsInFlight - heldRunsForTesting == 0
+        case .noteHeld: true
         case let .waitCount(kind, atLeast):
             waitCountReached(kind, atLeast: atLeast, arrivals: withTestHooks(behavior) { ($0.initializationArrivals, $0.freezeArrivals) }, &turn)
         }
@@ -1244,12 +1256,15 @@ extension KeeperModel: TurnMachine {
             let initialization = (arrivals.0, didInitialize), freezes = arrivals.1
             if kind == .waitCount, leaveEndWaiters == nil { leaveEndWaiters = leaveEndWaiterCounts(&turn) }
             let counts = leaveEndWaiters ?? [:]
+            let joinsTaken = joinsTakenForTesting, unheld = turn.untrackedEffectsInFlight - heldRunsForTesting
             let released = turn.release { key in
                 guard case let .test(wait) = key, wait.kind == kind else { return false }
                 switch wait {
                 case .inFlightWorkIdle: return inFlight == 0
                 case .inputDrainIdle: return !drainScheduled
                 case let .requestedSyncWork(atMost): return work <= atMost
+                case let .settled(joinsBegun): return joinsTaken >= joinsBegun && !drainScheduled && unheld == 0
+                case .noteHeld: return true
                 case let .waitCount(count, atLeast):
                     return Self.waitCountReached(count, atLeast: atLeast, initialization: initialization, freezes: freezes, leaveEndWaiters: counts)
                 }
@@ -1298,7 +1313,7 @@ extension KeeperModel: TurnMachine {
         if turn.waiterCount(on: .freeze) > 0 { answerCoreFreezeWaits(&turn, landEnd: store.debugDrainLandEnd) }
         if actionJobWaitsParked > 0 { answerActionJobWaits(&turn) }
         // Test-only, in the order they were answered before (#953 S-e).
-        answerTestWaits(behavior, &turn, kinds: [.waitCount, .inFlightWorkIdle, .inputDrainIdle])
+        answerTestWaits(behavior, &turn, kinds: [.waitCount, .inFlightWorkIdle, .inputDrainIdle, .settled])
         // The attached gate's copy agrees with the port (plan §14.2): a writer that bypassed
         // `attachedTransport` would leave a refusal during a step closing the wrong gate.
         assert(store.withSide { $0.attachedGateMatches }, "KeeperModel: the attached gate's copy differs from the attached transport")
@@ -1526,6 +1541,7 @@ extension KeeperModel: TurnMachine {
         done += jobWaiters
         done += endedTestWaits(.inFlightWorkIdle, behavior, &turn)
         done += endedTestWaits(.inputDrainIdle, behavior, &turn)
+        done += endedTestWaits(.settled, behavior, &turn)
         // An ended core takes no record and ends no drain: its ticks' callers return.
         done += releasePlainWaits(&turn, where: { if case .tick = $0 { true } else { false } })
         // `endAll` closes every follow-up: no requested sync work is left to wait for. Its
@@ -3061,6 +3077,7 @@ extension KeeperModel {
                 m.endJoinArrival(decided.arrival, of: decided.playerID)
             }
         }
+        joinsFinishedForTesting += 1
         if let caller { turn.reply(to: caller, .success(.join(result))) }
     }
 
diff --git a/Sources/SwiftStateTree/Runtime/KeeperModel.swift b/Sources/SwiftStateTree/Runtime/KeeperModel.swift
index a6025a13..6f1aa09d 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperModel.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperModel.swift
@@ -210,6 +210,10 @@ struct KeeperModel<State: StateNodeProtocol> {
     var debugFrozen: Bool = false
     /// Tick bodies and tickless input processing currently running.
     var debugInFlightWork: Int = 0
+    /// PROBE #1136: join inputs stepped, joins finished, resolver runs parked on a harness hold.
+    var joinsTakenForTesting: Int = 0
+    var joinsFinishedForTesting: Int = 0
+    var heldRunsForTesting: Int = 0
     var debugNextWaiterID: UInt64 = 0
     /// Generation of the freeze in effect, if any.
     var debugActiveGeneration: UInt64?
diff --git a/Sources/SwiftStateTree/Runtime/KeeperOwner.swift b/Sources/SwiftStateTree/Runtime/KeeperOwner.swift
index 99246c1a..f7eeefe4 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperOwner.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperOwner.swift
@@ -413,6 +413,17 @@ extension LiveLandTurns {
         _ = try? await callNoted(.awaitTest(.inputDrainIdle), cancellation: .cancelsCall)
     }
 
+    /// PROBE #1136: one wait, answered in one segment, once the land is settled.
+    func settleForTesting(joinsBegun: Int) async {
+        bindOwned()
+        _ = try? await callNoted(.awaitTest(.settled(joinsBegun: joinsBegun)), cancellation: .cancelsCall)
+    }
+
+    /// PROBE #1136: a resolver run parked on (or released from) a harness hold.
+    func noteHeldForTesting(_ delta: Int) async {
+        _ = try? await callNoted(.awaitTest(.noteHeld(delta)), cancellation: .ignoresCancel)
+    }
+
     /// `LandKeeper.leaveEndWaiterCountForTesting(_:)`: the joins parked on `player`'s leave in
     /// the core's barrier; 0 on an ended core (Review r2 on #1074).
     func leaveEndWaiterCountForTesting(_ player: PlayerID) async -> Int {
diff --git a/Sources/SwiftStateTree/Runtime/LandKeeper.swift b/Sources/SwiftStateTree/Runtime/LandKeeper.swift
index bd702df5..f0a04155 100644
--- a/Sources/SwiftStateTree/Runtime/LandKeeper.swift
+++ b/Sources/SwiftStateTree/Runtime/LandKeeper.swift
@@ -77,6 +77,8 @@ enum LandKeeperHoldPoint: Hashable, Sendable {
     case inputDrain
     /// A tickless server input's task, before it waits for (or runs) the turn applying it.
     case serverInputKick
+    /// PROBE #1136: a resolver run of the named kind, before it starts.
+    case resolverRun(String)
     /// After an input turn's record is enqueued (in the turn's synchronous segment), or, on a
     /// re-evaluation tick, after its inputs are applied: their callers wait only for the record.
     case turnRecord
@@ -1934,6 +1936,11 @@ public actor LandKeeper<State: StateNodeProtocol>: LandKeeperProtocol {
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
diff --git a/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift b/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
index 535f8e5d..69a31d74 100644
--- a/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
+++ b/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
@@ -494,8 +494,10 @@ actor LiveLandTurns<State: StateNodeProtocol>: TurnActor {
         case let .join(request, stage, caller):
             switch request {
             case let .runCanJoinResolvers(resolverContext, landContext):
+                await keeperHolds.holds.at(.resolverRun("canJoin"))
                 result = .joinStepped(stage, caller: caller, await Self.resolve(handlers.canJoinResolverExecutors, resolverContext, landContext, .canJoin, counter))
             case let .runOnJoinResolvers(_, _, resolverContext, landContext):
+                await keeperHolds.holds.at(.resolverRun("onJoin"))
                 result = .joinStepped(stage, caller: caller, await Self.resolve(handlers.onJoinResolverExecutors, resolverContext, landContext, .onJoin, counter))
             default:
                 assertionFailure("LiveLandTurns: a join effect that isn't a resolver run: \(request)")
@@ -506,6 +508,7 @@ actor LiveLandTurns<State: StateNodeProtocol>: TurnActor {
                 assertionFailure("LiveLandTurns: a leave effect that isn't a resolver run: \(request)")
                 return nil
             }
+            await keeperHolds.holds.at(.resolverRun("onLeave"))
             result = .leaveStepped(capture, continuation, await Self.resolve(handlers.onLeaveResolverExecutors, resolverContext, landContext, .onLeave, counter))
         case let .syncFollowUp(id, kind, port):
             // The follow-up's wake (K2-2 commit 3c), as the keeper's staged Task: at once, after
diff --git a/Sources/SwiftStateTurns/Turn.swift b/Sources/SwiftStateTurns/Turn.swift
index 6f699d91..07d3cb71 100644
--- a/Sources/SwiftStateTurns/Turn.swift
+++ b/Sources/SwiftStateTurns/Turn.swift
@@ -182,6 +182,9 @@ public struct Turn<M: TurnMachine>: ~Copyable {
         core.rt.closeRequest(request, .cancelled)
     }
 
+    /// PROBE #1136: untracked effects in flight, read inside a step.
+    package var untrackedEffectsInFlight: Int { core.rt.untrackedEffects }
+
     /// Untracked work. Its result comes back as a control input.
     @inlinable public mutating func run(_ effect: M.Effect) {
         core.rt.effects.append(PendingEffect(effect: effect, request: nil, deadline: nil))
```

## HarnessProbe.swift, third version

```swift
// Probe prototype for #1136 (not for merge), third version: one settle wait in one segment, and
// resolver holds that count as rest.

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
}

final class KeeperTestHarness<State: StateNodeProtocol>: @unchecked Sendable {
    let keeper: LandKeeper<State>
    let hasTicks: Bool
    private let lock = NSLock()
    private var begunJoins = 0
    private var heldKinds: [String: TestGate] = [:]
    private var parked: [String: Int] = [:]
    private(set) var ticksStepped: [String: Int] = [:]
    private(set) var totalTicks = 0

    init(_ definition: LandDefinition<State>, initialState: State, landID: String) async {
        keeper = LandKeeper<State>(definition: definition, initialState: initialState, autoStartLoops: false, landID: landID)
        hasTicks = definition.lifetimeHandlers.tickHandler != nil
        let core = keeper.liveTurns!
        await keeper.installHolds { [weak self] point in
            guard case let .resolverRun(kind) = point, let self else { return }
            guard let gate = self.lock.withLock({ self.heldKinds[kind] }) else { return }
            // Parked: told to the core in a step, so the settle wait is re-checked there.
            // Counted on the harness's side first: a release that comes in between lowers the
            // core's count by this run too, and the two notes cancel.
            self.lock.withLock { self.parked[kind, default: 0] += 1 }
            await core.noteHeldForTesting(1)
            await gate.arrive()
        }
    }

    var state: State { get async { await settle(); return await keeper.currentState() } }

    /// Holds the resolver runs of `kind` ("onLeave", "onJoin", "canJoin") from now on.
    func hold(_ kind: String) { lock.withLock { heldKinds[kind] = TestGate() } }

    /// Lets the held runs of `kind` go. The count is lowered in a core step before the gate opens,
    /// so no settle sees a released run as parked.
    func release(_ kind: String) async {
        let (gate, count) = lock.withLock { () -> (TestGate?, Int) in
            let gate = heldKinds.removeValue(forKey: kind)
            return (gate, parked.removeValue(forKey: kind) ?? 0)
        }
        if count > 0 { await keeper.liveTurns!.noteHeldForTesting(-count) }
        gate?.open()
    }

    func beginJoin(_ player: String, client: String) -> HarnessCall<JoinDecision> {
        lock.withLock { begunJoins += 1 }
        let done = EventLog()
        let keeper = keeper
        let task = Task {
            defer { done.append("ended") }
            return try await keeper.join(
                session: PlayerSession(playerID: player), clientID: ClientID(client),
                sessionID: SessionID(client), services: LandServices()
            )
        }
        return HarnessCall(label: "join(\(player) as \(client))", task: task, done: done)
    }

    /// One wait, answered in one segment of the core: the begun joins arrived, no drain is
    /// scheduled, and every untracked effect in flight is parked on a harness hold.
    func settle() async {
        await keeper.liveTurns!.settleForTesting(joinsBegun: lock.withLock { begunJoins })
    }

    func reply<Reply: Sendable>(of call: HarnessCall<Reply>, within bound: StepBound) async throws -> Reply {
        var stepped = 0
        while true {
            await settle()
            let counts = await keeper.joinCountsForTesting()
            if counts.finished >= lock.withLock({ begunJoins }) {
                _ = await call.done.waitFor { !$0.isEmpty }
                lock.withLock { ticksStepped[call.label] = stepped }
                return try await call.task.value
            }
            guard hasTicks else {
                throw HarnessFailure(description: "awaited \(call.label)'s reply; the tickless land is settled and nothing can run")
            }
            guard stepped < bound.ticks else {
                throw HarnessFailure(description: "awaited \(call.label)'s reply; unanswered after \(stepped) tick(s)")
            }
            await keeper.stepTickOnce()
            stepped += 1
            lock.withLock { totalTicks += 1 }
        }
    }

    func join(_ player: String, client: String, within bound: StepBound = .ticks(4)) async throws -> JoinDecision {
        try await reply(of: beginJoin(player, client: client), within: bound)
    }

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
            lock.withLock { totalTicks += 1 }
        }
    }
}
```

## The change to TakeoverHandoffTests.swift

```diff
diff --git a/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift b/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
index 37b96e5d..75b84a2b 100644
--- a/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
+++ b/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
@@ -30,7 +30,8 @@ struct HandoffValue: ResolverOutput {
 /// resolver reads, logs what it read, then arrives at `loads` (open: it only counts the reads).
 /// Keyed by the land's ID, so each test has its own.
 private final class HandoffStore: @unchecked Sendable {
-    let gate = TestGate()
+    private var currentGate = TestGate()
+    var gate: TestGate { get { lock.withLock { currentGate } } set { lock.withLock { currentGate = newValue } } }
     let loads: TestGate = {
         let gate = TestGate()
         gate.open()
@@ -57,6 +58,8 @@ private enum HandoffStores {
     private static let lock = NSLock()
     nonisolated(unsafe) private static var stores: [String: HandoffStore] = [:]
 
+    static func replaceGate(for landID: String, with gate: TestGate) { store(for: landID).gate = gate }
+
     static func store(for landID: String) -> HandoffStore {
         lock.withLock {
             if let store = stores[landID] { return store }
@@ -163,3 +166,64 @@ struct TakeoverHandoffTests {
         #expect(await keeper.currentState().loaded == ["p1:a=none", "p1:b=saved-by-a"])
     }
 }
+
+// PROBE #1136 (not for merge): P5, a held resolver is at rest; an unheld running one is not.
+@Suite("PROBE harness holds", .timeLimit(.minutes(5)), .resolverDeadlinesOff, .serialized)
+struct HarnessProbeTests {
+    /// The handoff with the old session's save held by the harness (the test's own gate is open).
+    static func heldRun(tick: Bool) async throws -> String {
+        let landID = "harness-probe:\(UUID().uuidString)"
+        let land = await KeeperTestHarness(makeHandoffDefinition(tick: tick), initialState: HandoffState(), landID: landID)
+        let store = HandoffStores.store(for: landID)
+        store.gate.open()
+        _ = try await land.join("p1", client: "a")
+        try await land.advanceUntil("load a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
+        let before = land.totalTicks
+        land.hold("onLeave")
+        let rejoin = land.beginJoin("p1", client: "b")
+        // Settles with the save parked on the hold: the state is read, and nothing was stepped.
+        let loaded = await land.state.loaded
+        let players = await land.keeper.playerCount()
+        let saved = store.reads
+        let stepped = land.totalTicks - before
+        let ended = !rejoin.done.events.isEmpty
+        await land.release("onLeave")
+        _ = try await land.reply(of: rejoin, within: .ticks(4))
+        try await land.advanceUntil("load b", within: .ticks(2)) { $0.loaded.count == 2 }
+        let final = await land.state.loaded
+        let t = land.ticksStepped
+        return "under the hold: loaded \(loaded.count), players \(players), reads \(saved.count), ticks \(stepped), rejoin ended \(ended); after: join b \(t["join(p1 as b)"]!), load b \(t["load b"]!), final \(final == ["p1:a=none", "p1:b=saved-by-a"])"
+    }
+
+    /// The control: the save runs, unheld, and waits on the test's own gate. The settle must not
+    /// return while it does. Decided by core segments, not by time: each read below is a segment
+    /// of the core, and a settle wait is checked at every segment's end.
+    static func runningRun(tick: Bool) async throws -> String {
+        let landID = "harness-probe:\(UUID().uuidString)"
+        let land = await KeeperTestHarness(makeHandoffDefinition(tick: tick), initialState: HandoffState(), landID: landID)
+        let store = HandoffStores.store(for: landID)
+        store.gate.open()
+        _ = try await land.join("p1", client: "a")
+        try await land.advanceUntil("load a", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
+        let closed = TestGate()
+        HandoffStores.replaceGate(for: landID, with: closed)
+        let rejoin = land.beginJoin("p1", client: "b")
+        #expect(await closed.waitForArrivals(1))
+        let settled = EventLog()
+        let waiter = Task { await land.settle(); settled.append("settled") }
+        for _ in 0..<5 { _ = await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) }
+        let early = !settled.events.isEmpty
+        closed.open()
+        await waiter.value
+        _ = try await land.reply(of: rejoin, within: .ticks(4))
+        return "settle returned while the unheld save ran: \(early)"
+    }
+
+    @Test("P5", arguments: [false, true])
+    func holds(tick: Bool) async throws {
+        var seen: [String: Int] = [:]
+        for _ in 0..<300 { seen[try await Self.heldRun(tick: tick), default: 0] += 1 }
+        for _ in 0..<300 { seen[try await Self.runningRun(tick: tick), default: 0] += 1 }
+        for (line, n) in seen.sorted(by: { $0.key < $1.key }) { print("probe[\(tick ? "tick" : "tickless")]: \(n) x  \(line)") }
+    }
+}
```
