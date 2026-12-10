// Probe for #1291's plan (registration lane deadline): run once as a throwaway suite in
// SwiftStateTreeTransportTests on branch probe/1291-lane-deadline (3ef7d850, on #1290's head bd95a43b), never merged.
// Source change on that branch only (the diff below): the register chain's gate waits with a relative 5 s
// timeout, and registerSession records the chain's caught error. The fixture takes a HeldTurnClock.
//
// diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift b/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
// index d96d34369..f1b54e601 100644
// --- a/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
// +++ b/Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
// @@ -368,7 +368,8 @@ extension AdapterFlowBehavior {
//                  return item
//              } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, item, _ in item }
//              .gate("wait", yields: MembershipItem.self, maxRuns: 64) { model, item, _ in
// -                model.ownsLanes(item) ? .open(item) : .wait(.lane(item.id))
// +                // PROBE #1291: a registration's lane wait carries a deadline.
// +                model.ownsLanes(item) ? .open(item) : .wait(.lane(item.id), timeout: item.register ? .seconds(5) : nil)
//              }
//      }
//  }
// diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter.swift b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
// index f708e1039..1782601b3 100644
// --- a/Sources/SwiftStateTreeTransport/TransportAdapter.swift
// +++ b/Sources/SwiftStateTreeTransport/TransportAdapter.swift
// @@ -1727,6 +1727,7 @@ package actor TransportAdapter: TransportDelegate {
//          do {
//              _ = try await sendAndWait(.register(item), cancellation: .ignoresCancel)
//          } catch {
// +            lastRegisterChainErrorForProbe = String(describing: error)  // PROBE #1291
//              logger.error("❌ The registration's chain failed", metadata: [
//                  "sessionID": .string(sessionID.rawValue),
//                  "error": .string(String(describing: error))
// @@ -1749,6 +1750,10 @@ package actor TransportAdapter: TransportDelegate {
//      }
//  
//      private var pendingRegistrations: [UInt64: PendingRegistration] = [:]
// +    /// PROBE #1291: the register chain's last failure, as `registerSession` caught it.
// +    package var lastRegisterChainErrorForProbe: String?
// +    /// PROBE #1291: pending registrations left.
// +    package var pendingRegistrationCountForProbe: Int { pendingRegistrations.count }
//      /// The last registration key minted (`pendingRegistrations`); actor-local, a rendezvous only.
//      private var nextRegistrationKey: UInt64 = 0
//  

/// PROBE #1291 (throwaway branch): a registration's lane wait with a deadline, behind a lane
/// owner held in its keeper call. Prints what the plan quotes.
@Suite("PROBE #1291: registration lane deadline", .timeLimit(.minutes(1)))
struct Probe1291LaneDeadline {
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s3 = SessionID("s3"), c3 = ClientID("c3")

    @Test("P1: a queued registration times out at its wait's deadline and leaves no lane held")
    func registrationTimesOutBehindAHeldOwner() async throws {
        let clock = HeldTurnClock()
        let f = await RegisterSessionFixture(clock: clock)
        try await f.libraryJoin(s1, c1, as: PlayerID("p1"))
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let ownerLanes = await f.adapter.membershipLanesForTesting()
        print("PROBE P1 owner: land owner=\(String(describing: ownerLanes.land.owner)) queue=\(ownerLanes.land.queue)")
        let start = clock.now
        let registration = Task { () -> SessionRegistrationOutcome in
            await f.adapter.onConnect(sessionID: s3, clientID: c3)
            return await f.adapter.registerSession(
                sessionID: s3, clientID: c3, playerID: PlayerID("p3"), authInfo: nil, connectionGeneration: nil
            )
        }
        #expect(await queued.waitForArrivals(2))
        // The registration's gate parks with its deadline: the core sleeps until it.
        let deadline = start + .seconds(5)
        let armed = await clock.waitForSleep(until: deadline)
        let parked = await f.adapter.membershipLanesForTesting()
        print("PROBE P1 parked: sleep armed until start+5s=\(armed) land owner=\(String(describing: parked.land.owner)) queue=\(parked.land.queue) s3=\(String(describing: parked.sessions[s3]))")
        clock.advance(to: deadline)
        let outcome = await registration.value
        let after = await f.adapter.membershipLanesForTesting()
        let error = await f.adapter.lastRegisterChainErrorForProbe ?? "none"
        let pending = await f.adapter.pendingRegistrationCountForProbe
        print("PROBE P1 timed out: outcome=\(outcome) error=\(error) pending=\(pending)")
        print("PROBE P1 after: land owner=\(String(describing: after.land.owner)) queue=\(after.land.queue) s3=\(String(describing: after.sessions[s3]))")
        #expect(after.land.queue.isEmpty)
        #expect(after.sessions[s3]?.isFree ?? true)
        #expect(after.land.owner == ownerLanes.land.owner, "the held owner kept its lane")
        leaveGate.open()
        await disconnect.value
        let freed = await f.adapter.membershipLanesForTesting()
        print("PROBE P1 owner released: allFree=\(freed.allFree)")
        let again = await f.adapter.registerSession(
            sessionID: s3, clientID: c3, playerID: PlayerID("p3"), authInfo: nil, connectionGeneration: nil
        )
        print("PROBE P1 fresh registration: \(again)")
    }

