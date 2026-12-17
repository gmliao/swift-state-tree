# P3 — disconnect under (C): a rejoin during a held keeper leave, three arms

A throwaway test, plus a probe-only prototype of two (C) shapes, run on main at the header's commit (`swift test --filter B31CPcProbeTests`, 2 runs). Setup:
- one player joined on s1;
- the keeper's `.leave` hold is closed, and s1 disconnects;
- while the leave is held, the player rejoins, either from another session s2, or as s1 again with connection generation 2 (a same-ID reconnect);
- then the hold is released.

The test records:
- whether the rejoin finished while the leave was held;
- the land's handler log (`OnJoin`/`OnLeave` with the session);
- the join's outcome, the final membership, the keeper's players, and whether the lanes are free;

each with and without `UnverifiedTakeover`.

The arms (a probe-only switch, `ProbeDisconnect.arm`):
- **0, main:** `keeperLeave` commits, awaits the keeper's leave holding both lanes, then clears.
- **1, (C) with the lanes released at the flow's exit:** the leave runs in a task launched by the worker; its completion clears; the flow exits at once.
- **2, (C) with the lanes held as model state:** as arm 1, but `detach`'s apply moves the session and land lanes' ownership to a sentinel owner. The leave task's completion clears, then releases the sentinel's lanes through an adapter query that runs `drainLanes`.

Answer:
- A rejoin from ANOTHER session is the same in all arms: a join start takes only its own session's lane.
- A same-ID reconnect waits for the leave on main and in arm 2, so it logs `OnLeave(s1)` and then `OnJoin(s1)`, and the player stays.
- In arm 1 the reconnect reaches the keeper while the old entry stands, and is refused `alreadyJoined`, with or without takeover: the player is gone.

The test:

```swift
// PROBE ONLY (B3-1c P-c; never pushed): one player, disconnect s1 with the keeper's leave
// held, join s2 meanwhile. Records the land's handler order and the keeper's join decision.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTurns

@StateNodeBuilder
struct PcState: StateNodeProtocol {
    @Sync(.broadcast)
    var log: [String] = []
}

private actor PcTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
}

@Suite("PROBE b31c P-c", .serialized, .timeLimit(.minutes(3)))
struct B31CPcProbeTests {
    @Test("P-c: disconnect s1 (keeper leave held), rejoin the same player", arguments: [0, 1, 2], [false, true])
    func rejoinDuringHeldLeave(_ arm: Int, _ takeover: Bool) async throws {
        for sameID in [false, true] { try await run(arm, takeover, sameID) }
    }

    func run(_ arm: Int, _ takeover: Bool, _ sameID: Bool) async throws {
        ProbeDisconnect.arm = arm
        defer { ProbeDisconnect.arm = 0 }
        let definition = Land("pc", using: PcState.self) {
            AccessControl { UnverifiedTakeover(takeover) }
            Rules {
                OnJoin { state, ctx in state.log.append("OnJoin(\(ctx.sessionID.rawValue))") }
                OnLeave { state, ctx in state.log.append("OnLeave(\(ctx.sessionID.rawValue))") }
            }
        }
        let transport = PcTransport()
        let keeper = LandKeeper(definition: definition, initialState: PcState(), autoStartLoops: false)  // keeper-entry: allow probe
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "pc")  // keeper-entry: allow probe
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter))
        let p = PlayerID("p"), s1 = SessionID("s1"), s2 = SessionID("s2"), c1 = ClientID("c1"), c2 = ClientID("c2")
        func join(_ s: SessionID, _ c: ClientID, generation: UInt64? = nil) async throws -> TransportAdapter.JoinResult? {
            await adapter.onConnect(sessionID: s, clientID: c)
            return try await adapter.performJoin( // keeper-entry: allow probe
                playerSession: PlayerSession(playerID: p.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c, sessionID: s, authInfo: nil, connectionGeneration: generation,
                joinResponse: testJoinResponseBuilder(landID: "pc"))
        }
        _ = try #require(try await join(s1, c1))

        let leaveHeld = TestGate()
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leaveHeld.arrive() }.hook)
        let disconnect = Task { await adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await leaveHeld.waitForArrivals(1), "the keeper's leave never reached its hold")

        let joined = TestGate()
        joined.open()
        let second = Task { () -> String in
            let outcome: String
            do { outcome = String(describing: try await (sameID ? join(s1, c2, generation: 2) : join(s2, c2)).map { $0.sessionID.rawValue }) }
            catch { outcome = "threw \(error)" }
            await joined.arrive()
            return outcome
        }
        let joinFinishedWhileLeaveHeld = await joined.waitForArrivals(1, within: .seconds(5))
        let logWhileHeld = await keeper.currentState().log
        leaveHeld.open()
        await disconnect.value
        let joinOutcome = await second.value
        let settled = await fixture.settle()
        let log = await keeper.currentState().log
        let members = await adapter.membershipSessionIDs(for: p)
        let lanesFree = await adapter.membershipLanesForTesting().allFree
        let players = await keeper.playerCount()
        print("PROBE-PC arm=\(arm) sameID=\(sameID) takeover=\(takeover) lanesFree=\(lanesFree) joinFinishedWhileLeaveHeld=\(joinFinishedWhileLeaveHeld) logWhileHeld=\(logWhileHeld) join=\(joinOutcome) settled=\(settled.isSettled) log=\(log) members=\(members) players=\(players)")
    }
}
```

The prototype (the diff of `Sources` against the header commit):

