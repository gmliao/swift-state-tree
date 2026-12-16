# P3-inbound-ticket-invariant: a throwaway spike, never merged

Applied on #1609's head `d1cce9a22538400a23033871dfda5401343a379d`: the first diff. Probe branch `probe/invariant` @ `6db093400`, local only.

```diff
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift b/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
index 6a6c17af3..6d3a1f49f 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
@@ -30,6 +30,7 @@ extension TransportAdapter: TurnActor {
     }
 
     package func flush(_ outputs: consuming [AdapterMachine.Output]) {
+        defer { checkInboundTicketInvariantForProbe() }
         for output in outputs {
             switch output {
             case .lagViewNeeded(let epoch): runSyncLagTimerPass(epoch: epoch)
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index d28dcc2ac..1685638e7 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -626,6 +626,23 @@ package actor TransportAdapter: TransportDelegate {
     /// is current, so it never acts for a session that ended meanwhile, also when a later
     /// connection reuses the SessionID.
     private var sessionTickets = GenerationTable<SessionLifeKey>()
+    /// PROBE (per-step invariant, never merged): the ticket each inbound queue was started under.
+    private var inboundQueueTicketsForProbe: [SessionID: Ticket<SessionLifeKey>?] = [:]
+
+    /// PROBE: after each core step, every session with an inbound queue still holds the ticket
+    /// its queue was started under (#1609's rule: a renewed or replaced ticket ends the queue).
+    func checkInboundTicketInvariantForProbe() {
+        let start = ContinuousClock.now
+        let sessions = core.read { model in model.inboundQueues.keys.sorted { $0.rawValue < $1.rawValue } }
+        for sessionID in sessions {
+            guard let started = inboundQueueTicketsForProbe[sessionID] else { continue }
+            let current = sessionTickets.ticket(for: SessionLifeKey(sessionID))
+            if current != started {
+                InboundInvariantProbe.violation("session \(sessionID.rawValue): queue started under \(String(describing: started)), ticket now \(String(describing: current))")
+            }
+        }
+        InboundInvariantProbe.checked(ContinuousClock.now - start)
+    }
     /// Per session, the tasks that answer its pending action jobs (an action with resolvers on
     /// a tick land), keyed by the job's sequence. A disconnect cancels and drops them.
     private var actionResponseTasks: [SessionID: [Int64: Task<Void, Never>]] = [:]
@@ -6321,6 +6338,7 @@ package actor TransportAdapter: TransportDelegate {
             // A queue the session still has (none is expected: every ticket change ends it) is
             // ended and counted before the new one replaces it (#1609, Review's backstop).
             endInboundQueue(drain.sessionID)
+            inboundQueueTicketsForProbe[drain.sessionID] = sessionTickets.ticket(for: SessionLifeKey(drain.sessionID))
             coreSend("inboundDrainStart", .inboundDrainStart(drain.sessionID, frames: drain.frames, bytes: drain.bytes, runs: gateOpen))
         }
         // After the commit: the joins this plan's events took over the held-event bound. A full
@@ -8214,3 +8232,32 @@ extension Result where Success == TransportAdapter.JoinResult?, Failure == any E
         }
     }
 }
+
+
+/// PROBE (per-step invariant, never merged): process-wide counts, printed at exit.
+enum InboundInvariantProbe {
+    private static let state = Mutex<(checks: Int, nanos: Int64, violations: Int, first: [String], registered: Bool)>((0, 0, 0, [], false))
+
+    static func checked(_ elapsed: Duration) {
+        let register = state.withLock { s -> Bool in
+            s.checks += 1
+            s.nanos += elapsed.components.seconds * 1_000_000_000 + elapsed.components.attoseconds / 1_000_000_000
+            defer { s.registered = true }
+            return !s.registered
+        }
+        if register { atexit { InboundInvariantProbe.report() } }
+    }
+
+    static func violation(_ text: String) {
+        state.withLock { s in
+            s.violations += 1
+            if s.first.count < 5 { s.first.append(text) }
+        }
+    }
+
+    static func report() {
+        let s = state.withLock { $0 }
+        let avg = s.checks == 0 ? 0 : Double(s.nanos) / Double(s.checks)
+        print("PROBE-INV checks=\(s.checks) violations=\(s.violations) avgNs=\(Int(avg)) totalMs=\(s.nanos / 1_000_000) first=\(s.first)")
+    }
+}
```

