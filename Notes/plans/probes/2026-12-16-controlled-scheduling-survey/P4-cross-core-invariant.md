# P4-cross-core-invariant: a throwaway spike, never merged

Applied on `2e175ea9cfb29fc627821a224424d93aa193d140`: the diff below. Probe branch `probe/composition` @ `53f2503c8`, local only.

```diff
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index cb95177e3..8e63f3aa7 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -618,6 +618,16 @@ package actor TransportAdapter: TransportDelegate {
 
     /// Membership coordinator (centralizes all membership management).
     private let membershipCoordinator: MembershipCoordinator
+
+    /// PROBE (composition, never merged): every session bound under a keeper entry, with its
+    /// player and the entry's generation.
+    package func entryBindingsForProbe() -> [(session: SessionID, player: PlayerID, generation: Epoch)] {
+        membershipCoordinator.joinedSessions.sorted { $0.rawValue < $1.rawValue }.compactMap { session in
+            guard case .entry(let generation)? = membershipCoordinator.admittedTicket(for: session),
+                  let player = membershipCoordinator.playerID(for: session) else { return nil }
+            return (session, player, generation)
+        }
+    }
     
     /// Players in their initial sync, each with the session ticket whose initial sync set the
     /// mark (`nil` from `beginInitialSync(for:)`). Only that initial sync removes it: when a
diff --git a/Sources/SwiftStateTurns/TurnMailbox.swift b/Sources/SwiftStateTurns/TurnMailbox.swift
index 6e7f35e25..01f1d39a3 100644
--- a/Sources/SwiftStateTurns/TurnMailbox.swift
+++ b/Sources/SwiftStateTurns/TurnMailbox.swift
@@ -152,6 +152,13 @@ public final class TurnMailbox<Mail: Sendable>: @unchecked Sendable {
         return slot?.mail
     }
 
+    /// PROBE (composition, never merged): the mail held, head first, without removing it.
+    package var contentsForProbe: [Mail] {
+        lock.lock()
+        defer { lock.unlock() }
+        return (0..<count).compactMap { slots[(head + $0) % slots.count]?.mail }
+    }
+
     /// True when the mailbox holds no mail.
     @inlinable package var isEmpty: Bool {
         lock.lock()
diff --git a/Tests/SwiftStateTreeTransportTests/CompositionInvariantProbeTests.swift b/Tests/SwiftStateTreeTransportTests/CompositionInvariantProbeTests.swift
new file mode 100644
index 000000000..a8322a113
--- /dev/null
+++ b/Tests/SwiftStateTreeTransportTests/CompositionInvariantProbeTests.swift
@@ -0,0 +1,120 @@
+// PROBE (composition of two turn cores, controlled scheduling survey part d, 2026-12-16): never
+// merged. #1069's cross-core invariant, checked at the end of every segment of either core, with
+// the adapter core's mailbox counted as state:
+//
+//   the adapter binds session s to player p at entry generation g
+//     ⇒ the keeper holds p's entry at g, OR an `.entryRemoved(p, g)` is in the adapter's mailbox.
+//
+// On main as of 2e (#1069's code isn't in yet), a keeper-only leave should break it once the
+// adapter takes the notice, and a refused notice (a full mailbox) should break it at once.
+
+#if DEBUG
+import Foundation
+import Testing
+import SwiftStateTreeTestSupport
+@testable import SwiftStateTree
+@_spi(Diagnostics) @testable import SwiftStateTreeTransport
+import SwiftStateTurns
+
+/// The checks' log, in order: "<core>#<n> ok|inFlight|VIOLATION …".
+final class CompositionLog: @unchecked Sendable {
+    private let lock = NSLock()
+    private var entries: [String] = []
+    func add(_ line: String) { lock.withLock { entries.append(line) } }
+    var lines: [String] { lock.withLock { entries } }
+}
+
+extension LiveLandTurns {
+    func installSegmentEndCheckForProbe(_ check: @escaping @Sendable () -> Void) {
+        core.hooks.onBeforeCloseCheckForTesting = check
+    }
+    func holdNothingForProbe() {}
+}
+
+extension LandKeeper {
+    /// Runs `body` on the keeper's isolation (the domain's executor, which the adapter shares).
+    func onIsolationForProbe(_ body: @Sendable () -> Void) { body() }
+}
+
+extension TransportAdapter {
+    func installSegmentEndCheckForProbe(_ check: @escaping @Sendable () -> Void) {
+        core.hooks.onBeforeCloseCheckForTesting = check
+    }
+    func holdEdgeWakesForProbe(_ gate: TestGate?) {
+        core.hooks.onEdgeWakeHoldForTesting = gate.map { gate in { { await gate.arrive() } } }
+    }
+}
+
+@Suite("PROBE: #1069's cross-core invariant over the adapter and keeper cores", .serialized, .timeLimit(.minutes(2)))
+struct CompositionInvariantProbeTests {
+    /// Reads both cores and the adapter's mailbox, synchronously: the adapter runs on the
+    /// keeper's executor, so a segment end of either core can read the other.
+    static func check(_ label: String, _ land: UntypedPayloadLand, _ log: CompositionLog) {
+        let keeper = land.keeper, adapter = land.adapter
+        let bindings = adapter.assumeIsolated { $0.entryBindingsForProbe() }
+        let entries = keeper.assumeIsolated { $0.playerServiceGenerationsForTesting().players }
+        let mail = adapter.mailbox?.contentsForProbe ?? []
+        let removed: Set<String> = Set(mail.compactMap {
+            if case .entryRemoved(let p, let g) = $0 { return "\(p.rawValue)@\(g.rawValue)" } else { return nil }
+        })
+        for b in bindings {
+            if entries[b.player] == b.generation { log.add("\(label) ok \(b.session.rawValue)→\(b.player.rawValue)@\(b.generation.rawValue)"); continue }
+            if removed.contains("\(b.player.rawValue)@\(b.generation.rawValue)") {
+                log.add("\(label) inFlight \(b.session.rawValue)→\(b.player.rawValue)@\(b.generation.rawValue) (entry gone, .entryRemoved in the mailbox)")
+                continue
+            }
+            log.add("\(label) VIOLATION \(b.session.rawValue)→\(b.player.rawValue)@\(b.generation.rawValue) keeper=\(entries[b.player].map { "\($0.rawValue)" } ?? "none") mailbox=\(mail.count)")
+        }
+        if bindings.isEmpty { log.add("\(label) ok (no entry binding)") }
+    }
+
+    func install(_ land: UntypedPayloadLand, _ log: CompositionLog) async throws {
+        let turns = try #require(land.keeper.liveTurns)
+        let k = CompositionLog(), a = CompositionLog()
+        await turns.installSegmentEndCheckForProbe { k.add(""); Self.check("keeper#\(k.lines.count)", land, log) }
+        await land.adapter.installSegmentEndCheckForProbe { a.add(""); Self.check("adapter#\(a.lines.count)", land, log) }
+    }
+
+    @Test("a keeper-only leave: the notice in flight, then the adapter takes it")
+    func keeperOnlyLeave() async throws {
+        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .json)
+        await land.adapter.waitForOutboundIdleForTesting()
+        let log = CompositionLog()
+        try await install(land, log)
+        log.add("--- keeper-only leave")
+        try await land.keeper.leave(playerID: UntypedPayloadLand.player, clientID: ClientID("c1"), sessionID: UntypedPayloadLand.session)
+        await land.adapter.waitForOutboundIdleForTesting()
+        log.add("--- after the adapter's idle wait")
+        await land.keeper.onIsolationForProbe { Self.check("final", land, log) }
+        for line in log.lines { print("PROBE-COMP leave \(line)") }
+        await land.keeper.forceShutdown()
+    }
+
+    @Test("a forced overflow: the notice is refused and lost")
+    func noticeLost() async throws {
+        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .json)
+        await land.adapter.waitForOutboundIdleForTesting()
+        let log = CompositionLog()
+        try await install(land, log)
+        // Fill the adapter's mailbox with harmless notices while its wake is held, so the
+        // keeper's `.entryRemoved` finds it full.
+        let wake = TestGate()
+        await land.adapter.holdEdgeWakesForProbe(wake)
+        let mailbox = try #require(land.adapter.mailbox)
+        var posted = 0
+        while land.adapter.post(.entryInserted(PlayerID("filler-\(posted)"), Epoch(rawValue: 1))) { posted += 1; if posted > 10_000 { break } }
+        log.add("--- mailbox filled: posted=\(posted) capacity=\(mailbox.capacity) refusedSoFar=\(mailbox.refusedCount)")
+        let leave = Task { try await land.keeper.leave(playerID: UntypedPayloadLand.player, clientID: ClientID("c1"), sessionID: UntypedPayloadLand.session) }
+        // The keeper's step posts the notice into the full mailbox; its segment end checks.
+        _ = await leave.result
+        log.add("--- leave returned: refused=\(mailbox.refusedCount)")
+        await land.keeper.onIsolationForProbe { Self.check("afterLeave", land, log) }
+        await land.adapter.holdEdgeWakesForProbe(nil)
+        wake.open()
+        await land.adapter.waitForOutboundIdleForTesting()
+        await land.keeper.onIsolationForProbe { Self.check("final", land, log) }
+        for line in log.lines { print("PROBE-COMP lost \(line)") }
+        await land.keeper.forceShutdown()
+    }
+}
+#endif
```
