// Probe P4 for #1291's plan rev 1 (Review's must-fix: the release against the deadline): run once as a throwaway
// test on branch probe/1291-lane-deadline (bc7302a46796573de01030fc47eb895eef0d3c1a), never merged. Adds to P1-P3's branch: HeldTurnClock.move(to:)
// (moves now, wakes no sleeper) and a count of the core's .staleTimer diagnostics. The diff below, then the test.
//
// diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
// index 1782601b3..348db1543 100644
// --- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
// +++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
// @@ -1129,6 +1129,9 @@ package actor TransportAdapter: TransportDelegate {
//              mailboxCapacity: LandTurnCoreLimits.queueLimit
//          )
//          self.mailbox = core.mailbox
// +        // PROBE #1291: count the core's stale timer wakes (a barrier timeout whose wait ended).
// +        let staleTimers = staleTimersForProbe
// +        core.onDiagnostic = { if $0 == .staleTimer { staleTimers.count.withLock { $0 += 1 } } }
//          self.authenticatesPlayers = authenticatesPlayers
//          self.transport = transport
//          // A capability, read once: a custom transport's getter is user code, which the sync
// @@ -1752,6 +1755,8 @@ package actor TransportAdapter: TransportDelegate {
//      private var pendingRegistrations: [UInt64: PendingRegistration] = [:]
//      /// PROBE #1291: the register chain's last failure, as `registerSession` caught it.
//      package var lastRegisterChainErrorForProbe: String?
// +    /// PROBE #1291: the core's stale timer wakes.
// +    package nonisolated let staleTimersForProbe = ProbeCounter1291()
//      /// PROBE #1291: pending registrations left.
//      package var pendingRegistrationCountForProbe: Int { pendingRegistrations.count }
//      /// The last registration key minted (`pendingRegistrations`); actor-local, a rendezvous only.
// @@ -7886,3 +7891,8 @@ extension TransportAdapter {
//      }
//  }
//  
// +
// +/// PROBE #1291: a counter the core's diagnostics hook can capture.
// +package final class ProbeCounter1291: Sendable {
// +    package let count = Mutex<Int>(0)
// +}
// diff --git a/Tests/SwiftStateTreeTestSupport/HeldTurnClock.swift b/Tests/SwiftStateTreeTestSupport/HeldTurnClock.swift
// index f6b609370..aeb467915 100644
// --- a/Tests/SwiftStateTreeTestSupport/HeldTurnClock.swift
// +++ b/Tests/SwiftStateTreeTestSupport/HeldTurnClock.swift
// @@ -60,6 +60,11 @@ package final class HeldTurnClock: TurnClock, @unchecked Sendable {
//          }
//      }
//  
// +    /// PROBE #1291: moves `now` to `instant` and wakes nothing: a deadline is due, undelivered.
// +    package func move(to instant: TurnInstant) {
// +        lock.withLock { current = instant }
// +    }
// +
//      /// Moves `now` to `instant` and wakes the sleeps it reached.
//      package func advance(to instant: TurnInstant) {
//          let woken: [CheckedContinuation<Void, Never>] = lock.withLock {

    /// P4: the grant against the timer. The release step hands the lane and queues the resume;
    /// run it under a due, undelivered deadline (the clock moved, its sleeper not woken), then
    /// deliver the deadline. And the other order: the deadline delivered before the release.
    @Test("P4: release first under a due deadline, and deadline first")
    func grantAgainstTimer() async throws {
        for releaseFirst in [true, false] {
            let clock = HeldTurnClock()
            let f = await RegisterSessionFixture(clock: clock)
            try await f.libraryJoin(s1, c1, as: PlayerID("p1"))
            let leaveGate = TestGate()
            await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
            let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
            let readGate = TestGate()
            adapterHolds.on(.registrationAfterKeeperRead) { await readGate.arrive() }
            let queued = await f.queuedSignal(on: adapterHolds)
            let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
            #expect(await leaveGate.waitForArrivals(1))
            let start = clock.now
            await f.adapter.onConnect(sessionID: s3, clientID: c3)
            let registration = Task { await f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: PlayerID("p3"), authInfo: nil, connectionGeneration: nil) }
            #expect(await queued.waitForArrivals(2))
            #expect(await clock.waitForSleep(until: start + .seconds(5)))
            let tag = releaseFirst ? "release-first" : "deadline-first"
            if releaseFirst {
                clock.move(to: start + .seconds(5))
                leaveGate.open()
                let read = await readGate.waitForArrivals(1, within: .seconds(5))
                let lanes = await f.adapter.membershipLanesForTesting()
                print("PROBE P4 \(tag): read reached under the due deadline=\(read) land owner=\(String(describing: lanes.land.owner)) s3 owner=\(String(describing: lanes.sessions[s3]?.owner))")
                let staleBefore = f.adapter.staleTimersForProbe.count.withLock { $0 }
                clock.advance(to: start + .seconds(5))
                // The stale wake is its own actor entry; the probe waits for its count (bounded).
                var staleAfter = staleBefore
                for _ in 0..<2000 where staleAfter == staleBefore {
                    try await Task.sleep(for: .milliseconds(1))
                    staleAfter = f.adapter.staleTimersForProbe.count.withLock { $0 }
                }
                print("PROBE P4 \(tag): stale timer wakes +\(staleAfter - staleBefore) after delivering the deadline")
                readGate.open()
                print("PROBE P4 \(tag): outcome=\(await registration.value) error=\(await f.adapter.lastRegisterChainErrorForProbe ?? "none") read arrivals=\(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead))")
                await disconnect.value
            } else {
                let queuedLanes = await f.adapter.membershipLanesForTesting()
                print("PROBE P4 \(tag): before the deadline land owner=\(String(describing: queuedLanes.land.owner)) queue=\(queuedLanes.land.queue) s3 owner=\(String(describing: queuedLanes.sessions[s3]?.owner))")
                clock.advance(to: start + .seconds(5))
                let outcome = await registration.value
                let exited = await f.adapter.membershipLanesForTesting()
                print("PROBE P4 \(tag): after the exit land owner=\(String(describing: exited.land.owner)) queue=\(exited.land.queue) s3=\(String(describing: exited.sessions[s3]))")
                print("PROBE P4 \(tag): outcome=\(outcome) error=\(await f.adapter.lastRegisterChainErrorForProbe ?? "none")")
                readGate.open()
                leaveGate.open()
                await disconnect.value
                print("PROBE P4 \(tag): read arrivals after the owner's release=\(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead))")
            }
            let after = await f.adapter.membershipLanesForTesting()
            print("PROBE P4 \(tag): all lanes free=\(after.allFree) pending=\(await f.adapter.pendingRegistrationCountForProbe)")
        }
    }

}
