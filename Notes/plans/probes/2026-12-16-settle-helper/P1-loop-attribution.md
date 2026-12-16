# P1-loop-attribution: throwaway spikes, never merged

All on `2e175ea9cfb29fc627821a224424d93aa193d140` plus the 100 ms writer delay (the first diff). Probe branches local only: `probe/control-writer-delay` @ 97e3372fd, `probe/settle-all-writer-delay` @ 54cc34d62, `probe/joinflip-loop-diag` @ 57cb569ff, `probe/joinflip-loop-fix` @ effdf9d79.

Command, per build: `FILTER=JoinFlipBeforeCommitTests WAVES=<10|20> WIDTH=1 BURN=0 bash q1610.sh origin/probe/<branch> <tag>` (a debug build in `keeper-step-gate:4ed5e0210b244aab174450e`, then the Transport test runner run directly, one run at a time, no load).

## The writer delay on main

```diff
diff --git a/Sources/SwiftStateTreeTransport/OutboundWriter.swift b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
index a05a74271..484973642 100644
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

## The settle (#1626's P1) on top

```diff
diff --git a/Sources/SwiftStateTreeTransport/OutboundWriter.swift b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
index 484973642..d4e6a05f2 100644
--- a/Sources/SwiftStateTreeTransport/OutboundWriter.swift
+++ b/Sources/SwiftStateTreeTransport/OutboundWriter.swift
@@ -369,6 +369,9 @@ final class OutboundWriter: @unchecked Sendable {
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

## Diagnosis, the loop's iterations counted

```diff
diff --git a/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift b/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
index 60cae3a48..a0bb575cd 100644
--- a/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
@@ -83,11 +83,14 @@ struct JoinFlipBeforeCommitTests {
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
         }
         // The commit tick: stepped until the keeper replied to the join.
+        var probeIterations1 = 0
         for _ in 0 ..< 8 where !replied.isOpen {
+            probeIterations1 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if replied.isOpen { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
         }
+        print("PROBE-LOOP row1 iterations=\(probeIterations1) done=\(replied.isOpen)")
         try #require(await bound.waitForArrivals(1, within: testHangBound), "the join's end never reached its commit")
 
         // Before the commit.
@@ -163,11 +166,14 @@ extension JoinFlipBeforeCommitTests {
                 playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID), joinAttempt: 1)
         }
+        var probeIterations2 = 0
         for _ in 0 ..< 8 where !replied.isOpen {
+            probeIterations2 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if replied.isOpen { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
         }
+        print("PROBE-LOOP row2 iterations=\(probeIterations2) done=\(replied.isOpen)")
         try #require(await outcome.waitForArrivals(1, within: testHangBound), "the keeper's outcome never reached the adapter")
         try #require(await !adapter.isJoining(session), "control: the join flipped in its commit tick")
         let staleBefore = await adapter.staleJoinAttemptsRefused
@@ -230,11 +236,14 @@ extension JoinFlipBeforeCommitTests {
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID), joinAttempt: 1)
         }
         defer { join.cancel() }
+        var probeIterations3 = 0
         for _ in 0 ..< 8 where requested.arrivalCount == 0 {
+            probeIterations3 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if requested.arrivalCount > 0 { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
         }
+        print("PROBE-LOOP row3 iterations=\(probeIterations3) done=\(requested.arrivalCount != 0)")
         try #require(await requested.waitForArrivals(1), "the held join's end never requested its sync turn")
         try #require(await adapter.isJoining(session), "control: the held join hadn't flipped")
         await adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
@@ -312,11 +321,14 @@ extension JoinFlipBeforeCommitTests {
                 playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
         }
+        var probeIterations4 = 0
         for _ in 0 ..< 8 where !replied.isOpen {
+            probeIterations4 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if replied.isOpen { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
         }
+        print("PROBE-LOOP row4 iterations=\(probeIterations4) done=\(replied.isOpen)")
         try #require(await bound.waitForArrivals(1, within: testHangBound), "the answer's owed commit never started")
         // The window: answered, the hold not committed.
         try #require(await withinHangBound { _ = await join.result }, "the caller wasn't answered before the hold's commit")
```

## Diagnosis only, the loop bounded by time instead of 8 (not a fix: timing never orders a row)

```diff
diff --git a/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift b/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
index 60cae3a48..5ac8b1793 100644
--- a/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/JoinFlipBeforeCommitTests.swift
@@ -83,11 +83,17 @@ struct JoinFlipBeforeCommitTests {
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
         }
         // The commit tick: stepped until the keeper replied to the join.
-        for _ in 0 ..< 8 where !replied.isOpen {
+        // PROBE fix: step until the condition holds, bounded by time, not by a count of 8.
+        let probeDeadline1 = ContinuousClock.now + testHangBound
+        var probeIterations1 = 0
+        while !replied.isOpen, ContinuousClock.now < probeDeadline1 {
+            probeIterations1 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if replied.isOpen { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
+            if probeIterations1 > 8 { await Task.yield() }
         }
+        print("PROBE-LOOP row1 iterations=\(probeIterations1) done=\(replied.isOpen)")
         try #require(await bound.waitForArrivals(1, within: testHangBound), "the join's end never reached its commit")
 
         // Before the commit.
@@ -163,11 +169,17 @@ extension JoinFlipBeforeCommitTests {
                 playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID), joinAttempt: 1)
         }
-        for _ in 0 ..< 8 where !replied.isOpen {
+        // PROBE fix: step until the condition holds, bounded by time, not by a count of 8.
+        let probeDeadline2 = ContinuousClock.now + testHangBound
+        var probeIterations2 = 0
+        while !replied.isOpen, ContinuousClock.now < probeDeadline2 {
+            probeIterations2 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if replied.isOpen { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
+            if probeIterations2 > 8 { await Task.yield() }
         }
+        print("PROBE-LOOP row2 iterations=\(probeIterations2) done=\(replied.isOpen)")
         try #require(await outcome.waitForArrivals(1, within: testHangBound), "the keeper's outcome never reached the adapter")
         try #require(await !adapter.isJoining(session), "control: the join flipped in its commit tick")
         let staleBefore = await adapter.staleJoinAttemptsRefused
@@ -230,11 +242,17 @@ extension JoinFlipBeforeCommitTests {
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID), joinAttempt: 1)
         }
         defer { join.cancel() }
-        for _ in 0 ..< 8 where requested.arrivalCount == 0 {
+        // PROBE fix: step until the condition holds, bounded by time, not by a count of 8.
+        let probeDeadline3 = ContinuousClock.now + testHangBound
+        var probeIterations3 = 0
+        while requested.arrivalCount == 0, ContinuousClock.now < probeDeadline3 {
+            probeIterations3 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if requested.arrivalCount > 0 { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
+            if probeIterations3 > 8 { await Task.yield() }
         }
+        print("PROBE-LOOP row3 iterations=\(probeIterations3) done=\(requested.arrivalCount != 0)")
         try #require(await requested.waitForArrivals(1), "the held join's end never requested its sync turn")
         try #require(await adapter.isJoining(session), "control: the held join hadn't flipped")
         await adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
@@ -312,11 +330,17 @@ extension JoinFlipBeforeCommitTests {
                 playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                 authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
         }
-        for _ in 0 ..< 8 where !replied.isOpen {
+        // PROBE fix: step until the condition holds, bounded by time, not by a count of 8.
+        let probeDeadline4 = ContinuousClock.now + testHangBound
+        var probeIterations4 = 0
+        while !replied.isOpen, ContinuousClock.now < probeDeadline4 {
+            probeIterations4 += 1
             _ = await keeper.testPort.settle(within: testHangBound)
             if replied.isOpen { break }
             await keeper.stepTickOnce() // keeper-entry: allow steps the commit tick by hand, against the transport's mapping hold
+            if probeIterations4 > 8 { await Task.yield() }
         }
+        print("PROBE-LOOP row4 iterations=\(probeIterations4) done=\(replied.isOpen)")
         try #require(await bound.waitForArrivals(1, within: testHangBound), "the answer's owed commit never started")
         // The window: answered, the hold not committed.
         try #require(await withinHangBound { _ = await join.result }, "the caller wasn't answered before the hold's commit")
```