    @Test("P2: a disconnect queued behind a held owner keeps waiting past the registration budget")
    func disconnectHasNoDeadline() async throws {
        let clock = HeldTurnClock()
        let f = await RegisterSessionFixture(clock: clock)
        try await f.libraryJoin(s1, c1, as: PlayerID("p1"))
        try await f.libraryJoin(s3, c3, as: PlayerID("p3"))
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let first = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        let second = Task { await f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        #expect(await queued.waitForArrivals(1))
        print("PROBE P2 queued: parked core sleeps=\(clock.parkedSleeps)")
        clock.advance(to: clock.now + .seconds(60))
        await Task.yield()
        let lanes = await f.adapter.membershipLanesForTesting()
        print("PROBE P2 after 60s: land queue=\(lanes.land.queue.count) (the second disconnect still queued)")
        #expect(lanes.land.queue.count == 1)
        leaveGate.open()
        await first.value
        await second.value
        print("PROBE P2 released: leaves=\(await f.keeper.currentState().leaves)")
    }

    @Test("P3: a gate's re-park takes a fresh budget: the second park's sleep is armed from the re-park, not the first park")
    func reparkRestartsTheBudget() async throws {
        let clock = HeldTurnClock()
        let f = await RegisterSessionFixture(clock: clock)
        try await f.libraryJoin(s1, c1, as: PlayerID("p1"))
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let t0 = clock.now
        await f.adapter.onConnect(sessionID: s3, clientID: c3)
        // X: owns s3's lane, waits on `.membership` behind the held disconnect; deadline t0+5.
        let x = Task { await f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: PlayerID("p3"), authInfo: nil, connectionGeneration: nil) }
        #expect(await queued.waitForArrivals(2))
        #expect(await clock.waitForSleep(until: t0 + .seconds(5)))
        clock.advance(to: t0 + .seconds(2))
        // R: queued behind X on s3's lane and on `.membership`; its first park's deadline t0+7.
        let r = Task { await f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: PlayerID("p3"), authInfo: nil, connectionGeneration: nil) }
        #expect(await queued.waitForArrivals(3))
        let firstPark = await clock.waitForSleep(until: t0 + .seconds(7))
        print("PROBE P3 R first park: sleep armed until t0+7=\(firstPark)")
        // X times out at t0+5 and leaves; R is handed s3's lane and re-parks for `.membership`.
        clock.advance(to: t0 + .seconds(5))
        print("PROBE P3 X: \(await x.value)")
        let reparkFresh = await clock.waitForSleep(until: t0 + .seconds(10), within: .seconds(5))
        let lanes = await f.adapter.membershipLanesForTesting()
        print("PROBE P3 R re-park: sleep armed until t0+10 (5+5, a fresh budget)=\(reparkFresh) s3 owner=\(String(describing: lanes.sessions[s3]?.owner)) land queue=\(lanes.land.queue)")
        clock.advance(to: t0 + .seconds(7))
        let finishedAt7 = await raceDeadline(.milliseconds(500)) { await r.value }
        print("PROBE P3 R at t0+7: \(finishedAt7)")
        clock.advance(to: t0 + .seconds(10))
        print("PROBE P3 R at t0+10: \(await r.value)")
        leaveGate.open()
        await disconnect.value
    }

}
