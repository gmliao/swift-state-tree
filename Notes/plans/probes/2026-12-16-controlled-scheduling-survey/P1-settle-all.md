# P1-settle-all: a throwaway spike, never merged

Applied on `2e175ea9cfb29fc627821a224424d93aa193d140`: this file's first diff block. Probe branch `probe/settle-all` @ `5201b2399`, local only.

```diff
diff --git a/Sources/SwiftStateTreeTransport/OutboundWriter.swift b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
index a05a74271..6a4fb6ce3 100644
--- a/Sources/SwiftStateTreeTransport/OutboundWriter.swift
+++ b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
@@ -368,6 +368,9 @@ final class OutboundWriter: @unchecked Sendable {
         counters.lock.withLock { counters.onSyncCycleDrainWaitRegisteredForTesting = hook }
     }
 
+    /// PROBE (settle-all): queued elements not yet handed to the transport.
+    var elementsForProbe: Int { counters.lock.withLock { counters.elements } }
+
     /// Tests only: the sync-cycle drain waits' bookkeeping entries the writer still holds.
     var syncCycleDrainWaitEntriesForTesting: Int {
         counters.lock.withLock { counters.syncCycleDrainWaiters.count }
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index cb95177e3..25f06666b 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -4067,6 +4067,11 @@ package actor TransportAdapter: TransportDelegate {
         for waiter in waiters { waiter.resume() }
     }
 
+    /// PROBE (settle-all, never merged): the owed calls in flight, read without waiting.
+    package var joinAnswerOwedInFlightForProbe: Int { joinAnswerOwedInFlight }
+    /// PROBE: the outbound writer's queued elements, read without waiting.
+    package var outboundElementsForProbe: Int { outboundWriter.elementsForProbe }
+
     /// Tests: returns once no join answer's owed calls are in flight (r18: the hold settled).
     func waitForJoinAnswerOwedIdleForTesting() async {
         if joinAnswerOwedInFlight == 0 { return }
diff --git a/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift b/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift
index b98437372..30c08797f 100644
--- a/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift
@@ -605,6 +605,10 @@ struct ClosedGatePendingFailureTests {
         try #require(await record.waitForArrivals(1), "the earlier action's record is held")
         let a = Task { try await land.okActionThroughKeeper(amount: 10) }
         try #require(await queued.wait(count: 2), "A is queued behind the held turn")
+        // PROBE settle-all: the core can't settle while the record is held by a hand-placed hold.
+        let coreWhileHeld = await settleAll(land.keeper, land.adapter, coreBound: .seconds(3))
+        let executorsOnly = await settleAll(land.keeper, land.adapter, includeCore: false)
+        print("PROBE-SETTLE ClosedGate:576 at sentBefore: with core \(coreWhileHeld); executors only \(executorsOnly)")
         let sentBefore = await land.transport.sends
         await land.keeper.submitLandFailure(LandFailure(
             kind: .responseEncode, detail: "test", position: LandFailurePosition(stage: .actionResponse)))
@@ -623,6 +627,8 @@ struct ClosedGatePendingFailureTests {
         // The earlier action and A applied; B, behind the failure, didn't.
         let round = await land.keeper.currentState().round
         #expect(round == 11, "the earlier action and A applied, B didn't: \(round)")
+        let atEnd = await settleAll(land.keeper, land.adapter)
+        print("PROBE-SETTLE ClosedGate:576 at the end: \(atEnd)")
         #expect(await land.transport.sends == sentBefore, "no frame of the failing pass goes out")
     }
 }
diff --git a/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift b/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
index 60cae3a48..a8925eb3e 100644
--- a/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
@@ -111,9 +111,9 @@ struct JoinFlipBeforeCommitTests {
         bound.open()
         try #require(await withinHangBound { _ = await join.result }, "the join never ended")
         #expect(try await join.value?.playerID == player)
-        // The commit is an owed call that runs after the answer (#1588): read it after the owed
-        // calls end, not after the join's reply.
-        try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
+        // PROBE settle-all: one settle in place of the owed-call wait.
+        let settled = await settleAll(keeper, adapter)
+        print("PROBE-SETTLE JoinFlipBeforeCommit:116 \(settled)")
         #expect(await transport.mappingRecordForTesting(session, for: player).map { $0.holds == 0 && $0.active } == true)
         await transport.send(Data("to-player-after".utf8), to: .player(player))
         await transport.send(Data("marker".utf8), to: .session(session))
diff --git a/Tests/SwiftStateTreeTransportTests/RoutedJoinSupersededTests.swift b/Tests/SwiftStateTreeTransportTests/RoutedJoinSupersededTests.swift
index 2247dd61c..f8b7c5573 100644
--- a/Tests/SwiftStateTreeTransportTests/RoutedJoinSupersededTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/RoutedJoinSupersededTests.swift
@@ -1584,8 +1584,9 @@ extension RoutedJoinSupersededAtFlipTests {
         #expect(events.first == "joinResponse", "\(events)")
         #expect(!events.contains { $0.hasPrefix("error:") }, "a denial after the JoinResponse: \(events)")
         #expect(events.filter { $0.hasPrefix("close:") } == ["close:\(SessionClose.Code.superseded)"], "\(events)")
-        // The hold is settled by the join answer's owed calls, which run after the answer.
-        try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
+        // PROBE settle-all: one settle in place of the owed-call wait.
+        let settled = await settleAll(h.container.keeper, adapter, h.transport)
+        print("PROBE-SETTLE RoutedJoinSuperseded:1588 \(settled)")
         #expect(await h.transport.mappingHoldsTaken == 1)
         #expect(await h.transport.mappingHoldsSettled + h.transport.redundantMappingUndos == 1, "the start's hold wasn't settled once")
     }
diff --git a/Tests/SwiftStateTreeTransportTests/SettleAllProbeTests.swift b/Tests/SwiftStateTreeTransportTests/SettleAllProbeTests.swift
new file mode 100644
index 000000000..5d99f0199
--- /dev/null
+++ b/Tests/SwiftStateTreeTransportTests/SettleAllProbeTests.swift
@@ -0,0 +1,81 @@
+// PROBE (settle-all, controlled scheduling survey 2026-12-16): never merged.
+//
+// One settle for a test: the keeper's turn core (KeeperTestPort.settle, #1154), the join answer's
+// owed calls, the outbound writer, and a WebSocketTransport's send drains. It loops until one pass
+// finds every one of them idle with nothing moved since.
+
+import Foundation
+import Testing
+import SwiftStateTreeTestSupport
+@testable import SwiftStateTree
+@_spi(Diagnostics) @testable import SwiftStateTreeTransport
+
+struct SettleAllResult: CustomStringConvertible {
+    let passes: Int
+    let keeper: KeeperSettleOutcome
+    var description: String { "passes=\(passes) keeper=\(keeper)" }
+}
+
+/// `includeCore`: false settles the executors only (owed calls, writer, drains).
+func settleAll<S: StateNodeProtocol>(
+    _ keeper: LandKeeper<S>, _ adapter: TransportAdapter, _ webSocket: WebSocketTransport? = nil,
+    includeCore: Bool = true, coreBound: Duration = .seconds(5)
+) async -> SettleAllResult {
+    let port = KeeperTestPort(keeper: keeper)
+    for pass in 1...100 {
+        if includeCore {
+            let outcome = await port.settle(within: coreBound)
+            if outcome == .hung { return SettleAllResult(passes: pass, keeper: .hung) }
+        }
+        _ = await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }
+        _ = await withinHangBound { await adapter.waitForOutboundIdleForTesting() }
+        if let webSocket { await webSocket.flushSessionQueues() }
+        // Quiet check: the core settles again at once, and nothing reached the executors since.
+        let again: KeeperSettleOutcome = includeCore ? await port.settle(within: coreBound) : .settled
+        let owed = await adapter.joinAnswerOwedInFlightForProbe
+        let queued = await adapter.outboundElementsForProbe
+        if owed == 0 && queued == 0 && again != .hung { return SettleAllResult(passes: pass, keeper: again) }
+    }
+    return SettleAllResult(passes: 100, keeper: .hung)
+}
+
+@Suite("PROBE: settle-all's risks", .serialized, .timeLimit(.minutes(2)))
+struct SettleAllProbeTests {
+    @Test("a tick land with a periodic tick: does settle-all return?")
+    func tickLand() async throws {
+        let land = try await UntypedPayloadLand.make(makeClosedGateTickLand(), encoding: .messagepack)
+        let clock = ContinuousClock(), start = clock.now
+        let result = await settleAll(land.keeper, land.adapter)
+        print("PROBE-SETTLE tick land: \(result) elapsed=\(clock.now - start)")
+        await land.keeper.forceShutdown()
+    }
+
+    @Test("a tick land with its loops running (20 ms): does settle-all return, and is it quiet after?")
+    func runningTickLand() async throws {
+        let definition = Land("settle-tick-running", using: UntypedPayloadState.self) {
+            Rules {}
+            Lifetime {
+                Tick(every: .milliseconds(20)) { state, _ in state.round += 1 }
+            }
+        }
+        let keeper = LandKeeper(definition: definition, initialState: UntypedPayloadState(), autoStartLoops: true)
+        let adapter = TransportAdapter(keeper: keeper, transport: UntypedPayloadTransport(), landID: "settle-tick-running")
+        await keeper.setTransport(adapter)
+        let clock = ContinuousClock(), start = clock.now
+        let result = await settleAll(keeper, adapter)
+        let roundAtSettle = await keeper.currentState().round
+        try? await Task.sleep(for: .milliseconds(200))
+        let roundLater = await keeper.currentState().round
+        print("PROBE-SETTLE running tick land: \(result) elapsed=\(clock.now - start) roundAtSettle=\(roundAtSettle) round200msLater=\(roundLater)")
+        await keeper.forceShutdown()
+    }
+
+    @Test("a tickless land at rest")
+    func ticklessLand() async throws {
+        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .messagepack)
+        let clock = ContinuousClock(), start = clock.now
+        let result = await settleAll(land.keeper, land.adapter)
+        print("PROBE-SETTLE tickless land: \(result) elapsed=\(clock.now - start)")
+        await land.keeper.forceShutdown()
+    }
+}
```

