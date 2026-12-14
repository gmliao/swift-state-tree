// Tests/SwiftStateTreeTransportTests/JoinBudgetOffTraitTests.swift
//
// #1536: `.joinBudgetOff` reaches a routed join's budget (the router's attempt and the
// adapter's flip-wait fallback), and its override stays test-only.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@Suite("The join budget off for a test (#1536)", .timeLimit(.minutes(2)))
struct JoinBudgetOffTraitTests {
    /// Run with `JOIN_TIMEOUT_MS=1` this pins the override's reach: the routed first join builds
    /// its land inside the join, and the second join's flip is held, so without the override the
    /// 1 ms environment budget ends one of them. Under it, the held flip waits for the row.
    @Test("a routed join whose flip is held isn't timed out under .joinBudgetOff", .joinBudgetOff)
    func heldFlipOutlivesTheBudget() async throws {
        let (_, router, landManager) = try await LandRouterTests().setupRouter()
        let first = SessionID("budget-off-1"), second = SessionID("budget-off-2")
        await router.onConnect(sessionID: first, clientID: ClientID("cli-1"))
        let join1 = TransportMessage.join(
            requestID: "req-1", landType: "basic-test", landInstanceId: nil,
            playerID: "player-1", deviceID: "dev-1", metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join1), from: first)
        let landID = try #require(await router.getBoundLandID(for: first), "the routed first join wasn't bound")
        let container = try #require(await landManager.getLand(landID: landID))
        let adapter = container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await router.onConnect(sessionID: second, clientID: ClientID("cli-2"))
        let join2 = TransportMessage.join(
            requestID: "req-2", landType: "basic-test", landInstanceId: landID.instanceId,
            playerID: "player-2", deviceID: "dev-2", metadata: StateUpdateFeature.joinMetadata
        )
        await router.onMessage(try JSONEncoder().encode(join2), from: second)
        #expect(await adapter.isJoining(second), "the second join isn't parked at its held flip")
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.syncNow()
        if case .timedOut = await raceDeadline(testHangBound, { await router.waitForNoPendingFlipForTesting() }) {
            Issue.record("the released flip never ended")
        }
        #expect(await adapter.inTurnJoinFailures[.timeout] == nil, "a held join timed out under .joinBudgetOff")
        #expect(await adapter.isJoined(sessionID: second))
    }

    /// The override is set only from Tests/: in Sources it is declared and read in
    /// JoinTimeout.swift, and nowhere else names it.
    @Test("the budget override is named in Sources only where JoinTimeoutConfig declares and reads it")
    func overrideIsTestOnly() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var named: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("budgetOverrideForTesting") {
                named.append(String(file.path.dropFirst(root.path.count + 1)))
            }
        }
        #expect(named == ["Sources/SwiftStateTreeTransport/JoinTimeout.swift"], "named outside JoinTimeoutConfig: \(named)")
    }
}
