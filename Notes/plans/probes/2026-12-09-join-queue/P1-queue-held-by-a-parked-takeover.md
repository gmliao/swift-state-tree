# P1: a routed takeover parked for a tick holds the land's membership queue

Throwaway, not for merge. It ran on main (8269369d) with the case below appended to `Tests/SwiftStateTreeTransportTests/TakeoverRetiresOldSessionTests.swift` (the file's private fixtures: `retireRouter`, `RetireConnection`, `retireJoin`). The file was restored right after the run.

The land is a tick land whose tick is stepped by hand, with an OnJoin resolver and an OnLeave. Through the router and each land's own adapter:
1. p3 joins, then p1 joins as `s-old`; each is answered after one stepped tick.
2. p1 joins again on `s-new`: a takeover. Its kick's leave needs a tick, which isn't stepped, so the keeper's join is parked (`waitForLeaveEndWaitersForTesting`).
3. While it is parked: p2 connects and joins; then p3's connection drops. The probe waits up to 2 s for each to take effect (p2 an entry in the keeper; p3 no longer a member in the adapter). The waits poll: this is a probe's measurement, not a test's wait.
4. Ticks are stepped until both joins are answered.

**Result.** Neither took effect before the tick: p2's join didn't reach the keeper and p3 stayed a member. After two ticks both joins were answered and p3 had left. The join's queue item (`performJoinQueued`) awaits the keeper's join, so the parked takeover holds the queue for every other session of the land.

## The case

```swift

// PROBE (I1 on #1097), not for merge: what a parked routed takeover does to the land's other
// membership changes.
extension TakeoverRetiresOldSessionTests {
    private func probeJoin(_ requestID: String, playerID: String) -> Data {
        try! JSONEncoder().encode(TransportMessage.join(
            requestID: requestID, landType: "retire", landInstanceId: "one",
            playerID: playerID, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
    }

    /// Up to 2 s for `condition`; a probe's wait, not a test's.
    private func probeReached(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    @Test("PROBE I1: while a routed takeover waits for the leave's tick, another player's join and a third player's disconnect")
    func probeI1QueueHeldByAParkedTakeover() async throws {
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(manualTick: true)
        // p3 joins first, then p1 as "s-old"; each needs a tick for its OnJoin.
        let third = SessionID("s-third"), old = SessionID("s-old"), new = SessionID("s-new"), other = SessionID("s-other")
        await transport.handleConnection(sessionID: third, connection: RetireConnection("third", log), authInfo: AuthenticatedInfo(playerID: "p3"))
        await transport.handleIncomingMessage(sessionID: third, data: probeJoin("join-third", playerID: "p3"))
        let landID = try #require(await router.getBoundLandID(for: third))
        let container = try #require(await manager.getLand(landID: landID))
        let keeper = container.keeper
        await keeper.stepTickOnce()
        try #require(await log.waitFor("third join ok"))
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        await keeper.stepTickOnce()
        try #require(await log.waitFor("old join ok"))
        // The takeover of p1, parked behind the kick's leave (no tick is stepped).
        await transport.handleConnection(sessionID: new, connection: RetireConnection("new", log), authInfo: retireToken)
        let takeover = Task { await transport.handleIncomingMessage(sessionID: new, data: retireJoin("join-new")) }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) })
        print("probe-i1: parked: keeper players \(await keeper.playerCount()) (p3 only expected: 1)")

        // Another player's join while the takeover is parked.
        await transport.handleConnection(sessionID: other, connection: RetireConnection("other", log), authInfo: AuthenticatedInfo(playerID: "p2"))
        let otherJoin = Task { await transport.handleIncomingMessage(sessionID: other, data: probeJoin("join-other", playerID: "p2")) }
        let otherReached = await probeReached { await keeper.playerCount() == 2 }
        print("probe-i1: p2's join reached the keeper within 2 s, before any tick: \(otherReached)")

        // A joined player's disconnect while the takeover is parked.
        await transport.handleDisconnection(sessionID: third)
        let thirdLeft = await probeReached { await container.transportAdapter.membershipSessionIDs(for: PlayerID("p3")).isEmpty }
        print("probe-i1: p3's disconnect ended its membership within 2 s, before any tick: \(thirdLeft)")
        print("probe-i1: before the tick: keeper players \(await keeper.playerCount()), leave-end waiters of p1 \(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")))")

        var ticks = 0
        while ticks < 5 {
            await keeper.stepTickOnce()
            ticks += 1
            if await probeReached({ log.events.contains("new join ok") && log.events.contains("other join ok") }) { break }
        }
        await takeover.value
        await otherJoin.value
        print("probe-i1: after \(ticks) tick(s): keeper players \(await keeper.playerCount()), p3 member \(await !container.transportAdapter.membershipSessionIDs(for: PlayerID("p3")).isEmpty), log \(log.events.filter { $0.contains("join") })")
        await keeper.forceShutdown()
    }
}
```
