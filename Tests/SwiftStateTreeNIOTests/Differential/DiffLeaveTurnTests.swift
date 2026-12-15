// Tests/SwiftStateTreeNIOTests/Differential/DiffLeaveTurnTests.swift
//
// #676: on a tickless land, a disconnect queued behind a held join runs its leave in its own input
// turn once the join returns. The row that pinned it was disconnect-during-keeper-join; since the
// join queue split (#1097, I1) that join is voided and has no leave, so the pin reads
// disconnect-at-registration, the row that still has a join followed by a leave in its own
// input turn (since #546 B3-4 D1 the join's end leaves the entry, refused at its bind by the
// transport's ledger, and the queued disconnect finds no member). A legacy sync cycle that held the keeper's sync flag while
// that turn ran moved the turn's sync phase into a sync-only turn after the cycle's `endSync`,
// so the record's output after the leave's pass read `syncOnly` instead of `tick`. The row pins
// the order with `awaitDisconnectForwards` (and a flush before the leave, against the writer's
// back-pressure). This test checks the pinned row's first output after the leave's pass (at
// the flake's index, `syncOutputs[3]`, then).
//
// Its other half held a legacy cycle over the leave's turn and checked the latch. Since #546 L2a
// an in-turn `syncNow()` is a sync-only turn, so no legacy cycle can be held there; that half is
// retired with `join-during-sync-cycle-inturn`.
//
// No test forces the pin itself: its guarantee is the chain from the forward to the leave's
// turn (the router's forward count, the adapter's membership queue, the keeper's leave awaiting
// its input turn), and the pinned check here passes whenever the leave wins.

#if DEBUG
import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
@testable import SwiftStateTreeNIO

extension DifferentialHarness {
    @Suite("Differential harness: the leave's turn (#676)", .resolverDeadlinesOff)
    struct DiffLeaveTurnTests {
        /// The cell the flake showed in.
        private let cell = DiffCell(sync: .inTurn, encoding: .messagepack, land: .tickless)
        /// B's join is pass 1, A's join pass 2, and A's leave pass 3.
        private let leavePass: Int64 = 3

