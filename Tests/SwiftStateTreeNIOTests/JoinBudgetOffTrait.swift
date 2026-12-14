// Tests/SwiftStateTreeNIOTests/JoinBudgetOffTrait.swift
//
// `.joinBudgetOff`: runs a test, or every test of a suite, with the join budget off (#1536).
// A routed join builds its land inside the join, so a test can't reach that join's budget
// before it starts, and `JOIN_TIMEOUT_MS` (default 12 s) is wall-clock time. A test whose
// subject isn't the budget then fails only on a runner that stalls past it. A test that sets
// its own budget (the router's `setJoinTimeoutForTesting`, the adapter's
// `setJoinFlipLimitsForTesting`, or `withValue` inside) still gets it. Not for tests of the
// budget itself. Modeled on `.resolverDeadlinesOff`. The same trait is in SwiftStateTreeTransportTests.

import Testing
@testable import SwiftStateTreeTransport

struct JoinBudgetOffTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero) {
            try await function()
        }
    }
}

extension Trait where Self == JoinBudgetOffTrait {
    /// The join budget off (`JoinTimeoutConfig.budgetOverrideForTesting` set to `.zero`) for a
    /// test or every test of a suite: the router's attempt budget and the adapter's flip-wait
    /// fallback.
    static var joinBudgetOff: Self { Self() }
}
