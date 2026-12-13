// Tests/SwiftStateTreeTests/HarnessSettleFailureMailTests.swift
//
// A harness settle and a land failure's mail still in the core's mailbox (#1105, from #1431).

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTurns

// The edge-wake seam is called in debug builds only, so the suite exists only there: a
// release-built row would get no hold and its wait would never open (#1112 r2).
#if DEBUG
@Suite("Harness settle: a land failure's untaken mail")
struct HarnessSettleFailureMailTests {
    private let p1 = PlayerID("p1")
    private let c1 = ClientID("c1")
    private let s1 = SessionID("s1")

    @Test("Settle doesn't answer settled while a submitted land failure's mail waits untaken in the mailbox")
    func settleWaitsForTheFailureMail() async throws {
        // The harness's own port is what this row pins, so it builds the keeper raw: a harness
        // would settle around the held wake itself.
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, landID: "settle-failure-mail") // keeper-entry: allow the harness's settle port is the subject (#1105)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) // keeper-entry: allow the harness's settle port is the subject (#1105)
        let core = try #require(keeper.liveTurns)
        // The post's wake is held, so no entry takes the mail on its own. A settle that registers
        // as a waiter (it waits) lets the wake go; one that answers at once never does.
        let edge = TestGate()
        await installHolds(core, edge: edge)
        defer { edge.open() }
        await keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "settle-mail", position: LandFailurePosition(stage: .syncPhase)))
        #expect(await edge.waitForArrivals(1), "the post scheduled no wake")
        let outcome = await keeper.testPort.settle(within: testHangBound)
        #expect(outcome != .hung, "settle never answered: the held wake was never let go")
        let failedAtAnswer = keeper.failure != nil
        let mailLeft = await mailboxIsEmpty(core) == false
        #expect(!(outcome == .settled && mailLeft), "settle answered settled with the failure's mail untaken")
        #expect(outcome != .settled || failedAtAnswer, "settle answered settled before the submitted failure applied: \(outcome)")
        edge.open()
        #expect(await keeper.waitForFailureForTesting(), "the submitted failure was never applied")
        await keeper.forceShutdown()
    }

    private func installHolds(_ core: isolated LiveLandTurns, edge: TestGate) {
        core.core.hooks.onEdgeWakeHoldForTesting = { { await edge.arrive() } }
        core.core.hooks.onQuiescenceRegistrationForTesting = { edge.open() }
    }

    private func mailboxIsEmpty(_ core: isolated LiveLandTurns) -> Bool {
        core.mailbox?.isEmpty ?? true
    }
}
#endif