```diff
diff --git a/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift b/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift
index 4ffb71f9c..8187eb2bd 100644
--- a/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift
+++ b/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift
@@ -109,7 +109,7 @@ extension AdapterMachine {
         case .lagTick(_, let ended):
             return .tick(lagTick(at: turn.now, ended: ended))
         case .waiterCountForTesting, .lagTimerAfterPass, .freezeAdmit, .freezeResume, .freezeIsCurrent, .freezeDeferSync, .takeJoinAnswer,
-             .inboundQueueEnd, .inboundQueueEndAll, .takeMailbox, .actionsEnd:
+             .inboundQueueEnd, .inboundQueueEndAll, .takeMailbox, .actionsEnd, .probeReleaseLeaving:
             preconditionFailure("answerLag: \(query) is answered by answer(_:_:)")
         }
     }
diff --git a/Sources/SwiftStateTreeTransport/AdapterMachine.swift b/Sources/SwiftStateTreeTransport/AdapterMachine.swift
index d8bd66833..91aeda057 100644
--- a/Sources/SwiftStateTreeTransport/AdapterMachine.swift
+++ b/Sources/SwiftStateTreeTransport/AdapterMachine.swift
@@ -196,6 +196,8 @@ package struct AdapterMachine: FlowHost {
         case freezeDeferSync
         /// Tests: how many callers wait on `key` (`Turn.waiterCount(on:)`).
         case waiterCountForTesting(BarrierKey)
+        /// PROBE (B3-1c P-c arm 3): the leave's completion releases the lanes a disconnect left held.
+        case probeReleaseLeaving(SessionID, UInt64)
         /// A join answer's decision takes its answer (#546 B3-3d 1c-2c, §R5.4, §R6.11): removed
         /// from the table in this query's step, `.joinAnswer(nil)` when it isn't there.
         case takeJoinAnswer(JoinAttemptIdentity)
@@ -566,6 +568,11 @@ package struct AdapterMachine: FlowHost {
     package mutating func answer(_ query: Query, _ turn: inout Turn<AdapterMachine>) -> Answer {
         checkLanesDrained()
         switch query {
+        case .probeReleaseLeaving(let session, let sentinel):
+            if sessionLanes[session]?.owner == sentinel { sessionLanes[session]?.owner = nil; freedSessionLanes.append(session) }
+            if landLane.owner == sentinel { landLane.owner = nil; landLaneFreed = true }
+            drainLanes(&turn)
+            return .done
         case .waiterCountForTesting(let key):
             return .count(turn.waiterCount(on: key))
         case .takeJoinAnswer(let identity):
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift b/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
index b31a16872..f5b86972e 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
@@ -32,6 +32,9 @@ package struct AdapterAccess {
 
     fileprivate init(_ adapter: TransportAdapter) { self.adapter = adapter }
 
+    /// PROBE (B3-1c P-c): the adapter itself, for the prototype arms.
+    package var probeAdapter: TransportAdapter { adapter }
+
     /// The keeper's sync ticket for this adapter (`AdapterKeeperPort.syncTurnTicket(attachment:)`).
     package func syncTurnTicket() -> SyncTurnTicket? {
         adapter.assumeIsolated { $0.keeperSyncTurnTicket() }
@@ -257,9 +260,27 @@ extension AdapterFlowBehavior {
                 return await worker.interimAct { access in
                     access.disconnectDetach(sessionID: item.session, clientID: clientID, generation: item.generation)
                 } ?? none
-            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, plan, _ in plan }
+            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { model, plan, _ in
+                // PROBE arm 2: the disconnect's lanes stay held, as model state, past the flow's exit.
+                if ProbeDisconnect.arm == 2, plan.playerID != nil {
+                    let sentinel = ProbeDisconnect.sentinel(for: plan.sessionID)
+                    if model.sessionLanes[plan.sessionID] != nil { model.sessionLanes[plan.sessionID]?.owner = sentinel }
+                    model.landLane.owner = sentinel
+                }
+                return plan
+            }
             .prepare("keeperLeave", resolving: Bool.self, yields: Bool.self, commits: .cancelContract) { _, plan in plan } run: { plan, worker in
                 guard plan.playerID != nil else { return false }
+                if ProbeDisconnect.arm != 0 {
+                    // PROBE arms 1 and 2: the leave is a one-shot command; its completion is its own work.
+                    guard let adapter = await worker.interimAct({ access in access.probeAdapter }) else { return false }
+                    let arm = ProbeDisconnect.arm
+                    Task {
+                        let failure = await TransportAdapter.keeperLeave(plan, keeper: keeper)
+                        await adapter.probeLeaveCompleted(plan, failure: failure, releasing: arm == 2)
+                    }
+                    return true
+                }
                 let failure = await TransportAdapter.keeperLeave(plan, keeper: keeper)
                 return await worker.interimAct { access in access.disconnectClear(plan, leaveFailure: failure) } != nil
             } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, cleared, _ in cleared }
@@ -460,3 +481,21 @@ extension TransportAdapter: FlowFenceHost {
     #endif
 
 }
+
+/// PROBE ONLY (B3-1c P-c; never pushed): which disconnect shape runs. 0: main; 1: (C), the
+/// lanes released at the flow's exit; 2: (C), the lanes held as model state until the leave's
+/// completion releases them.
+package enum ProbeDisconnect {
+    nonisolated(unsafe) package static var arm = 0
+    static func sentinel(for session: SessionID) -> UInt64 { UInt64.max - UInt64(truncatingIfNeeded: session.rawValue.hashValue & 0xFFFF) }
+}
+
+extension TransportAdapter {
+    /// PROBE: the leave's completion, as its own work: the clear, then (arm 2) the lanes' release.
+    func probeLeaveCompleted(_ plan: LeavePlan, failure: (any Error)?, releasing: Bool) {
+        disconnectClear(plan, leaveFailure: failure)
+        if releasing {
+            _ = query(.probeReleaseLeaving(plan.sessionID, ProbeDisconnect.sentinel(for: plan.sessionID)))
+        }
+    }
+}
```
