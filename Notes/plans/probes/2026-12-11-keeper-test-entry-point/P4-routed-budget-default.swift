// P4 (rev 0.3, #1543): does the routed form's default reach a routed join's flip wait, and does
// the adapter form's default hold, under JOIN_TIMEOUT_MS=1?
//
// Throwaway: copy into Tests/SwiftStateTreeTransportTests/, then run it twice:
//   JOIN_TIMEOUT_MS=1 swift test --filter P4RoutedBudgetDefault
//   swift test --skip-build --filter P4RoutedBudgetDefault
// and delete it. Output in P4-routed-budget-default.out.
//
// Rows:
// - routedDefault: the routed form's two defaults by hand (router override .zero, join frame sent
//   inside budgetOverrideForTesting.withValue(.zero)), flip held: no timeout. Expected to pass.
// - routedControl: the router override .zero only, no task-local: the adapter's fallback reads
//   JOIN_TIMEOUT_MS. Expected to time out under JOIN_TIMEOUT_MS=1. That's the control showing the
//   task-local is what reaches the router-made adapter.
// - adapterDefault: AdapterTestHarness with the form's default (setJoinFlipLimitsForTesting
//   timeout .zero) in `configure`, flip held: no timeout. Expected to pass.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@Suite("P4RoutedBudgetDefault", .timeLimit(.minutes(2)))
struct P4RoutedBudgetDefault {
    private func routedHeldJoin(taskLocal: Bool) async throws -> (timedOut: Int, joining: Bool) {
        let (_, router, manager) = try await LandRouterTests().setupRouter()
        await router.setJoinTimeoutForTesting(.zero)
        let first = SessionID("p4-1"), second = SessionID("p4-2")
        await router.onConnect(sessionID: first, clientID: ClientID("c1"))
        let send: @Sendable (Data, SessionID) async -> Void = { data, session in
            if taskLocal {
                await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero) { await router.onMessage(data, from: session) }
            } else {
                await router.onMessage(data, from: session)
            }
        }
        await send(try JSONEncoder().encode(TransportMessage.join(
            requestID: "r1", landType: "basic-test", landInstanceId: nil, playerID: "p1",
            deviceID: nil, metadata: StateUpdateFeature.joinMetadata)), first)
        let landID = try #require(await router.getBoundLandID(for: first), "the first routed join wasn't bound")
        let adapter = try #require(await manager.getLand(landID: landID)).transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await router.onConnect(sessionID: second, clientID: ClientID("c2"))
        await send(try JSONEncoder().encode(TransportMessage.join(
            requestID: "r2", landType: "basic-test", landInstanceId: landID.instanceId, playerID: "p2",
            deviceID: nil, metadata: StateUpdateFeature.joinMetadata)), second)
        // A 1 ms flip timeout has had far longer than 1 ms by now; the count is read, not awaited.
        try await Task.sleep(for: .milliseconds(200))
        let result = (await adapter.inTurnJoinFailures[.timeout] ?? 0, await adapter.isJoining(second))
        await adapter.setJoinFlipHeldForTesting(false)
        return result
    }

    @Test func routedDefault() async throws {
        let (timedOut, joining) = try await routedHeldJoin(taskLocal: true)
        print("P4 routedDefault: timeouts=\(timedOut) stillJoining=\(joining)")
        #expect(timedOut == 0)
    }

    @Test func routedControl() async throws {
        let (timedOut, joining) = try await routedHeldJoin(taskLocal: false)
        print("P4 routedControl: timeouts=\(timedOut) stillJoining=\(joining) env=\(ProcessInfo.processInfo.environment["JOIN_TIMEOUT_MS"] ?? "unset")")
    }

    @Test func adapterDefault() async throws {
        let land = try await AdapterTestHarness(
            Land("p4", using: RouterTestState.self) { Rules { OnJoin { _, _ in } } },
            initialState: RouterTestState(),
            configure: { await $0.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) })
        await land.adapter.setJoinFlipHeldForTesting(true)
        _ = land.begin(join: "p1", session: "p4-a")
        try await Task.sleep(for: .milliseconds(200))
        let timedOut = await land.adapter.inTurnJoinFailures[.timeout] ?? 0
        print("P4 adapterDefault: timeouts=\(timedOut)")
        #expect(timedOut == 0)
        await land.adapter.setJoinFlipHeldForTesting(false)
    }
}
