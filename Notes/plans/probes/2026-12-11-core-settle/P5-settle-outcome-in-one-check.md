# P5–P8: rev 1's settle (one check, parks by identity, intake, the reply gap) (#1154)

A throwaway diff on `e8aeb23d`, run on macOS (dev Mac, Swift 6.4.2, debug), not for merge. One
prototype serves P5–P8; this file holds the diff, and each probe's `.md` names its test.

The prototype:
- `SwiftStateTurns/SettleWaiter.swift`: a settle waiter of its own (`settleWaiters`), beside the
  quiescence waiters, which are unchanged. Its check returns the whole answer in one read (nil
  keeps it waiting). `TurnSettleView` gives the check the machine, the live keys, the untracked
  count, and the parked workers. Workers park by identity (`TurnParkKey.filing` for a flow
  request's worker, `.untracked` for a run) and are retired before they resume.
  `releaseOwner` is sticky, so a park that comes after it returns at once.
- Wakes: each segment's end, an untracked nil return, each park and release, and `leaveStep`
  for a step that left `rt.dirty` false (a waiter-only re-check, no segment).
- `LiveLandTurns.settleForProbe`, the keeper's check: `.ended` if `.land` isn't live, `.frozen`
  if `debugFrozen`, then `.settled` when no input drain is scheduled, no sync work is
  requested, no untracked effect is unparked, no flow request in flight is unparked (by
  filing), and no teardown is pending.
- `KeeperHarnessSeams.resolverPark(kind, key)`: the flow's merged resolver run passes
  `.filing(seam.filing)`.
- Tests: `Tests/SwiftStateTreeTestingTests/SettleR1ProbeTests.swift`, on the harness's
  `rigLand`/`rigInitLand`.

Commands: `swift build --build-tests`, then `swift test --skip-build --filter
"SettleR1ProbeTests|KeeperTestHarnessTests|UntrackedEffectCountTests"`.

```diff
diff --git a/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift b/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
index 81de946c..96585b21 100644
--- a/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
+++ b/Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
@@ -185,6 +185,9 @@ package struct KeeperHarnessSeams: Sendable {
     /// Whether initialization, join, leave and action resolver runs take no deadline. A harness-built land is
     /// never settled with a wall-clock deadline armed under a run a test holds or gates.
     package var resolverDeadlinesOff = false
+    /// PROBE #1154 rev 1: awaited by a resolver run before it starts, with the worker's park
+    /// identity (a flow's filing, or an untracked run).
+    package var resolverPark: (@Sendable (KeeperResolverRunKind, TurnParkKey) async -> Void)?
 
     package init(resolverHold: (@Sendable (KeeperResolverRunKind) async -> Void)? = nil, resolverDeadlinesOff: Bool = false) {
         self.resolverHold = resolverHold
@@ -547,7 +550,7 @@ actor LiveLandTurns: TurnActor {
             if call.definition == behavior.joinFlowIndex, call.link == behavior.joinLandEndAnswers?.links["resolve"] {
                 // The join flow's merged resolvers (#954 5c, F1 seam a): a harness holds them as
                 // CanJoin's run, the group's deadline kind (F-d).
-                result = .flowStep(.result(seam, await harnessRun(.canJoin) { await self.flowRun(seam, call, behavior: behavior) }))
+                result = .flowStep(.result(seam, await harnessRun(.canJoin, key: .filing(seam.filing)) { await self.flowRun(seam, call, behavior: behavior) }))
             } else {
                 result = .flowStep(.result(seam, await flowRun(seam, call, behavior: behavior)))
             }
@@ -721,9 +724,10 @@ actor LiveLandTurns: TurnActor {
     /// A join's or a leave's resolver run, through an attached test harness's seams (#1136): its
     /// hold first, then the run, with resolver deadlines off when the harness asked. One atomic
     /// load when no harness is attached.
-    private nonisolated func harnessRun<T: Sendable>(_ kind: KeeperResolverRunKind, _ run: @Sendable () async -> T) async -> T {
+    private nonisolated func harnessRun<T: Sendable>(_ kind: KeeperResolverRunKind, key: TurnParkKey? = nil, _ run: @Sendable () async -> T) async -> T {
         guard let harness = keeperHolds.harness else { return await run() }
         if let hold = harness.resolverHold { await hold(kind) }
+        if let park = harness.resolverPark { await park(kind, key ?? .untracked(Self.nextProbeRun.add(1, ordering: .relaxed).newValue)) }
         return await Self.withResolverDeadlines(off: harness.resolverDeadlinesOff, run)
     }
 
@@ -738,6 +742,29 @@ actor LiveLandTurns: TurnActor {
         }
     }
 
+    /// PROBE #1154 rev 1: untracked run numbers for the park identity.
+    static let nextProbeRun = Atomic<UInt64>(0)
+
+    /// PROBE #1154 rev 1: the join flows' requests in flight.
+    func flowsInFlightForProbe() -> Int { core.read { $0.flows.inFlight.count } }
+
+    /// PROBE #1154 rev 1: called where a settle wait registers.
+    func setSettleRegisteredHookForProbe(_ hook: (@Sendable () -> Void)?) { core.hooks.onQuiescenceRegistrationForTesting = hook }
+
+    /// PROBE #1154 rev 1: the keeper's settle as one check, terminal outcomes first.
+    func settleForProbe() async -> KeeperSettleOutcome? {
+        await waitForSettle { view -> KeeperSettleOutcome? in
+            if !view.isLive(.land) { return .ended }
+            let m = view.machine
+            if m.debugFrozen { return .frozen }
+            let flowsUnparked = m.flows.inFlight.values.filter { !view.isParked(.filing($0.filing)) }.count
+            let untracked = view.untrackedEffects - view.parkedUntracked
+            let teardownPending = m.drainRequested && m.drainPhase == .notStarted
+            guard !m.inputDrainScheduled, m.requestedSyncWork == 0, untracked == 0, flowsUnparked == 0, !teardownPending else { return nil }
+            return .settled
+        }
+    }
+
     func flush(_ outputs: consuming [KeeperOutput]) {
         let outputs = Array(outputs)
         hooks?.noteFlush(outputs)
diff --git a/Sources/SwiftStateTurns/SettleWaiter.swift b/Sources/SwiftStateTurns/SettleWaiter.swift
new file mode 100644
index 00000000..29052de1
--- /dev/null
+++ b/Sources/SwiftStateTurns/SettleWaiter.swift
@@ -0,0 +1,121 @@
+// PROBE #1154 rev 1 (throwaway, not for merge): a settle waiter of its own, beside the
+// quiescence waiters (whose public semantics stay as they are), and workers parked on a test
+// gate by identity.
+
+/// What a parked worker is: a tracked request's worker named by the machine's own identity for
+/// it (a flow's filing), or an untracked effect's run.
+@usableFromInline package enum TurnParkKey: Hashable, Sendable {
+    case filing(UInt64)
+    case untracked(UInt64)
+}
+
+/// What a settle check reads: the machine, the core's live keys, the untracked effects in
+/// flight and the parked workers.
+@usableFromInline package struct TurnSettleView<M: TurnMachine> {
+    @usableFromInline let core: TurnCore<M>
+    @usableFromInline init(core: TurnCore<M>) { self.core = core }
+    package var machine: M { core.machine }
+    package func isLive(_ key: M.Key) -> Bool { core.rt.live[key] != nil }
+    package var untrackedEffects: Int { core.rt.untrackedEffects }
+    package var parkedUntracked: Int { core.parkedUntrackedCount }
+    package func isParked(_ key: TurnParkKey) -> Bool { core.parked[key] != nil }
+}
+
+/// A settle caller: its check decides the whole answer in one read (nil: keep waiting).
+@usableFromInline
+struct SettleWaiter<M: TurnMachine> {
+    /// Answers the caller and returns true when the check has an answer.
+    @usableFromInline let tryAnswer: (TurnSettleView<M>) -> Bool
+    @usableFromInline let cancel: () -> Void
+}
+
+extension TurnCore {
+    /// Re-checks every settle waiter, in registration order.
+    @usableFromInline func checkSettleWaiters() {
+        if settleWaiters.isEmpty { return }
+        let view = TurnSettleView(core: self)
+        for id in settleWaiters.keys.sorted() {
+            if let waiter = settleWaiters[id], waiter.tryAnswer(view) { settleWaiters.removeValue(forKey: id) }
+        }
+    }
+}
+
+extension TurnActor {
+    /// A settle wait: `check` decides the answer in one read (terminal outcomes first, then the
+    /// counts); nil keeps waiting. Re-checked at each segment's end, at a step that changed only
+    /// the model, at an untracked worker's nil return and at each park and release. Nil when the
+    /// caller is cancelled.
+    package func waitForSettle<O: Sendable>(_ check: @escaping (TurnSettleView<M>) -> O?) async -> O? {
+        let core = self.core
+        if let answer = check(TurnSettleView(core: core)) { return answer }
+        core.nextQuiescenceWaiter &+= 1
+        let id = core.nextQuiescenceWaiter
+        return await withTaskCancellationHandler {
+            await withCheckedContinuation { (continuation: CheckedContinuation<O?, Never>) in
+                self.registerSettle(id, check, continuation)
+            }
+        } onCancel: {
+            Task { await self.settleCancelled(id) }
+        }
+    }
+
+    func registerSettle<O: Sendable>(_ id: UInt64, _ check: @escaping (TurnSettleView<M>) -> O?, _ continuation: CheckedContinuation<O?, Never>) {
+        let core = self.core
+        if Task.isCancelled { continuation.resume(returning: nil); return }
+        if let answer = check(TurnSettleView(core: core)) { continuation.resume(returning: answer); return }
+        core.hooks.onQuiescenceRegistrationForTesting?()
+        core.settleWaiters[id] = SettleWaiter(
+            tryAnswer: { view in
+                guard let answer = check(view) else { return false }
+                continuation.resume(returning: answer)
+                return true
+            },
+            cancel: { continuation.resume(returning: nil) })
+    }
+
+    func settleCancelled(_ id: UInt64) {
+        core.settleWaiters.removeValue(forKey: id)?.cancel()
+    }
+
+    /// Parks a worker on a test gate, in one entry: the park, the waiters' re-check and the
+    /// continuation. `owner`: the gate's owner; a park for an owner already released returns
+    /// at once (a dropped harness's late enrolment).
+    package func parkWorker(_ key: TurnParkKey, owner: UInt64) async {
+        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
+            self.registerPark(key, owner: owner, continuation)
+        }
+    }
+
+    func registerPark(_ key: TurnParkKey, owner: UInt64, _ continuation: CheckedContinuation<Void, Never>) {
+        let core = self.core
+        if core.releasedOwners.contains(owner) || core.releasedBeforePark.remove(key) != nil {
+            continuation.resume()
+            return
+        }
+        core.parked[key] = (owner, continuation)
+        if case .untracked = key { core.parkedUntrackedCount += 1 }
+        core.checkSettleWaiters()
+    }
+
+    /// Retires the park, then resumes the worker, in one entry.
+    package func releaseParked(_ key: TurnParkKey) {
+        let core = self.core
+        guard let (_, continuation) = core.parked.removeValue(forKey: key) else {
+            core.releasedBeforePark.insert(key)
+            return
+        }
+        if case .untracked = key { core.parkedUntrackedCount -= 1 }
+        continuation.resume()
+        core.checkSettleWaiters()
+    }
+
+    /// Releases every worker `owner` parked, and every one it parks later (sticky).
+    package func releaseOwner(_ owner: UInt64) {
+        let core = self.core
+        core.releasedOwners.insert(owner)
+        for key in core.parked.filter({ $0.value.owner == owner }).keys.sorted(by: { "\($0)" < "\($1)" }) { releaseParked(key) }
+    }
+
+    package var parkedForTesting: Int { core.parked.count }
+    package var settleWaitersForTesting: Int { core.settleWaiters.count }
+}
diff --git a/Sources/SwiftStateTurns/TurnActor.swift b/Sources/SwiftStateTurns/TurnActor.swift
index 78965008..96593a84 100644
--- a/Sources/SwiftStateTurns/TurnActor.swift
+++ b/Sources/SwiftStateTurns/TurnActor.swift
@@ -478,6 +478,7 @@ extension TurnActor {
                 if id == nil { untrackedEffectReturned() }
                 core.onDiagnostic?(.idleCompletion)
                 if id == nil, !core.quiescenceWaiters.isEmpty { settleQuiescence() }
+                if id == nil { core.checkSettleWaiters() }
                 return
             }
             beginEntry()
@@ -1089,6 +1090,7 @@ extension TurnActor {
         // Checked here, not in the call: an empty check inline costs a load, a call per segment
         // costs the whole frame.
         if !core.quiescenceWaiters.isEmpty { settleQuiescence() }
+        core.checkSettleWaiters()
         // A replay's served `now` ends with the segment it stands for.
         if TurnCore<M>.usesMailbox { core.productsNow = nil }
         core.rt.dirty = false
diff --git a/Sources/SwiftStateTurns/TurnCore.swift b/Sources/SwiftStateTurns/TurnCore.swift
index 53327b82..c36936e5 100644
--- a/Sources/SwiftStateTurns/TurnCore.swift
+++ b/Sources/SwiftStateTurns/TurnCore.swift
@@ -327,6 +327,12 @@ public final class TurnCore<M: TurnMachine> {
     @exclusivity(unchecked)
     #endif
     @usableFromInline var nextQuiescenceWaiter: UInt64 = 0
+    /// PROBE #1154 rev 1: settle waiters, parked workers by identity, owners released.
+    @usableFromInline var settleWaiters: [UInt64: SettleWaiter<M>] = [:]
+    @usableFromInline var parked: [TurnParkKey: (owner: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]
+    @usableFromInline var parkedUntrackedCount = 0
+    @usableFromInline var releasedOwners: Set<UInt64> = []
+    @usableFromInline var releasedBeforePark: Set<TurnParkKey> = []
     /// Tests: how many quiescence waiters are registered.
     package var quiescenceWaitersForTesting: Int { quiescenceWaiters.count }
     /// How much more mail this entry may step: `mailbox.capacity` at each entry, spent by
@@ -656,6 +662,9 @@ public final class TurnCore<M: TurnMachine> {
 
     @inlinable func leaveStep() {
         borrows = 0
+        // PROBE #1154 rev 1: a step that changed only the model runs no segment; its settle
+        // waiters are re-checked here (a waiter-only re-check, no segment).
+        if !settleWaiters.isEmpty, !rt.dirty { checkSettleWaiters() }
         #if DEBUG
         stepCase = nil
         if rt.flowDeciding { flowDecidingTrap("leaving the step") }
diff --git a/Tests/SwiftStateTreeTestingTests/SettleR1ProbeTests.swift b/Tests/SwiftStateTreeTestingTests/SettleR1ProbeTests.swift
new file mode 100644
index 00000000..e60410ec
--- /dev/null
+++ b/Tests/SwiftStateTreeTestingTests/SettleR1ProbeTests.swift
@@ -0,0 +1,158 @@
+// PROBE #1154 rev 1 (throwaway, not for merge): the settle as one check with its outcome, parks
+// by worker identity, a handle-based join's intake, and the reply-fixed gap.
+
+import Foundation
+import Synchronization
+import Testing
+@testable import SwiftStateTree
+import SwiftStateTreeTestSupport
+import SwiftStateTurns
+
+/// A keeper with its loops off and a probe seam: armed kinds park by identity under owner 1;
+/// `pause`, when set, is arrived at before the park.
+private final class ProbeBox: Sendable {
+    let armed = Mutex<Set<KeeperResolverRunKind>>([])
+    let keys = Mutex<[TurnParkKey]>([])
+    let pause = Mutex<TestGate?>(nil)
+}
+
+private final class ProbeRig: Sendable {
+    let keeper: LandKeeper<RigState>
+    let box = ProbeBox()
+
+    init(_ definition: LandDefinition<RigState>) async {
+        let keeper = LandKeeper(withoutEagerInitialization: definition, optOut: KeeperEagerInitializationOptOut(), initialState: RigState(), landID: "probe:\(UUID().uuidString)")
+        self.keeper = keeper
+        let box = box
+        var seams = KeeperHarnessSeams(resolverDeadlinesOff: true)
+        seams.resolverPark = { [weak keeper] kind, key in
+            guard box.armed.withLock({ $0.contains(kind) }) else { return }
+            box.keys.withLock { $0.append(key) }
+            if let gate = box.pause.withLock({ $0 }) { await gate.arrive() }
+            await keeper?.liveTurns?.parkWorker(key, owner: 1)
+        }
+        keeper.testPort.attach(seams)
+    }
+
+    var turns: LiveLandTurns { keeper.liveTurns! }
+
+    func settle(within bound: Duration = .seconds(20)) async -> KeeperSettleOutcome {
+        let turns = turns
+        let call = Task { await turns.settleForProbe() }
+        let timer = Task { try? await safeTaskSleep(for: bound); call.cancel() }
+        defer { timer.cancel() }
+        return await call.value ?? .hung
+    }
+}
+
+@Suite("PROBE #1154 rev 1", .timeLimit(.minutes(2)))
+struct SettleR1ProbeTests {
+    @Test("P5: a freeze and an end answer a registered settle at once, with a run in flight")
+    func freezeAndEndAnswerARegisteredSettle() async throws {
+        for terminal in ["freeze", "end"] {
+            let rig = await ProbeRig(rigLand(tick: false))
+            try await rig.keeper.initialize()
+            let pause = TestGate()
+            rig.box.pause.withLock { $0 = pause }
+            rig.box.armed.withLock { $0 = [.canJoin] }
+            let join = Task { try await rig.keeper.join(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a")) }
+            defer { join.cancel(); pause.open() }
+            #expect(await pause.waitForArrivals(1), "the CanJoin run never reached its park")
+            let registered = TestGate()
+            await rig.turns.setSettleRegisteredHookForProbe { Task { await registered.arrive() } }
+            let settle = Task { await rig.settle() }
+            #expect(await registered.waitForArrivals(1), "the settle didn't register with an unparked run in flight")
+            registered.open()
+            if terminal == "freeze" {
+                #expect(await rig.keeper.debugFreeze(generation: 1, timeout: .seconds(3600)))
+            } else {
+                Task { await rig.keeper.forceShutdown() }
+            }
+            let outcome = await settle.value
+            print("P5 \(terminal): registered settle with the run unparked -> \(outcome)")
+            #expect(outcome == (terminal == "freeze" ? .frozen : .ended))
+            pause.open()
+            await rig.turns.releaseOwner(1)
+            if terminal == "freeze" { await rig.keeper.forceShutdown() }
+        }
+    }
+
+    @Test("P6: a held CanJoin flow run is credited by its filing; a supersede while it is parked leaves no false count")
+    func heldCanJoinThenSupersede() async throws {
+        let rig = await ProbeRig(rigLand(tick: false))
+        try await rig.keeper.initialize()
+        rig.box.armed.withLock { $0 = [.canJoin] }
+        let first = Task { try await rig.keeper.join(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a")) }
+        defer { first.cancel() }
+        let s1 = await rig.settle()
+        print("P6: one CanJoin parked as \(rig.box.keys.withLock { $0 }) -> \(s1)")
+        #expect(s1 == .settled)
+        let second = Task { try await rig.keeper.join(playerID: PlayerID("p1"), clientID: ClientID("b"), sessionID: SessionID("b")) }
+        defer { second.cancel() }
+        let s2 = await rig.settle()
+        let inFlight = await rig.turns.flowsInFlightForProbe()
+        print("P6: newer login of p1 while the first is parked: parks \(rig.box.keys.withLock { $0 }), flows in flight \(inFlight) -> \(s2)")
+        #expect(s2 == .settled)
+        await rig.turns.releaseOwner(1)
+        let a = await asyncResult { try await first.value }
+        let b = await asyncResult { try await second.value }
+        print("P6: after release: first \(a.isSuccess ? "joined" : "refused"), second \(b.isSuccess ? "joined" : "refused")")
+        let s3 = await rig.settle()
+        print("P6: after both answered -> \(s3)")
+        #expect(s3 == .settled)
+        #expect(await rig.turns.parkedForTesting == 0)
+        await rig.keeper.forceShutdown()
+    }
+
+    @Test("P7: a handle-based join refused before intake fires its intake, and the settle answers")
+    func handleJoinRefusedBeforeIntake() async throws {
+        let rig = await ProbeRig(rigInitLand(fails: true))
+        try? await rig.keeper.initialize()
+        let handle = rig.keeper.makeJoin(session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("a"), sessionID: SessionID("a"), services: LandServices(), admitThroughTransport: false)
+        let intake = Task { await handle.waitForIntake(); return true }
+        let fired = try await firstOrBound(intake)
+        let outcome = await asyncResult { try await handle.outcome() }
+        let settle = await rig.settle()
+        print("P7: init failed; intake fired \(fired), join \(outcome.isSuccess ? "answered" : "refused"), settle -> \(settle)")
+        #expect(fired)
+        #expect(settle == .ended || settle == .settled)
+        await rig.keeper.forceShutdown()
+    }
+
+    @Test("P8: between the keeper's reply and the caller task's own end, a settle answers settled")
+    func replyFixedGap() async throws {
+        let rig = await ProbeRig(rigLand(tick: false))
+        try await rig.keeper.initialize()
+        let afterReply = TestGate()
+        let ended = Mutex(false)
+        let call = Task {
+            _ = try await rig.keeper.join(playerID: PlayerID("p1"), clientID: ClientID("a"), sessionID: SessionID("a"))
+            await afterReply.arrive()
+            ended.withLock { $0 = true }
+        }
+        defer { afterReply.open() }
+        #expect(await afterReply.waitForArrivals(1), "the join never answered")
+        let settle = await rig.settle()
+        let endedAtSettle = ended.withLock { $0 }
+        print("P8: settle between the reply and the call's end -> \(settle); call ended at that settle: \(endedAtSettle)")
+        #expect(settle == .settled)
+        #expect(!endedAtSettle)
+        afterReply.open()
+        _ = try await call.value
+        await rig.keeper.forceShutdown()
+    }
+}
+
+private func asyncResult<T>(_ body: () async throws -> T) async -> Result<T, any Error> {
+    do { return .success(try await body()) } catch { return .failure(error) }
+}
+
+private extension Result {
+    var isSuccess: Bool { if case .success = self { true } else { false } }
+}
+
+private func firstOrBound(_ task: Task<Bool, Never>) async throws -> Bool {
+    let timer = Task { try? await safeTaskSleep(for: .seconds(20)); task.cancel() }
+    defer { timer.cancel() }
+    return await task.value
+}
```
