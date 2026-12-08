# P1: a harness prototype on main, settling on the keeper's idleness

Throwaway, not for merge. `Tests/SwiftStateTreeTests/HarnessProbe.swift` (first version), plus a suite appended to `Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift`. Run: `swift build --build-tests`, then `swift test --skip-build --filter HarnessProbeTests`, 7 times (macOS arm64, debug).

## HarnessProbe.swift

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

final class KeeperTestHarness<State: StateNodeProtocol>: Sendable {
    let keeper: LandKeeper<State>
    let hasTicks: Bool
    var tag: String { hasTicks ? "tick" : "tickless" }

    init(_ definition: LandDefinition<State>, initialState: State, landID: String) {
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
        await keeper.waitForInFlightWorkForTesting()
        await keeper.waitForInputDrainIdleForTesting()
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
                print("harness[\(tag)]: \(call.label) answered after \(stepped) tick(s)")
                return try await call.task.value
            }
            guard hasTicks else {
                // The prototype can't tell "not arrived yet" from "stuck" on main: it waits.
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
        let call = begin("join(\(player) as \(client))") { keeper in
            try await keeper.join(
                session: PlayerSession(playerID: player), clientID: ClientID(client),
                sessionID: SessionID(client), services: LandServices()
            )
        }
        return try await reply(of: call, within: bound)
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
                print("harness[\(tag)]: \(what) held after \(stepped) tick(s)")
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
index 37b96e5d..0a27385c 100644
--- a/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
+++ b/Tests/SwiftStateTreeTests/TakeoverHandoffTests.swift
@@ -163,3 +163,35 @@ struct TakeoverHandoffTests {
         #expect(await keeper.currentState().loaded == ["p1:a=none", "p1:b=saved-by-a"])
     }
 }
+
+// PROBE #1136 (not for merge): `rejoinReadsTheOldSessionsSave` through the harness prototype.
+@Suite("PROBE harness drives the takeover handoff", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
+struct HarnessProbeTests {
+    @Test("the same body on a tickless and a tick land", arguments: [false, true])
+    func handoff(tick: Bool) async throws {
+        let landID = "harness-probe:\(tick ? "tick" : "tickless"):\(UUID().uuidString)"
+        let land = KeeperTestHarness(makeHandoffDefinition(tick: tick), initialState: HandoffState(), landID: landID)
+        let store = HandoffStores.store(for: landID)
+        defer { store.gate.open() }
+
+        _ = try await land.join("p1", client: "a")
+        try await land.advanceUntil("p1:a loaded", within: .ticks(2)) { $0.loaded == ["p1:a=none"] }
+
+        let rejoin = land.begin("join(p1 as b)") { keeper in
+            try await keeper.join(session: PlayerSession(playerID: "p1"), clientID: ClientID("b"), sessionID: SessionID("b"), services: LandServices())
+        }
+        #expect(await store.gate.waitForArrivals(1))
+        #expect(await land.keeper.playerCount() == 0)
+        store.gate.open()
+        _ = try await land.reply(of: rejoin, within: .ticks(4))
+        try await land.advanceUntil("p1:b loaded", within: .ticks(2)) { $0.loaded.count == 2 }
+        #expect(await land.state.loaded == ["p1:a=none", "p1:b=saved-by-a"])
+
+        do {
+            try await land.advanceUntil("a third load", within: .ticks(3)) { $0.loaded.count == 3 }
+            Issue.record("the bound never ran out")
+        } catch {
+            print("harness[\(land.tag)]: bound message: \(error)")
+        }
+    }
+}
```
