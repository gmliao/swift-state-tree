// Tests/SwiftStateTreeTests/LandFailureMailTests.swift
//
// #1335 F5-0: a land failure found outside a turn reaches the keeper as the core's
// `landFailure` mail, which steps the core whatever the land's tick (#999).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct FailureMailState: StateNodeProtocol {
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@PlainData
struct FailureMailOutput: ResolverOutput {
    let value: Int
}

/// Never returns, and ignores cancellation, until the test's gate opens.
@PlainData
struct FailureMailStuckResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = FailureMailOutput
    static let gate = TestGate()
    func resolve(_ deps: NoServices) async throws -> FailureMailOutput {
        await Self.gate.arrive()
        return FailureMailOutput(value: 0)
    }
}

private let mailFailure = LandFailure(kind: .syncPlan, detail: "f5-0", position: LandFailurePosition(stage: .syncPhase))

@Suite("A land failure as the core's mail (#1335 F5-0)", .timeLimit(.minutes(1)), .resolverDeadlinesOff, .serialized)
struct LandFailureMailTests {
    /// #999: on a tick land, a failure the transport reports while OnInitialize's resolvers run
    /// was queued for a tick that can't start before the initialization ends. As mail it steps
    /// the core at once: the land fails, and the join waiting for the initialization ends.
    @Test("#999: a tick land that fails during OnInitialize's resolvers ends the initialization's waiters, with the init deadline off")
    func tickLandFailureDuringInitializationEndsTheWaiters() async throws {
        defer { FailureMailStuckResolver.gate.open() }
        let definition = Land("failure-mail-999", using: FailureMailState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                OnInitialize().prepare { _, _ in FailureMailStuckResolver() } apply: { _, _, _ in }
            }
        }
        #expect(ResolverDeadline.currentInit == nil, "the init deadline is on: the timeout would end the wait")
        let keeper = LandKeeper(definition: definition, initialState: FailureMailState()) // keeper-entry: allow the tick land whose OnInitialize resolver hangs is the case under test (#999); the harness settles initialization first
        let arrivals = FailureMailStuckResolver.gate.arrivalCount
        #expect(await FailureMailStuckResolver.gate.waitForArrivals(arrivals + 1), "OnInitialize's resolver never ran")
        let ended = EventLog()
        let join = Task { () -> String in
            defer { ended.append("join") }
            do {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the join waits on the held initialization (#999)
                return "joined"
            } catch {
                return "\(type(of: error))"
            }
        }
        #expect(await keeper.waitForInitializationWaitersForTesting(1), "the join never waited for the initialization")

        keeper.notePendingFailure(mailFailure)
        await keeper.submitLandFailure(mailFailure)
        #expect(await keeper.waitForFailureForTesting(hangBound: .seconds(5)), "the failure didn't end the land during the initialization")
        guard await ended.waitFor("join") else {
            Issue.record("the join waiting for the initialization was never answered"); return
        }
        let outcome = await join.value
        #expect(outcome != "joined", "a join on a land that failed during its initialization: \(outcome)")
    }
}
