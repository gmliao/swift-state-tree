// Tests/SwiftStateTreeTests/ReplayRecordedTicks.swift
//
// Steps a replaying keeper by its record, not by a fixed count: on the join flow a tick land's
// join commits at its own tick (#954 5c), so a record holds one tick more than a test's own.
// A thin wrapper over the harness module's `KeeperReplay.step(_:through:leaving:)` (#1319 §3.3),
// which bounds the replay; M2 moves its callers to `KeeperReplay.replay(…record:)`, then it goes.

@testable import SwiftStateTree
import SwiftStateTreeTesting

/// Steps `replay` through every tick its record holds, ticks 0 through the record's last, but
/// `leaving` ticks: a test that checks the replayed state between its own last ticks leaves
/// them and steps them itself.
func stepRecordedTicks<State: StateNodeProtocol>(
    _ replay: LandKeeper<State>, _ source: any ReevaluationSource, leaving: Int64 = 0
) async throws {
    try await KeeperReplay.step(replay, through: source, leaving: leaving)
}
