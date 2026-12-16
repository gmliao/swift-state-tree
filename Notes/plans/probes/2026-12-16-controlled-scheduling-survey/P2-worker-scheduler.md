# P2-worker-scheduler: a throwaway spike, never merged

Applied on `a3eadc917c3e3ede6f8f8b9fb9fc098d693f932c`: the diff below. Probe branch `probe/controlled-scheduling` @ `7e0a88eed` (the trail marks are its last commit), local only.

```diff
diff --git a/Sources/SwiftStateTree/Runtime/LandKeeper.swift b/Sources/SwiftStateTree/Runtime/LandKeeper.swift
index f45177395..bf8e57f48 100644
--- a/Sources/SwiftStateTree/Runtime/LandKeeper.swift
+++ b/Sources/SwiftStateTree/Runtime/LandKeeper.swift
@@ -444,6 +444,7 @@ public actor LandKeeper<State: StateNodeProtocol>: LandKeeperProtocol, DomainMem
     /// The first failure wins. A keeper in re-evaluation never gets one: replay has no transport.
     package nonisolated func notePendingFailure(_ failure: LandFailure) {
         guard behavior.config.mode == .live else { return }
+        ProbeTrail.mark("keeper: failure noted (\(failure.kind.rawValue))")
         postedFailureForTesting.note(failure)
         if let liveTurns {
             // The first note of a started keeper claims the note credit (§R6.10), which a full
@@ -5632,6 +5633,7 @@ extension KeeperModel {
             ])
             return
         }
+        ProbeTrail.mark("keeper: land failure applied (Land failed)")
         behavior.logger.error("Land failed; ending it", metadata: [
             "landID": .string(behavior.config.actualLandID ?? "-"),
             "kind": .string(failure.kind.rawValue),
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift b/Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
index 1b07133c8..5b2b827b1 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
@@ -38,6 +38,7 @@ extension TransportAdapter {
         #if DEBUG
         noteOutboundInputForTesting(frames)
         #endif
+        ProbeTrail.mark("adapter: enqueueFrames \(frames.count) frame(s) sync=\(isSyncCycle) gateClosed=\(outputGate.isClosed)")
         guard !outputGate.isClosed else {
             framesDroppedLandFailed += frames.count
             // After the commit in progress, if any: the gate can close while a sync commit's part
diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
index 3e58d9af9..fc0294d86 100644
--- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
+++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
@@ -7732,6 +7732,7 @@ package actor TransportAdapter: TransportDelegate {
                 ])
             }
 
+            ProbeTrail.mark("adapter: reply \(requestID) encoded, to enqueue (gate closed: \(outputGate.isClosed))")
             let sent: Void? = actionResponseTickets.ifCurrent(ticket) { _ in
                 enqueueOutbound(responseData, to: sessionID, kind: messageEncoder.encoding.frameKind)
             }
@@ -7767,6 +7768,7 @@ package actor TransportAdapter: TransportDelegate {
     /// keeper's next step ends the land with `failure` before anything of that step goes out
     /// (`LandKeeper.notePendingFailure`), whichever adapter it runs through.
     func closeAndNoteOutsideTurn(_ failure: LandFailure) {
+        ProbeTrail.mark("adapter: output gate closed (\(failure.kind.rawValue))")
         outputGate.close(failure)
         keeper.notePendingFailure(failure)
     }
diff --git a/Sources/SwiftStateTurns/ProbeTrail.swift b/Sources/SwiftStateTurns/ProbeTrail.swift
new file mode 100644
index 000000000..26b01d10a
--- /dev/null
+++ b/Sources/SwiftStateTurns/ProbeTrail.swift
@@ -0,0 +1,10 @@
+// PROBE (controlled scheduling survey, the candidate's trail): never merged.
+import Synchronization
+
+package enum ProbeTrail {
+    private static let sequence = Mutex(0)
+    package static func mark(_ text: @autoclosure () -> String) {
+        let n = sequence.withLock { $0 += 1; return $0 }
+        print("PROBE-TRAIL \(n) \(text())")
+    }
+}
diff --git a/Sources/SwiftStateTurns/TurnActor.swift b/Sources/SwiftStateTurns/TurnActor.swift
index 5d6ac8d04..5cf8c4d6b 100644
--- a/Sources/SwiftStateTurns/TurnActor.swift
+++ b/Sources/SwiftStateTurns/TurnActor.swift
@@ -1267,12 +1267,25 @@ extension TurnActor {
         // capture would drop an effect whose task hadn't started when the actor was released).
         // The task inherits the actor's isolation, so its first statement, the charge, runs on
         // the actor when the job starts (#1076).
+        #if DEBUG
+        let probeLabel = core.hooks.onWorkerLaunchedForTesting == nil ? "" : Self.probeLabel(effect)
+        core.hooks.onWorkerLaunchedForTesting?(probeLabel)
+        #endif
         let worker = Task {
             let core = self.core
             core.ownJobStartsForTesting.workers &+= 1
             if self.takesOwnJobYield(core) { await Task.yield() }
+            #if DEBUG
+            if let hold = core.hooks.onWorkerStartHoldForTesting?(probeLabel) { await hold() }
+            #endif
             let input = await self.perform(effect)
+            #if DEBUG
+            if let hold = core.hooks.onWorkerReturnHoldForTesting?(probeLabel) { await hold() }
+            #endif
             self.complete(id, input, incarnation: incarnation)
+            #if DEBUG
+            core.hooks.onWorkerCompletedForTesting?(probeLabel)
+            #endif
         }
         // A tracked request's worker is cancelled when the request is abandoned. One already
         // closed (abandoned in the step that made it, before this launch) is cancelled now.
@@ -1284,6 +1297,14 @@ extension TurnActor {
         }
     }
 
+    #if DEBUG
+    /// PROBE: an effect's case name, for a scheduler's labels.
+    @usableFromInline nonisolated static func probeLabel(_ effect: M.Effect) -> String {
+        let text = String(describing: effect)
+        return String(text.prefix { $0 != "(" }.prefix(48))
+    }
+    #endif
+
     @inlinable func launchGate(_ pending: PendingEffect<M>) {
         let core = self.core
         let incarnation = core.incarnation
diff --git a/Sources/SwiftStateTurns/TurnTestHooks.swift b/Sources/SwiftStateTurns/TurnTestHooks.swift
index 357b7e406..5174acbf5 100644
--- a/Sources/SwiftStateTurns/TurnTestHooks.swift
+++ b/Sources/SwiftStateTurns/TurnTestHooks.swift
@@ -73,6 +73,15 @@ package struct TurnTestHooks {
     @usableFromInline package var onResumeForTesting: ((InputID) -> Void)?
 
     #if DEBUG
+    /// PROBE (controlled scheduling, never merged): called synchronously in `launch` for each
+    /// effect worker, with a label; its start and its return can then be held by a scheduler.
+    @usableFromInline package var onWorkerLaunchedForTesting: ((String) -> Void)?
+    /// PROBE: awaited by a worker before `perform`.
+    @usableFromInline package var onWorkerStartHoldForTesting: ((String) -> (@Sendable () async -> Void)?)?
+    /// PROBE: awaited by a worker after `perform`, before its result enters the core.
+    @usableFromInline package var onWorkerReturnHoldForTesting: ((String) -> (@Sendable () async -> Void)?)?
+    /// PROBE: called on the actor after the worker's result entered the core (`complete`).
+    @usableFromInline package var onWorkerCompletedForTesting: ((String) -> Void)?
     /// Called in a deadline's entry right after it closed `request` with `.deadline`,
     /// before its `handleAbandoned` steps, so a test can post mail that steps in between (#954
     /// step 1, MF-2).
diff --git a/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift b/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift
index c77b284c2..77b6e64b0 100644
--- a/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/ClosedGatePendingFailureTests.swift
@@ -7,6 +7,7 @@
 
 import Foundation
 import Testing
+import SwiftStateTurns
 import SwiftStateTreeTestSupport
 @testable import SwiftStateTree
 @_spi(Diagnostics) @testable import SwiftStateTreeTransport
@@ -64,6 +65,7 @@ func makeClosedGateLand() -> LandDefinition<UntypedPayloadState> {
             unencodableResponseHandler()
             HandleAction(ClosedGateOkAction.self) {
                 state, action, ctx in
+                ProbeTrail.mark("keeper: B's action applied (handler)")
                 state.round += action.amount
                 ctx.requestSyncNow()
                 return ClosedGateOkReply(ok: true)
diff --git a/Tests/SwiftStateTreeTransportTests/ControlledSchedulingProbeTests.swift b/Tests/SwiftStateTreeTransportTests/ControlledSchedulingProbeTests.swift
new file mode 100644
index 000000000..9d90a3f3e
--- /dev/null
+++ b/Tests/SwiftStateTreeTransportTests/ControlledSchedulingProbeTests.swift
@@ -0,0 +1,317 @@
+// PROBE (controlled scheduling survey, 2026-12-16): never merged.
+//
+// A scheduler that holds every effect worker of the keeper's turn core at its start and at its
+// return, so the test chooses which one goes next, and treats the test's own late action as one
+// more choice. A stateless depth-first search reruns the case from a fresh land once per choice
+// sequence and records each run's outcome. The case is #1610's: A's unencodable answer fails the
+// land (noted outside a turn), and B's ordinary action arrives late; the outcome is which counter
+// dropped B. No hand-placed hold point is used.
+
+#if DEBUG
+import Foundation
+import Testing
+import SwiftStateTreeTestSupport
+@testable import SwiftStateTree
+@_spi(Diagnostics) @testable import SwiftStateTreeTransport
+import SwiftStateTurns
+
+/// Holds the keeper core's workers; the test releases them one at a time.
+final class ProbeWorkerScheduler: @unchecked Sendable {
+    struct Pending { let id: Int; let label: String; let continuation: CheckedContinuation<Void, Never> }
+
+    private let lock = NSLock()
+    private var pending: [Pending] = []
+    private var nextID = 0
+    /// Launched workers that haven't reached their start hold yet, plus released ones that
+    /// haven't reached their next hold or their completion.
+    private var inFlight = 0
+    private let changes = EventLog()
+    private(set) var trace: [String] = []
+
+    private var launches = 0
+    func launched(_ label: String) { lock.withLock { inFlight += 1; launches += 1 }; changes.append("launch") }
+    var launchCount: Int { lock.withLock { launches } }
+    func poke() { changes.append("poke") }
+
+    /// Waits until `condition` holds, re-checked at each change the scheduler sees; false when
+    /// nothing changes for `quiet` (something the scheduler doesn't see: an input queued in the
+    /// core behind a held worker launches no worker). A timer appends a tick, so the log's wait
+    /// (which ignores cancellation) ends at once; the first version cancelled it and waited 60 s.
+    static let quiet: Duration = .milliseconds(300)
+    private(set) var quietExpiries = 0
+    @discardableResult
+    func waitUntil(_ condition: () -> Bool) async -> Bool {
+        while true {
+            if condition() { return true }
+            let seen = changes.events.count
+            let tick = "tick-\(seen)-\(UInt64.random(in: 0...UInt64.max))"
+            let timer = Task { [changes] in
+                guard (try? await Task.sleep(for: Self.quiet)) != nil else { return }
+                changes.append(tick)
+            }
+            _ = await changes.waitFor { $0.count > seen }
+            timer.cancel()
+            let new = changes.events.dropFirst(seen)
+            if new.allSatisfy({ $0 == tick }) {
+                lock.withLock { quietExpiries += 1 }
+                return condition()
+            }
+        }
+    }
+
+    private func withinBound(_ bound: Duration, _ body: @escaping @Sendable () async -> Void) async -> Bool {
+        await withTaskGroup(of: Bool.self) { group in
+            group.addTask { await body(); return true }
+            group.addTask { try? await Task.sleep(for: bound); return false }
+            let first = await group.next() ?? false
+            group.cancelAll()
+            return first
+        }
+    }
+
+    var inFlightNow: Int { lock.withLock { inFlight } }
+
+    func hold(_ phase: String) -> @Sendable () async -> Void {
+        { [self] in
+            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
+                lock.withLock {
+                    nextID += 1
+                    pending.append(Pending(id: nextID, label: phase, continuation: c))
+                    inFlight -= 1
+                }
+                changes.append("hold")
+            }
+        }
+    }
+
+    func completed() { lock.withLock { inFlight -= 1 }; changes.append("completed") }
+
+    /// The pending items, in a deterministic order (label, then arrival).
+    var choices: [(id: Int, label: String)] {
+        lock.withLock { pending.sorted { ($0.label, $0.id) < ($1.label, $1.id) }.map { ($0.id, $0.label) } }
+    }
+
+    func release(_ id: Int) {
+        let item: Pending? = lock.withLock {
+            guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
+            inFlight += 1
+            return pending.remove(at: index)
+        }
+        if let item { lock.withLock { trace.append(item.label) }; item.continuation.resume() }
+    }
+
+    func noteTest(_ what: String) { lock.withLock { trace.append(what) } }
+
+    /// Releases everything still held (the run's end), repeatedly, until nothing is left.
+    func releaseAll() async {
+        for _ in 0..<200 {
+            await settle()
+            let all = choices
+            if all.isEmpty { return }
+            for item in all { release(item.id) }
+        }
+    }
+
+    /// Waits until no worker is between holds. A worker's own segment launches the next ones
+    /// synchronously (`launched` counts them before they run), so a zero is a settled point for
+    /// the workers. Not covered: edge wakes, timers and Tasks outside the core.
+    @discardableResult
+    func settle() async -> Bool {
+        await waitUntil { lock.withLock { inFlight } == 0 }
+    }
+
+    func install(on core: TurnCore<KeeperModel>) {
+        core.hooks.onWorkerLaunchedForTesting = { [self] label in launched(label) }
+        core.hooks.onWorkerStartHoldForTesting = { [self] label in hold("start " + label) }
+        core.hooks.onWorkerReturnHoldForTesting = { [self] label in hold("return " + label) }
+        core.hooks.onWorkerCompletedForTesting = { [self] _ in completed() }
+    }
+}
+
+extension LiveLandTurns {
+    func installProbeScheduler(_ scheduler: ProbeWorkerScheduler) { scheduler.install(on: core) }
+}
+
+@Suite("PROBE: controlled scheduling over the keeper's workers (#1610's case)", .serialized, .timeLimit(.minutes(10)))
+struct ControlledSchedulingProbeTests {
+    struct Outcome: Hashable, CustomStringConvertible {
+        let gateDrops: Int, intakeDrops: Int, sends: Int, closes: [UInt16]
+        var description: String { "gate+\(gateDrops) intake+\(intakeDrops) sends+\(sends) closes=\(closes)" }
+    }
+
+    /// One run: `choices[i]` is the index taken at the i-th choice point (0 past the end). Returns
+    /// the outcome, the branching factor seen at each point, and the order taken.
+    func run(_ choices: [Int]) async throws -> (Outcome, [Int], [String]) {
+        try await run { point, _ in point < choices.count ? choices[point] : 0 }
+    }
+
+    /// `choose(point, labels)`: the index taken among `labels` (the held workers, then "B").
+    func run(choose: (Int, [String]) -> Int) async throws -> (Outcome, [Int], [String]) {
+        let land = try await UntypedPayloadLand.make(makeClosedGateLand(), encoding: .json)
+        await land.adapter.waitForOutboundIdleForTesting()
+        let scheduler = ProbeWorkerScheduler()
+        let turns = try #require(land.keeper.liveTurns)
+        await turns.installProbeScheduler(scheduler)
+        let sentBefore = await land.transport.sends
+        let gateBefore = await land.adapter.framesDroppedLandFailed
+        let intakeBefore = await land.adapter.inboundDroppedForJoiningSessions
+        // A: its answer doesn't encode; the adapter closes the gate and notes the failure in the
+        // same segment, then submits it. Its own call returns without waiting for the workers.
+        // A test call runs in its own task: its reply may wait on a held worker (the turn record).
+        // It has arrived once it returned or launched a worker of the core.
+        let done = EventLog()
+        func start(_ name: String, _ body: @escaping @Sendable () async throws -> Void) async -> Task<Void, any Error> {
+            let before = scheduler.launchCount
+            let task = Task {
+                defer { done.append(name); scheduler.poke() }
+                try await body()
+            }
+            await scheduler.waitUntil { done.events.contains(name) || scheduler.launchCount > before }
+            return task
+        }
+        let a = await start("A") { try await land.sendUnencodableAction(requestID: "a") }
+        scheduler.noteTest("A")
+        var b: Task<Void, any Error>?
+        var bSent = false
+        var factors: [Int] = []
+        var point = 0
+        var stuck: String?
+        while true {
+            if !(await scheduler.settle()) {
+                stuck = "stuck: inFlight=\(scheduler.inFlightNow) held=\(scheduler.choices.map(\.label)) trace=\(scheduler.trace)"
+                break
+            }
+            let held = scheduler.choices
+            let options = held.count + (bSent ? 0 : 1)
+            if options == 0 { break }
+            factors.append(options)
+            let labels = held.map(\.label) + (bSent ? [] : ["B"])
+            let pick = min(max(choose(point, labels), 0), options - 1)
+            point += 1
+            if !bSent && pick == held.count {
+                bSent = true
+                scheduler.noteTest("B")
+                b = await start("B") { try await land.sendOkAction(requestID: "b") }
+            } else {
+                scheduler.release(held[pick].id)
+            }
+            if point > 60 { break }
+        }
+        await scheduler.releaseAll()
+        if let stuck { print("PROBE stuck run \(stuck)") }
+        // A stuck run's calls may never return: leave them, bounded.
+        let bTask = b
+        _ = await withinHangBound { _ = try? await a.value; _ = try? await bTask?.value }
+        if stuck == nil { _ = await withinHangBound { await land.keeper.waitUntilDrained() } }
+        await land.adapter.waitForOutboundIdleForTesting()
+        let outcome = stuck != nil ? Outcome(gateDrops: -1, intakeDrops: -1, sends: -1, closes: []) : Outcome(
+            gateDrops: await land.adapter.framesDroppedLandFailed - gateBefore,
+            intakeDrops: await land.adapter.inboundDroppedForJoiningSessions - intakeBefore,
+            sends: await land.transport.sends - sentBefore,
+            closes: await land.transport.closes)
+        print("PROBE run factors=\(factors) quietExpiries=\(scheduler.quietExpiries) outcome=\(outcome) trace=\(scheduler.trace)")
+        return (outcome, factors, scheduler.trace)
+    }
+
+    @Test("enumerate the orders of #1610's case by choosing the next worker or B")
+    func enumerate() async throws {
+        let clock = ContinuousClock()
+        let started = clock.now
+        var outcomes: [Outcome: [String]] = [:]
+        var runs = 0
+        // Stateless DFS over choice sequences, as Concuerror and loom do: rerun from scratch,
+        // take the next untried branch at the deepest point.
+        var stack: [[Int]] = [[]]
+        let budget = Int(ProcessInfo.processInfo.environment["PROBE_DFS_BUDGET"] ?? "") ?? 0
+        var maxFactors: [Int] = []
+        while let prefix = stack.popLast(), runs < budget {
+            let (outcome, factors, trace) = try await run(prefix)
+            runs += 1
+            if outcomes[outcome] == nil { outcomes[outcome] = trace }
+            if factors.count > maxFactors.count { maxFactors = factors }
+            // Children: at each point at or past the prefix's end, every other option.
+            for depth in stride(from: factors.count - 1, through: prefix.count, by: -1) {
+                let base = Array(prefix) + Array(repeating: 0, count: max(0, depth - prefix.count))
+                for option in 1..<max(1, factors[depth]) {
+                    stack.append(Array(base.prefix(depth)) + [option])
+                }
+            }
+        }
+        let elapsed = clock.now - started
+        print("PROBE runs=\(runs) exhausted=\(stack.isEmpty) elapsed=\(elapsed) longestBranching=\(maxFactors)")
+        for (outcome, trace) in outcomes.sorted(by: { $0.key.description < $1.key.description }) {
+            print("PROBE outcome \(outcome) first-order=\(trace)")
+        }
+        #expect(outcomes.count >= 1 || budget == 0)
+    }
+
+    /// SplitMix64: a seeded generator, so a run's order replays from its seed.
+    struct SplitMix: RandomNumberGenerator {
+        var state: UInt64
+        mutating func next() -> UInt64 {
+            state &+= 0x9E37_79B9_7F4A_7C15
+            var z = state
+            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
+            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
+            return z ^ (z >> 31)
+        }
+    }
+
+    func report(_ mode: String, _ firstHit: [Outcome: Int], _ counts: [Outcome: Int], runs: Int, elapsed: Duration) {
+        print("PROBE-\(mode) runs=\(runs) elapsed=\(elapsed)")
+        for (outcome, run) in firstHit.sorted(by: { $0.value < $1.value }) {
+            print("PROBE-\(mode) outcome \(outcome) firstAtRun=\(run) count=\(counts[outcome] ?? 0)")
+        }
+    }
+
+    @Test("the candidate's trail: random seeds 1 (sends+1) and 7 (sends+0)")
+    func candidateTrail() async throws {
+        for seed in [1, 7] {
+            print("PROBE-TRAIL ===== seed \(seed)")
+            var rng = SplitMix(state: UInt64(seed))
+            let (outcome, _, trace) = try await run { _, labels in Int.random(in: 0..<labels.count, using: &rng) }
+            print("PROBE-TRAIL ===== seed \(seed) outcome \(outcome) order=\(trace)")
+        }
+    }
+
+    @Test("seeded random order: which run first reaches each outcome")
+    func randomOrder() async throws {
+        let clock = ContinuousClock(), started = clock.now
+        var firstHit: [Outcome: Int] = [:], counts: [Outcome: Int] = [:]
+        for seed in 1...20 {
+            var rng = SplitMix(state: UInt64(seed))
+            let (outcome, _, trace) = try await run { _, labels in Int.random(in: 0..<labels.count, using: &rng) }
+            if firstHit[outcome] == nil { firstHit[outcome] = seed; print("PROBE-random seed=\(seed) new outcome \(outcome) order=\(trace)") }
+            counts[outcome, default: 0] += 1
+        }
+        report("random", firstHit, counts, runs: 20, elapsed: clock.now - started)
+    }
+
+    /// PCT (Burckhardt et al., ASPLOS 2010) over the run's actors: each label (a worker kind, or
+    /// B) gets a random priority; the highest-priority option runs; at d-1 change points, chosen
+    /// at random among the first k steps, the option about to run drops to the lowest priority.
+    @Test("PCT order, depth 1 and 2: which run first reaches each outcome")
+    func pctOrder() async throws {
+        let k = 12
+        for depth in 1...2 {
+            let clock = ContinuousClock(), started = clock.now
+            var firstHit: [Outcome: Int] = [:], counts: [Outcome: Int] = [:]
+            for seed in 1...20 {
+                var rng = SplitMix(state: UInt64(1000 * depth + seed))
+                var priority: [String: Double] = [:]
+                let changes = Set((0..<(depth - 1)).map { _ in Int.random(in: 0..<k, using: &rng) })
+                var lowest = 0.0
+                let (outcome, _, trace) = try await run { point, labels in
+                    for label in labels where priority[label] == nil { priority[label] = Double.random(in: 1...2, using: &rng) }
+                    let best = labels.indices.max { priority[labels[$0]]! < priority[labels[$1]]! }!
+                    if changes.contains(point) { lowest -= 1; priority[labels[best]] = lowest }
+                    return labels.indices.max { priority[labels[$0]]! < priority[labels[$1]]! }!
+                }
+                if firstHit[outcome] == nil { firstHit[outcome] = seed; print("PROBE-pct-d\(depth) seed=\(seed) new outcome \(outcome) order=\(trace)") }
+                counts[outcome, default: 0] += 1
+            }
+            report("pct-d\(depth)", firstHit, counts, runs: 20, elapsed: clock.now - started)
+        }
+    }
+}
+#endif
diff --git a/Tests/SwiftStateTreeTransportTests/UntypedEventPayloadTests.swift b/Tests/SwiftStateTreeTransportTests/UntypedEventPayloadTests.swift
index 8b3b453ca..b8e9cf6eb 100644
--- a/Tests/SwiftStateTreeTransportTests/UntypedEventPayloadTests.swift
+++ b/Tests/SwiftStateTreeTransportTests/UntypedEventPayloadTests.swift
@@ -11,6 +11,7 @@
 
 import Foundation
 import Testing
+import SwiftStateTurns
 import SwiftStateTreeTestSupport
 @testable import SwiftStateTree
 @_spi(Diagnostics) @testable import SwiftStateTreeTransport
@@ -79,7 +80,10 @@ actor UntypedPayloadTransport: Transport {
     func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
     func start() async throws {}
     func stop() async throws {}
-    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) { sent.append(message) }
+    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
+        sent.append(message)
+        ProbeTrail.mark("transport: sent #\(sent.count): \(String(decoding: message.prefix(120), as: UTF8.self))")
+    }
     func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
         closes.append(close.code)
     }
```
