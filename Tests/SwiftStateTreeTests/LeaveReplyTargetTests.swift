import Foundation
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTurns
import Testing

// #546 cut 1, step 1b-1: a leave's answer goes to its `ReplyTarget`, and the core's end answers an
// input-turn wait only when no record of its input is in flight.

@StateNodeBuilder
private struct LeaveTargetState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

private func makeLeaveTargetLand() -> LandDefinition<LeaveTargetState> {
    Land("leave-target", using: LeaveTargetState.self) {
        Rules {
            // No resolvers: the leave appends in its step, then waits for its input turn.
            OnLeave { (state: inout LeaveTargetState, ctx: LandContext) in
                state.log.append("left \(ctx.playerID.rawValue)")
            }
        }
    }
}

@Suite("#546 1b-1: a leave's answer and the core's end", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct LeaveReplyTargetTests {
    private static func leave(_ keeper: LandKeeper<LeaveTargetState>, _ player: String, _ log: EventLog) -> Task<Void, Never> {
        Task {
            do {
                try await keeper.leave(playerID: PlayerID(player), clientID: ClientID("c-\(player)"), sessionID: SessionID("s-\(player)")) // keeper-entry: allow the leave waits across the core's end
                log.append("\(player) done")
            } catch {
                log.append("\(player) \(error as? LandInputRejection == .landClosed ? "landClosed" : "\(error)")")
            }
        }
    }

    /// k13's first half, with callers. p1's leave has been applied and its record is held; p2's is
    /// still pending behind it. The core's end drops p2's input and answers it, and leaves p1 to
    /// its record. Mutants in `endCore`: answer every wait left (p1 gets `landClosed` for a leave
    /// that ran); don't drop the pending inputs (p2 gets `landClosed`, and its leave runs once
    /// p1's record is taken); do neither (p2's leave runs on the ended core and is answered done).
    @Test("k13: the core's end leaves an applied leave to its record, and answers a pending one landClosed")
    func endLeavesAnAppliedLeaveToItsRecord() async throws {
        let keeper = LandKeeper<LeaveTargetState>( // keeper-entry: allow the row records turns and ends the core while a record is held, which the harness can't
                                                  definition: makeLeaveTargetLand(), initialState: LeaveTargetState(),
                                                  enableLiveStateHashRecording: true, autoStartLoops: false,
                                                  landID: "leave-target:\(UUID().uuidString)")
        await keeper.awaitInitialization()
        for player in ["p1", "p2"] {
            try await keeper.join(playerID: PlayerID(player), clientID: ClientID("c-\(player)"), sessionID: SessionID("s-\(player)")) // keeper-entry: allow the row's players, on its own keeper
        }
        let core = try #require(keeper.liveTurns)
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let answers = EventLog()
        let first = Self.leave(keeper, "p1", answers)
        try #require(await record.waitForArrivals(1), "p1's record never reached its handoff")
        let second = Self.leave(keeper, "p2", answers)
        let pending = await core.waitForSettle { view in
            view.machine.pendingItems.count == 1 && view.machine.inFlightRecordSequences.count == 1 ? true : nil
        }
        try #require(pending == true)
        #expect(await keeper.currentState().log == ["left p1"], "p1's leave ran; its record is held")

        await core.endCoreForTesting()
        #expect(await answers.waitFor("p2 landClosed"))
        #expect(answers.events == ["p2 landClosed"], "the end answered a leave that ran")
        #expect(await core.inputTurnWaitsForTesting() == 1, "p1's wait isn't in the table any more")
        record.open()
        await first.value
        await second.value
        #expect(answers.events == ["p2 landClosed", "p1 done"])
        #expect(await keeper.currentState().log == ["left p1"], "a leave answered landClosed ran")
    }
}

private extension LiveLandTurns {
    /// The callers waiting for their input's turn.
    func inputTurnWaitsForTesting() -> Int { store.withSide { side in side.coreInputReplies.waits.count } }
}