## Mutant M8, on top (`probe/invariant-m8` @ b2a421efc)

```diff
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index 1685638e7..16eb39803 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -2103,7 +2103,7 @@ package actor TransportAdapter: TransportDelegate {
             // frame its drain popped is dropped at its entry check, never routed as the new
             // player. Every site that renews, issues or ends the session's ticket ends its
             // inbound queue (the census row in JoinPendingInboundTests pins the list).
-            endInboundQueue(sessionID)
+            // MUTANT M8: registerBind's queue end removed.
         }
         applySessionPerPlayerPolicy(to: playerID, keeping: sessionID)
         // The session's input is bound to the entry the read found (#1055); with none, it is
```

## The diagnostic, on top of M8 (`probe/invariant-m8-diag` @ 65c02c191): per-site counts, and a check right after registerBind's renew

```diff
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index 16eb39803..c41bc1975 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -631,14 +631,15 @@ package actor TransportAdapter: TransportDelegate {
 
     /// PROBE: after each core step, every session with an inbound queue still holds the ticket
     /// its queue was started under (#1609's rule: a renewed or replaced ticket ends the queue).
-    func checkInboundTicketInvariantForProbe() {
+    func checkInboundTicketInvariantForProbe(_ site: String = "flush") {
         let start = ContinuousClock.now
         let sessions = core.read { model in model.inboundQueues.keys.sorted { $0.rawValue < $1.rawValue } }
+        InboundInvariantProbe.saw(site: site, queues: sessions.count, recorded: sessions.filter { inboundQueueTicketsForProbe[$0] != nil }.count)
         for sessionID in sessions {
             guard let started = inboundQueueTicketsForProbe[sessionID] else { continue }
             let current = sessionTickets.ticket(for: SessionLifeKey(sessionID))
             if current != started {
-                InboundInvariantProbe.violation("session \(sessionID.rawValue): queue started under \(String(describing: started)), ticket now \(String(describing: current))")
+                InboundInvariantProbe.violation("[\(site)] session \(sessionID.rawValue): queue started under \(String(describing: started)), ticket now \(String(describing: current))")
             }
         }
         InboundInvariantProbe.checked(ContinuousClock.now - start)
@@ -2098,6 +2099,7 @@ package actor TransportAdapter: TransportDelegate {
                 return mapped
             }
             ticket = renewed
+            checkInboundTicketInvariantForProbe("registerBind after renew")
             _ = lagQuery("endSyncLag", .lagEnd(sessionID))
             // The previous player's deferred frames end with its ticket (#1609, Codex MF1): a
             // frame its drain popped is dropped at its entry check, never routed as the new
@@ -8248,6 +8250,17 @@ enum InboundInvariantProbe {
         if register { atexit { InboundInvariantProbe.report() } }
     }
 
+    private static let sites = Mutex<[String: (checks: Int, withQueue: Int, withRecorded: Int)]>([:])
+    static func saw(site: String, queues: Int, recorded: Int) {
+        sites.withLock { d in
+            var e = d[site] ?? (0, 0, 0)
+            e.checks += 1
+            if queues > 0 { e.withQueue += 1 }
+            if recorded > 0 { e.withRecorded += 1 }
+            d[site] = e
+        }
+    }
+
     static func violation(_ text: String) {
         state.withLock { s in
             s.violations += 1
@@ -8258,6 +8271,9 @@ enum InboundInvariantProbe {
     static func report() {
         let s = state.withLock { $0 }
         let avg = s.checks == 0 ? 0 : Double(s.nanos) / Double(s.checks)
+        for (site, e) in sites.withLock({ $0 }).sorted(by: { $0.key < $1.key }) {
+            print("PROBE-INV site=\(site) checks=\(e.checks) withQueue=\(e.withQueue) withRecordedTicket=\(e.withRecorded)")
+        }
         print("PROBE-INV checks=\(s.checks) violations=\(s.violations) avgNs=\(Int(avg)) totalMs=\(s.nanos / 1_000_000) first=\(s.first)")
     }
 }
```
