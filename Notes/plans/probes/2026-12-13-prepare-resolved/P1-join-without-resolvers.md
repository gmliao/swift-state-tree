# P1: a join on a land with no join resolvers (throwaway test)

Run once at the commit in the `.out` header as `Tests/SwiftStateTreeTestingTests/ZZProbe1424Tests.swift` (`swift test --filter ZZProbe1424Tests`), then deleted. Source:

```swift
// Throwaway probe for the #1424 plan (P1): what a join on a land with no join resolvers costs today.
import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct ProbeJoinState: StateNodeProtocol {
    @Sync(.broadcast) var joined: [String] = []
}

@Suite("probe #1424")
struct ZZProbe1424Tests {
    @Test("P1: a join on a land with no join resolvers", arguments: [false, true])
    func joinWithoutResolvers(onJoin: Bool) async throws {
        let definition: LandDefinition<ProbeJoinState> = onJoin
            ? Land("probe-1424", using: ProbeJoinState.self) {
                Rules { OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) } }
            }
            : Land("probe-1424", using: ProbeJoinState.self) { Rules {} }
        let land = try await KeeperTestHarness(definition, initialState: ProbeJoinState(), landID: "probe-1424:\(UUID().uuidString)", hangBound: testHangBound)
        _ = await land.settle()
        let before = land.subModelRoutes.count
        _ = try await land.join("p1")
        _ = await land.settle()
        let routes = Array(land.subModelRoutes.dropFirst(before))
        let flowSteps = routes.filter { $0 == "flowStep" }.count
        let rows = land.keeper.liveTurns?.keeperBehavior.flowReads?.joinRowCount ?? -1
        let count = await land.keeper.playerCount()
        print("PROBE onJoin=\(onJoin) flowStep=\(flowSteps) joinRows=\(rows) players=\(count) routes=\(routes)")
        try await land.finish()
    }
}
```
