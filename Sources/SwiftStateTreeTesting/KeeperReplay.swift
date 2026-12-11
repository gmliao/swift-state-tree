// Sources/SwiftStateTreeTesting/KeeperReplay.swift
//
// A replay in a test (#1319 §3.3): a reevaluation keeper over a record, stepped through every
// tick the record holds. On the join flow a tick land's join commits at its own tick (#954 5c),
// so a record holds one tick more than a test's own steps; the record, not the test, says how
// many. A reevaluation keeper has no turn core until #612, so this drives the existing engine:
// no settle, and one bound on the whole replay.

import Foundation
import Synchronization
import SwiftStateTree
import SwiftStateTurnsTesting

/// Replays records in tests. `replay(record:)` builds the reevaluation keeper; `step(_:through:)`
/// steps one a test built itself (with a logger, which this module doesn't import).
package enum KeeperReplay {
    /// A reevaluation keeper over `record`, stepped through every tick it holds but the last
    /// `leaving` (a test that checks the state between its own last ticks steps them itself).
    /// Throws a `HarnessFailure` when the ticks don't all step within `hangBound`.
    package static func replay<State: StateNodeProtocol>(
        _ definition: LandDefinition<State>,
        initialState: State,
        record: any ReevaluationSource,
        payloadDecoders: RecordPayloadDecoders = .jsonOnly,
        sink: (any ReevaluationSink)? = nil,
        services: LandServices = LandServices(),
        landID: String? = nil,
        leaving: Int64 = 0,
        hangBound: Duration = TurnDriver.hangBound
    ) async throws -> LandKeeper<State> {
        let keeper = LandKeeper(
            reevaluating: definition, initialState: initialState, source: record, payloadDecoders: payloadDecoders,
            sink: sink, services: services, landID: landID)
        try await step(keeper, through: record, leaving: leaving, hangBound: hangBound)
        return keeper
    }

    /// Steps `keeper`, a reevaluation keeper over `record`, through every tick the record holds
    /// but the last `leaving`. Throws a `HarnessFailure` naming how far it got when the ticks
    /// don't all step within `hangBound`.
    package static func step<State: StateNodeProtocol>(
        _ keeper: LandKeeper<State>, through record: any ReevaluationSource, leaving: Int64 = 0,
        hangBound: Duration = TurnDriver.hangBound
    ) async throws {
        let count = try await record.getMaxTickId() + 1 - leaving
        guard count > 0 else { return }
        let stepped = Atomic<Int64>(0)
        let done = HarnessGate()
        let task = Task {
            for _ in 0 ..< count {
                await keeper.stepTickOnce()
                stepped.add(1, ordering: .relaxed)
            }
            done.open()
        }
        guard await done.wait(giveUp: { try? await safeTaskSleep(for: hangBound) }) else {
            task.cancel()
            throw HarnessFailure("replay: \(stepped.load(ordering: .relaxed)) of \(count) recorded tick(s) stepped within \(hangBound)")
        }
    }
}
