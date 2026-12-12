// Tests/SwiftStateTreeTestingTests/DrainSkipTests.swift
//
// #1417: the drain flow asks its worker only for what it has to do. A land with no
// OnDestroyWhenEmpty, OnFinalize or AfterFinalize and no failure has nothing to resolve for those
// links, so only the notice (always told) is a request. Each worker result comes back as a
// `flowStep` core step, which the harness counts by route.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@Suite("A drain asks its worker only for what it has to do (#1417)", .timeLimit(.minutes(5)))
struct DrainSkipTests {
    @Test("a drain with no destroy handlers and no failure files only the notice's request")
    func onlyTheNoticeIsARequest() async throws {
        let landID = "harness-rig:drain-skip:\(UUID().uuidString)"
        let land = try await KeeperTestHarness(rigLand(tick: false), initialState: RigState(), landID: landID, hangBound: testHangBound)
        await land.keeper.forceShutdown()
        _ = await land.settle()
        let results = land.subModelRoutes.filter { $0 == "flowStep" }.count
        try await land.finish()
        // The five drain links that carry a request each return one flowStep today; the notice's is the only one that has a worker to run.
        #expect(results == 1, "the drain filed \(results) requests; only the transport notice has work: \(land.subModelRoutes)")
    }
}