## The writer delay: on top of the patch above for (b); on main 2e175ea9c alone for the control

```diff
diff --git a/Sources/SwiftStateTreeTransport/OutboundWriter.swift b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
index 6a4fb6ce3..d4e6a05f2 100644
--- a/Sources/SwiftStateTreeTransport/OutboundWriter.swift
+++ b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
@@ -209,6 +209,7 @@ final class OutboundWriter: @unchecked Sendable {
                 if Task.isCancelled { break }
                 let start = ContinuousClock.now
                 if !element.frames.isEmpty {
+                    try? await Task.sleep(for: .milliseconds(100)) // PROBE writer delay
                     await transport.sendSessionFrames(element.frames)
                 }
                 for closing in element.closingSessions {
```

## The owed delay: on top of the patch above for (b); on main 2e175ea9c alone for the control

```diff
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index 25f06666b..41a7bb2f9 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -3995,6 +3995,7 @@ package actor TransportAdapter: TransportDelegate {
         let keeper = keeper, transport = transport, holds = holds
         joinAnswerOwedInFlight += 1
         Task {
+            try? await Task.sleep(for: .milliseconds(100)) // OWED-DELAY PROBE
             if let generation = plan.leaveGeneration { await self.leaveForJoinAnswer(keeper, plan, generation) }
             if clearAfterLeave { await self.sendJoinAnswerLeaveCompleted(plan) }
             if let (continuation, result) = answerAfterLeave { continuation.resume(with: result) }
@@ -4004,6 +4005,7 @@ package actor TransportAdapter: TransportDelegate {
                         await webSocketTransport.unregisterSession(plan.sessionID, for: plan.playerID, owner: owner)
                     } else {
                         await holds.at(.registrationBound)
+                        try? await Task.sleep(for: .milliseconds(100)) // OWED-DELAY PROBE
                         _ = await webSocketTransport.commitMapping(plan.sessionID, for: plan.playerID, owner: owner)
                     }
                 }
@@ -4016,6 +4018,7 @@ package actor TransportAdapter: TransportDelegate {
                 }
                 if followUp.requestSync {
                     await holds.at(.joinSyncRequested)
+                    try? await Task.sleep(for: .milliseconds(100)) // OWED-DELAY PROBE
                     await keeper.requestJoinSyncTurn()
                 }
             } else if let owner = plan.mappingOwner, let webSocketTransport = transport as? WebSocketTransport {
```
