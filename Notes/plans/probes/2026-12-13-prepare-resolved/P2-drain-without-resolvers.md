# P2: a drain whose OnDestroyWhenEmpty and OnFinalize are declared with no resolvers (throwaway test)

Run once at the commit in the `.out` header as `Tests/SwiftStateTreeTestingTests/ZZProbe1424Tests.swift`, then deleted. A plain keeper, because `KeeperTestHarness` refuses `DestroyWhenEmpty` (a wall-clock timer). The routes are the core steps reported after the drain cause (`testPort.onSubModelReport`).

Reading: on `forceShutdown`, three `flowStep`s: one each for OnDestroyWhenEmpty, OnFinalize and the notify. After #1424 only the notify's remains. The `emptyTimeout` case did not drain within its 5 s bound in this probe (no handler ran; only the leave and the wait were reported), so it gives no baseline; R5 uses the stop.

```swift
// Throwaway probe for the #1424 plan (P2): a drain whose OnDestroyWhenEmpty and OnFinalize are declared with no resolvers.
import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct ProbeDrainState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

@Suite("probe #1424 P2")
struct ZZProbe1424Tests {
    @Test("P2: a drain with both destroy handlers declared and no resolvers", arguments: ["forceShutdown", "emptyTimeout"])
    func drainWithoutResolvers(cause: String) async throws {
        let definition = Land("probe-1424-drain", using: ProbeDrainState.self) {
            Rules {}
            Lifetime {
                DestroyWhenEmpty(after: .milliseconds(1)) { state, _ in state.log.append("onDestroyWhenEmpty") }
                OnFinalize { state, _ in state.log.append("onFinalize") }
            }
        }
        let routes = ProbeRoutes()
        let keeper = LandKeeper<ProbeDrainState>(definition: definition, initialState: ProbeDrainState(), landID: "probe-1424-drain:\(UUID().uuidString)") // keeper-entry: allow probe
        await keeper.awaitInitialization()
        await keeper.testPort.onSubModelReport { routes.append($0.route) }
        if cause == "forceShutdown" {
            await keeper.forceShutdown()
        } else {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow probe
            try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow probe
        }
        _ = await raceDeadline(.seconds(5)) { await keeper.waitUntilDrained() }
        let all = routes.all
        let afterJoin = cause == "forceShutdown" ? all : Array(all.drop { $0 != "leave" })
        let flowSteps = afterJoin.filter { $0 == "flowStep" }.count
        let log = await keeper.currentState().log
        print("PROBE cause=\(cause) flowStepsFromTheDrainCause=\(flowSteps) log=\(log) routes=\(afterJoin)")
    }
}

private final class ProbeRoutes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ v: String) { lock.withLock { values.append(v) } }
    var all: [String] { lock.withLock { values } }
}
```
