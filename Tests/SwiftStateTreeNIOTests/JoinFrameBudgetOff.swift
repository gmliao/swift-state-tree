// Tests/SwiftStateTreeNIOTests/JoinFrameBudgetOff.swift
//
// A join frame sent to a land server's router with the join budget off (#1543, #1319 §3.2.1):
// the router's own budget `.zero`, and the frame sent inside the `.zero` test-scoped override,
// which reaches the adapter the router makes. For NIO rows that send a join frame to the router
// themselves; GracefulShutdownTests' fixture joins set the same two defaults.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

/// Sends `frame` (a join) from `session` through `router` with the join budget off.
func sendJoinBudgetOff<State: StateNodeProtocol>(_ router: LandRouter<State>, _ frame: Data, from session: SessionID) async {
    await router.setJoinTimeoutForTesting(.zero)
    await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero) { await router.onMessage(frame, from: session) }
}

/// The same for a transport's delegate (the router behind it, typed as the delegate): the
/// task-local alone. It turns the router's budget off too: with no override of its own, the
/// router reads `JoinTimeoutConfig.currentBudget` inside `onMessage`, under the task-local.
func sendJoinBudgetOff(_ delegate: any TransportDelegate, _ frame: Data, from session: SessionID) async {
    await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero) { await delegate.onMessage(frame, from: session) }
}