        @Test("The pinned row keeps the leave's sync in its turn")
        func pinnedRowKeepsTheLeaveSyncInItsTurn() async throws {
            // The flake was the leave pass's first output (`syncOutputs[3]`): sequence 3, after
            // pass 3, `tick` then `syncOnly`. Found by its pass, not by its index, so an output
            // that a deferral moves or merges earlier in the stream (#908) doesn't hide it.
            let pinned = try #require(diffScenarios.first { $0.name == "disconnect-at-registration" })
            let result = try await runChecked(pinned, cell)
            let pinnedOutputs = try syncOutputs(result)
            // The run's back-pressure deferrals, when there were any: a deferral can move or
            // merge an output (#908).
            let diagnostics = result.diagnostics.summary.isEmpty ? "" : " (\(result.diagnostics.summary))"
            let leaveOutput = try #require(
                pinnedOutputs.first { $0.afterPass == leavePass },
                "the pinned row has no output after the leave's pass: \(pinnedOutputs)\(diagnostics)"
            )
            #expect(
                leaveOutput == SyncOutput(kind: "tick", afterPass: leavePass, sequence: 3),
                "the pinned row's first output after the leave's pass: \(leaveOutput)\(diagnostics)"
            )
        }

        /// Review's should on #1459 (A4): #676's subject was the disconnect's own queued leave.
        /// Since B3-4 the pinned row's leave is the join end's, so this variant moves the
        /// disconnect after the bind (A is registered and held before its flip): the disconnect
        /// finds a member and its queued leave runs in its own input turn, a `tick` after the
        /// leave's pass. Since #546 B3-3d 1c-2c the disconnect doesn't wait for the answer's owed
        /// sync request, so A leaves unflipped. Oracle only; it has no golden.
        @Test("A disconnect after the bind keeps its queued leave's sync in its own turn")
        func disconnectAfterBindKeepsItsLeaveInItsTurn() async throws {
            let variant = DiffScenario(
                name: "disconnect-after-registration",
                cells: .all,
                steps: witnessJoins + [
                    .connect("A", session: "s-a"),
                    // The flip held until A's end requests its sync turn (#546 B3-3d 1c-2b): the
                    // admission's step registers A, which would otherwise flip in that step.
                    .check("the flip is held") { run in await run.adapter.setJoinFlipHeldForTesting(true) },
                    .arm(.adapter(.joinAnswerStep)),
                    .startJoin("A", player: "pa"),
                    .reach(.adapter(.joinAnswerStep)),
                    .tick,
                    .check("OnJoin's drain is idle") { run in await run.keeper.waitForInputDrainIdleForTesting() },
                    .arm(.adapter(.joinSyncRequested)),
                    .release(.adapter(.joinAnswerStep)),
                    .reach(.adapter(.joinSyncRequested)),
                    .check("the flip hold lifted, A's own sync turn to flip it") { run in await run.adapter.setJoinFlipHeldForTesting(false, requestingSync: false) },
                    .check("registered, not flipped") { run in
                        try expect(await !run.adapter.admittedNotRegisteredForTesting(SessionID("s-a")), "A isn't registered at joinSyncRequested")
                        try expect(await !run.adapter.joinFlippedForTesting(attemptA1), "A1 flipped before its sync request")
                    },
                    // Since #546 B3-3d 1c-2c A's answer is no lane item: the disconnect doesn't
                    // wait for its owed sync request, and reaches its leave with A unflipped.
                    .arm(.keeper(.leave)),
                    .startDisconnect("A"),
                    .reach(.keeper(.leave)),
                    .check("the disconnect's leave doesn't wait for the answer's sync request: A1 unflipped, OnLeave not run") { run in
                        try expect(await !run.adapter.joinFlippedForTesting(attemptA1), "A1 flipped though its sync request is held")
                        try expect(await run.keeper.currentState().players.contains("pa"), "OnLeave ran before the pre-leave checkpoint")
                        try expect(await run.adapter.endedConnectionBindsRefused == 0, "the bind refused: the disconnect came before it")
                    },
                    .flushOutbound,
                    .release(.keeper(.leave)),
                    .release(.adapter(.joinSyncRequested)),
                    .awaitDisconnectForwards,
                    .awaitJoin("A"),
                    .settleDisconnects,
                    .liveCheckpoint,
                    .disconnect("B"),
                ],
                outcomes: ["join-B": .reply, "join-A": .none],
                lifecycle: ["pb": [.join, .leave], "pa": [.join, .leave]]
            )
            let result = try await runChecked(variant, cell)
            let diagnostics = result.diagnostics.summary.isEmpty ? "" : " (\(result.diagnostics.summary))"
            let outputs = try syncOutputs(result)
            let leaveOutput = try #require(outputs.first { $0.afterPass == leavePass }, "no output after the leave's pass: \(outputs)\(diagnostics)")
            #expect(leaveOutput == SyncOutput(kind: "tick", afterPass: leavePass, sequence: 3), "\(leaveOutput)\(diagnostics)")
        }

        /// One recorded sync output's turn kind and read position.
        private struct SyncOutput: Equatable, CustomStringConvertible {
            let kind: String
            let afterPass: Int64?
            let sequence: Int64?
            var description: String { "\(kind) afterPass \(afterPass.map(String.init) ?? "-") sequence \(sequence.map(String.init) ?? "-")" }
        }

        /// The record's sync outputs (tickless frame 0), in stream order.
        private func syncOutputs(_ result: DiffRunResult) throws -> [SyncOutput] {
            guard case .object(let root) = result.record.decoded,
                  case .array(let frames)? = root["frames"],
                  case .object(let frame)? = frames.first,
                  case .array(let outputs)? = frame["syncOutputs"]
            else { throw DiffRunFailure("the record has no sync outputs") }
            return try outputs.map { output in
                guard case .object(let fields) = output, case .string(let kind)? = fields["turnKind"] else {
                    throw DiffRunFailure("a sync output has no turn kind")
                }
                func integer(_ key: String) -> Int64? {
                    if case .int(let value)? = fields[key] { return value }
                    return nil
                }
                return SyncOutput(kind: kind, afterPass: integer("afterPass"), sequence: integer("sequence"))
            }
        }
    }
}
#endif
