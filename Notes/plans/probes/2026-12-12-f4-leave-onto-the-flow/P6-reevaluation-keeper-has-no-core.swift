// Appended to Tests/SwiftStateTreeTests/ShutdownTurnTests.swift (its file-private helpers), run with
// swift test --filter probeReevaluationKeeperHasNoCore, then reverted (git checkout -- .).
// Throwaway probe (F4c X1 guard): a reevaluation keeper has no core, so no machine entry and no sub-model report.
extension ShutdownTurnTests {
    @Test("PROBE f4c: a reevaluation keeper replays a join and a leave with no core")
    func probeReevaluationKeeperHasNoCore() async throws {
        let keeper = await replayKeeper(tick: true, frames: [
            ReevaluationTickFrame(tickId: 0, actions: [], clientEvents: [], lifecycleEvents: [recordedLifecycle("join", sequence: 1, tickId: 0, player: "p1")]),
            ReevaluationTickFrame(tickId: 1, actions: [], clientEvents: [], lifecycleEvents: [recordedLifecycle("leave", sequence: 2, tickId: 1, player: "p1")]),
        ])
        await keeper.stepTickOnce()
        let joined = await keeper.playerCount()
        await keeper.stepTickOnce()
        let left = await keeper.playerCount()
        print("PROBE f4c liveTurnsIsNil=\(keeper.liveTurns == nil) playersAfterJoin=\(joined) playersAfterLeave=\(left) log=\(await keeper.currentState().log)")
        #expect(keeper.liveTurns == nil && joined == 1 && left == 0)
    }
}
