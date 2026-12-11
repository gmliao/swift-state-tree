# P3: join attribution by ticket (#1154)

A throwaway test and its source, run on macOS (dev Mac, Swift 6.4.2, debug), not for merge. The
diff below applies to `e8aeb23d`. It adds `KeeperJoinCall.harnessTicket`, acknowledged by the
`.join` step into `harnessTicketsArrived` (the side store's test hooks), a `tickets` term on
`KeeperTestWait.settled`, and `KeeperTestPort.settle(tickets:within:)` / `join(ticket:...)`.

The test is `KeeperTestHarnessTests.p3TicketAttribution` on the harness's tick rig (p1 joined):
a direct `keeper.join` (no ticket) first; then a count-keyed settle for "one more join", then a
ticket-keyed settle for ticket 42 (its park observed through `onSettleWaitParked`), then ticket
42's own join.

Commands: `swift build --build-tests`; `swift test --skip-build --filter
"KeeperTestHarnessTests|SettleProbeTests|UntrackedEffectCountTests"` (with P1 and P4 applied).

```diff
diff --git a/Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift b/Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift
index b164e1fb..f74989d8 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift
@@ -34,6 +34,8 @@ struct KeeperJoinCall: Sendable {
     /// request order the join flow's stale check reads (#234, plan rev 0.5.19 G1). Nil for a
     /// direct join, which keeps D55's reservation order.
     var routerAttempt: UInt64? = nil
+    /// PROBE #1154 P3: a test harness's ticket for this join, acknowledged by its `.join` step.
+    var harnessTicket: UInt64? = nil
 
     /// The caller cancelled, or the attempt ended elsewhere (the core's join only).
     var callerCancelled: Bool { callerCancellation?.isSet == true || attemptEnded?() == true }
diff --git a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
index 9b8a22fa..3a0f83a1 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperMachine.swift
@@ -97,7 +97,7 @@ enum KeeperTestWait: Hashable, Sendable {
     /// A test harness's settle (#1136): once the joins it began have arrived, no input drain is
     /// scheduled, no sync work is requested, and every untracked effect in flight is a resolver
     /// run parked on a harness hold. Answered `.settle`: settled, or ended when the core ended.
-    case settled(joinsBegun: Int)
+    case settled(joinsBegun: Int, tickets: Set<UInt64> = [])
     /// A test harness's note (#1136), which never waits: it changes a count the settle reads, in
     /// a step, so the settle is re-checked at that step's end.
     case harnessNote(KeeperHarnessNote)
@@ -908,7 +908,10 @@ extension KeeperModel {
             clientEventStep(behavior, store, &turn, event, who, caller: caller)
         case let .join(call):
             let caller = turn.input
-            withTestHooks(behavior) { $0.harnessJoinsArrived += 1 }
+            withTestHooks(behavior) { hooks in
+                hooks.harnessJoinsArrived += 1
+                if let ticket = call.harnessTicket { hooks.harnessTicketsArrived.insert(ticket) }
+            }
             if behavior.joinPath == .flow {
                 // Every join is a call (Review's c2 on 5b-2b-1): its caller keys the flow's row.
                 // No early return: the step ends in `stepEpilogue` as every input's does, so its
@@ -1380,9 +1383,9 @@ extension KeeperModel {
         case .inFlightWorkIdle: debugInFlightWork == 0
         case .inputDrainIdle: !inputDrainScheduled
         case let .requestedSyncWork(atMost): requestedSyncWork <= atMost
-        case let .settled(joinsBegun):
+        case let .settled(joinsBegun, tickets):
             // A frozen land answers at once, as frozen: it holds its intakes until a resume.
-            debugFrozen || Self.isSettled(joinsBegun: joinsBegun, arrived: withTestHooks(behavior) { $0.harnessJoinsArrived }, drainScheduled: inputDrainScheduled,
+            debugFrozen || Self.isSettled(joinsBegun: joinsBegun, arrived: withTestHooks(behavior) { tickets.isEmpty ? $0.harnessJoinsArrived : (tickets.isSubset(of: $0.harnessTicketsArrived) ? joinsBegun : -1) }, drainScheduled: inputDrainScheduled,
                            syncWork: requestedSyncWork, effects: turn.untrackedEffectsInFlight + flows.inFlight.count, held: withTestHooks(behavior) { $0.harnessHeldRuns },
                            teardownPending: drainRequested && drainPhase == .notStarted)
         case .harnessNote: true
@@ -1422,7 +1425,7 @@ extension KeeperModel {
             // A flow's requests are tracked (the engine owns them), so the core's untracked count
             // misses them; a join flow's resolvers are such a request (#954 5b-2b).
             let effects = turn.untrackedEffectsInFlight + flows.inFlight.count
-            let harness = withTestHooks(behavior) { (arrived: $0.harnessJoinsArrived, held: $0.harnessHeldRuns) }
+            let harness = withTestHooks(behavior) { (arrived: $0.harnessJoinsArrived, held: $0.harnessHeldRuns, tickets: $0.harnessTicketsArrived) }
             let teardownPending = drainRequested && drainPhase == .notStarted
             let frozen = debugFrozen
             let released = flowHostRelease(where: { key in
@@ -1431,8 +1434,9 @@ extension KeeperModel {
                 case .inFlightWorkIdle: return inFlight == 0
                 case .inputDrainIdle: return !drainScheduled
                 case let .requestedSyncWork(atMost): return work <= atMost
-                case let .settled(joinsBegun):
-                    return frozen || Self.isSettled(joinsBegun: joinsBegun, arrived: harness.arrived, drainScheduled: drainScheduled, syncWork: work, effects: effects, held: harness.held, teardownPending: teardownPending)
+                case let .settled(joinsBegun, tickets):
+                    let arrived = tickets.isEmpty ? harness.arrived : (tickets.isSubset(of: harness.tickets) ? joinsBegun : -1)
+                    return frozen || Self.isSettled(joinsBegun: joinsBegun, arrived: arrived, drainScheduled: drainScheduled, syncWork: work, effects: effects, held: harness.held, teardownPending: teardownPending)
                 case .harnessNote: return true
                 case let .waitCount(count, atLeast):
                     return Self.waitCountReached(count, atLeast: atLeast, initialization: initialization, freezes: freezes, joinsAwaitingTick: joinsAwaitingTick, leaveEndWaiters: counts)
diff --git a/Sources/SwiftStateTree/Runtime/KeeperOwner.swift b/Sources/SwiftStateTree/Runtime/KeeperOwner.swift
index 6de7b17c..ca8bbd76 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperOwner.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperOwner.swift
@@ -162,7 +162,8 @@ extension LiveLandTurns {
         intake: KeeperJoinIntake? = nil,
         routerAttempt: UInt64? = nil,
         attemptEnded: (@Sendable () -> Bool)? = nil,
-        inserted: (@Sendable () -> Void)? = nil
+        inserted: (@Sendable () -> Void)? = nil,
+        harnessTicket: UInt64? = nil
     ) async throws -> KeeperJoinOutcome {
         do {
             try await ensureInitialized()
@@ -176,7 +177,7 @@ extension LiveLandTurns {
         // (#555's harness on the core, K2-3).
         await keeperHolds.holds.at(.join)
         let cancellation = KeeperCallerCancellation()
-        let call = KeeperJoinCall(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, callerCancellation: cancellation, intake: intake, attemptEnded: attemptEnded, inserted: inserted, routerAttempt: routerAttempt)
+        let call = KeeperJoinCall(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, callerCancellation: cancellation, intake: intake, attemptEnded: attemptEnded, inserted: inserted, routerAttempt: routerAttempt, harnessTicket: harnessTicket)
         let reply: KeeperReply
         do {
             reply = try await withTaskCancellationHandler {
@@ -467,10 +468,10 @@ extension LiveLandTurns {
     /// A harness's settle: one wait, answered at the end of the step that leaves its condition
     /// true. `ended` when the core ended, or refused the wait; nil when the caller was cancelled
     /// (the facade's bound).
-    func settleForHarness(joinsBegun: Int) async -> KeeperSettleOutcome? {
+    func settleForHarness(joinsBegun: Int, tickets: Set<UInt64> = []) async -> KeeperSettleOutcome? {
         bindOwned()
         do {
-            guard case let .settle(outcome) = try await callNoted(.awaitTest(.settled(joinsBegun: joinsBegun)), cancellation: .cancelsCall) else {
+            guard case let .settle(outcome) = try await callNoted(.awaitTest(.settled(joinsBegun: joinsBegun, tickets: tickets)), cancellation: .cancelsCall) else {
                 preconditionFailure("LiveLandTurns: a settle answers .settle")
             }
             return outcome
diff --git a/Sources/SwiftStateTree/Runtime/KeeperSideStore.swift b/Sources/SwiftStateTree/Runtime/KeeperSideStore.swift
index 5a3812e7..71217f80 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperSideStore.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperSideStore.swift
@@ -209,6 +209,8 @@ final class KeeperStoreTestHooks: @unchecked Sendable {
     /// The test harness's counts (#1136), kept out of the model as the arrivals above are.
     /// Joins that arrived: their input stepped, or they returned without being taken.
     var harnessJoinsArrived = 0
+    /// PROBE #1154 P3: the harness tickets whose `.join` stepped.
+    var harnessTicketsArrived: Set<UInt64> = []
     /// Joins that ended: `finishJoin` ran, or they returned without being taken.
     var harnessJoinsFinished = 0
     /// Resolver runs parked on a harness hold.
diff --git a/Sources/SwiftStateTree/Runtime/KeeperTestPort.swift b/Sources/SwiftStateTree/Runtime/KeeperTestPort.swift
index de44c5a4..b2dee8c9 100644
--- a/Sources/SwiftStateTree/Runtime/KeeperTestPort.swift
+++ b/Sources/SwiftStateTree/Runtime/KeeperTestPort.swift
@@ -30,6 +30,23 @@ package struct KeeperTestPort<State: StateNodeProtocol>: Sendable {
         return await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() } ?? .hung
     }
 
+    /// PROBE #1154 P3: a settle keyed by the harness's join tickets, not a count.
+    package func settle(tickets: Set<UInt64>, within bound: Duration) async -> KeeperSettleOutcome {
+        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a test harness drives a live keeper") }
+        let call = Task { await core.settleForHarness(joinsBegun: 0, tickets: tickets) }
+        let timer = Task { try? await safeTaskSleep(for: bound); call.cancel() }
+        defer { timer.cancel() }
+        return await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() } ?? .hung
+    }
+
+    /// PROBE #1154 P3: a join carrying a harness ticket.
+    package func join(ticket: UInt64, playerID: String, client: String) async throws -> JoinDecision {
+        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a test harness drives a live keeper") }
+        return try await core.joinReportingAdmission(
+            session: PlayerSession(playerID: playerID, isVerified: true), clientID: ClientID(client), sessionID: SessionID(client),
+            services: LandServices(), admitThroughTransport: false, harnessTicket: ticket).decision
+    }
+
     /// A join on this land completes at the land's next tick (#954 5c): a tick land on the join
     /// flow. A test with its loops off, or with a long interval, steps that tick itself. False on
     /// the old drive path (`KEEPER_JOIN_PATH=drive`, until F2), which answers such a join at once.
diff --git a/Tests/SwiftStateTreeTestingTests/KeeperTestHarnessTests.swift b/Tests/SwiftStateTreeTestingTests/KeeperTestHarnessTests.swift
index 116514d2..d245e986 100644
--- a/Tests/SwiftStateTreeTestingTests/KeeperTestHarnessTests.swift
+++ b/Tests/SwiftStateTreeTestingTests/KeeperTestHarnessTests.swift
@@ -609,6 +609,33 @@ struct KeeperTestHarnessTests {
         #expect(why.contains("didn't begin"))
     }
 
+    /// PROBE #1154 P3 (throwaway): a count-keyed settle is answered by a join the harness didn't
+    /// begin; a ticket-keyed one waits for the ticket's own `.join` step.
+    @Test("PROBE #1154 P3: a direct join stands in for a count, not for a ticket")
+    func p3TicketAttribution() async throws {
+        let (land, _, _) = try await rig(tick: true)
+        let keeper = land.keeper
+        let port = keeper.testPort
+        let before = await port.standing().joinsArrived
+        let foreign = Task { try await keeper.join(playerID: PlayerID("p9"), clientID: ClientID("z"), sessionID: SessionID("z")) }
+        defer { foreign.cancel() }
+        // Today: "one more join arrived" is met by the direct join.
+        let byCount = await port.settle(joinsBegun: before + 1, within: testHangBound)
+        print("P3: count-keyed settle after a direct join only: \(byCount)")
+        #expect(byCount == .settled)
+        // Ticket-keyed: the same state parks the settle.
+        let parked = HarnessGate()
+        await land.port.onSettleWaitParked { parked.open() }
+        let byTicket = Task { await port.settle(tickets: [42], within: testHangBound) }
+        try #require(await parked.wait(giveUp: rigGiveUp), "the ticket-keyed settle never parked")
+        print("P3: ticket-keyed settle after the direct join: parked")
+        let ticketed = Task { try await port.join(ticket: 42, playerID: "p2", client: "b") }
+        defer { ticketed.cancel() }
+        let answer = await byTicket.value
+        print("P3: ticket-keyed settle after ticket 42's join stepped: \(answer)")
+        #expect(answer == .settled)
+    }
+
     // MARK: Initialization
 
     /// The harness builds its keeper without the eager start, then starts and awaits the
```
