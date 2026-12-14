// Tests/SwiftStateTreeTransportTests/JoinBudgetFormsTests.swift
//
// #1319 rev 0.3 (#1543): the two test forms turn the join budget off by default. Each row runs
// its join inside a 1 ms test-scoped budget, which stands in for `JOIN_TIMEOUT_MS=1` (the
// adapter's flip wait reads the override before the environment), and holds the join's flip.
// With the form's default the flip wait arms no timer, so the held join is never timed out.
// Without it, a 1 ms timer would fail the join while its flip is held.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct JoinBudgetFormsState: StateNodeProtocol {
    @Sync(.broadcast) var joined: [String] = []
}

private func joinBudgetFormsLand(_ id: String) -> LandDefinition<JoinBudgetFormsState> {
    Land(id, using: JoinBudgetFormsState.self) {
        Rules { OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) } }
    }
}

/// Long enough for a 1 ms flip timer to have fired, had one been armed. A run with the form's
/// default passes whatever this is: no timer is armed, so nothing can fire.
private let armedTimerWindow = Duration.milliseconds(50)

@Suite("The test forms turn the join budget off by default (#1319 §3.2, §3.2.1, #1543)", .timeLimit(.minutes(2)))
struct JoinBudgetFormsTests {
    @Test("AdapterTestHarness: a join whose flip is held isn't timed out under a 1 ms budget")
    func adapterFormDefault() async throws {
        try await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.milliseconds(1)) {
            let land = try await AdapterTestHarness(joinBudgetFormsLand("budget-adapter-form"), initialState: JoinBudgetFormsState())
            await land.adapter.setJoinFlipHeldForTesting(true)
            // The join's end reaches `.keeperJoinReturned` after its admission recorded the join, and
            // before the session is registered with the transport: an open gate observes the arrival.
            let returned = TestGate()
            returned.open()
            await land.adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await returned.arrive() })
            let call = land.begin(join: "p1", session: "s1")
            let adapter = land.adapter
            let admitted = await returned.waitForArrivals(1, within: .seconds(10))
            #expect(admitted, "the join never returned from the keeper admitted")
            #expect(await adapter.isJoining(SessionID("s1")), "the join isn't recorded at the event")
            await adapter.installHolds(nil)
            try await Task.sleep(for: armedTimerWindow) // wall-clock: gives a 1 ms flip timer, if armed, time to fire; a passing run arms none
            #expect(await land.adapter.inTurnJoinFailures[.timeout] == nil, "the held join was timed out: the form's budget isn't off")
            await land.adapter.setJoinFlipHeldForTesting(false)
            let joined = try await land.reply(of: call)
            #expect(joined?.completedInTurn == true, "the join wasn't admitted after its flip")
        }
    }

    @Test("RoutedLandHarness: a routed join whose flip is held isn't timed out under a 1 ms budget")
    func routedFormDefault() async throws {
        try await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.milliseconds(1)) {
            let routed = try await RoutedLandHarness(
                landType: "budget-routed-form",
                definition: { _ in joinBudgetFormsLand("budget-routed-form") },
                initialState: { _ in JoinBudgetFormsState() })
            #expect(await routed.routerJoinBudget == nil, "the router's budget isn't off")
            // The first join makes the land; the second's flip is held on that land's adapter.
            let landID = try #require(try await routed.join("p1", session: "s1"), "the first routed join wasn't bound")
            let adapter = try #require(await routed.manager.getLand(landID: landID)).transportAdapter
            await adapter.setJoinFlipHeldForTesting(true)
            let returned = TestGate()
            returned.open()
            await adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await returned.arrive() })
            let call = try await routed.begin(join: "p2", session: "s2", instance: landID.instanceId)
            let admitted = await returned.waitForArrivals(1, within: .seconds(10))
            #expect(admitted, "the second join never returned from the keeper admitted")
            #expect(await adapter.isJoining(SessionID("s2")), "the second join isn't recorded at the event")
            await adapter.installHolds(nil)
            try await Task.sleep(for: armedTimerWindow) // wall-clock: gives a 1 ms flip timer, if armed, time to fire; a passing run arms none
            #expect(await adapter.inTurnJoinFailures[.timeout] == nil, "the held routed join was timed out: the form's budget isn't off")
            await adapter.setJoinFlipHeldForTesting(false)
            await adapter.syncNow()
            let bound = try await routed.reply(of: call, session: "s2")
            #expect(bound == landID, "the second join wasn't bound after its flip")
        }
    }

    @Test("RoutedLandHarness refuses a join frame outside begin(join:)")
    func routedFormRefusesARawJoin() async throws {
        let routed = try await RoutedLandHarness(
            landType: "budget-routed-raw",
            definition: { _ in joinBudgetFormsLand("budget-routed-raw") },
            initialState: { _ in JoinBudgetFormsState() })
        await routed.connect("s1")
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: "r1", landType: "budget-routed-raw", landInstanceId: nil, playerID: "p1",
            deviceID: nil, metadata: StateUpdateFeature.joinMetadata))
        await #expect(throws: RoutedLandHarnessError.joinFrameOutsideBegin) { try await routed.send(frame, from: "s1") }
        #expect(await routed.boundLandID(for: "s1") == nil)
    }
}
