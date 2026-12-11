// Probes for #1295's plan rev 0: run once as throwaway tests on branch probe/1295-join-start-end
// (9f442e4b911ccc8b987c2044a5d45436fbfd5177, on main 1dcf935f), never merged. The diff below adds
// flowEnd(where:skippingCommitted:) and a probe query that ends a session's join starts not yet granted,
// then the core cases (FlowEngineRuleTests, PROBE1295 P1, P2, P2b) and the adapter cases (Probe1295JoinStartEnd, A1, A2).
//
// diff --git a/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift b/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift
// index 13383d726..229b1bfd6 100644
// --- a/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift
// +++ b/Sources/SwiftStateTreeTransport/AdapterMachine+Lag.swift
// @@ -110,7 +110,7 @@ extension AdapterMachine {
//              return .committed(applyLagCommit(commit, at: commit.at))
//          case .lagTick(_, let ended):
//              return .tick(lagTick(at: turn.now, ended: ended))
// -        case .waiterCountForTesting, .lagTimerAfterPass, .entryReadBinds:
// +        case .waiterCountForTesting, .endQueuedJoinStartsProbe, .lagTimerAfterPass, .entryReadBinds:
//              preconditionFailure("answerLag: \(query) is answered by answer(_:_:)")
//          }
//      }
// diff --git a/Sources/SwiftStateTreeTransport/AdapterMachine.swift b/Sources/SwiftStateTreeTransport/AdapterMachine.swift
// index 662f76d87..ebc203e8b 100644
// --- a/Sources/SwiftStateTreeTransport/AdapterMachine.swift
// +++ b/Sources/SwiftStateTreeTransport/AdapterMachine.swift
// @@ -104,6 +104,9 @@ package struct AdapterMachine: FlowHost {
//          case lagTimerAfterPass(epoch: UInt64, goesOn: Bool, at: TurnInstant)
//          /// Tests: how many callers wait on `key` (`Turn.waiterCount(on:)`).
//          case waiterCountForTesting(BarrierKey)
// +        /// PROBE #1295: ends `session`'s join starts not yet granted (`flowEnd(where:skippingCommitted:)`);
// +        /// answers how many picked starts were past their commit and kept.
// +        case endQueuedJoinStartsProbe(SessionID)
//          /// Row c's fence for a binding of `player` (#546): `.applied(true)` when a read of
//          /// `entry` (nil: none, when the last issue was `lastIssued`) still binds. As every entry,
//          /// it takes the mailbox first, so the keeper's notices posted before it are counted.
// @@ -378,6 +381,12 @@ package struct AdapterMachine: FlowHost {
//          switch query {
//          case .waiterCountForTesting(let key):
//              return .count(turn.waiterCount(on: key))
// +        case .endQueuedJoinStartsProbe(let session):
// +            let picked = Set(membershipInstances.filter { $0.value.joinStart && $0.value.session == session }.keys)
// +            let skipped = flowEnd(where: { id, _ in picked.contains(id) }, skippingCommitted: true, &turn)
// +            drainLanes(&turn)
// +            releaseSettledWaits(&turn)
// +            return .count(skipped.count)
//          case .entryReadBinds(let player, let entry, let lastIssued):
//              if entriesClearedForGood { return .applied(false) }
//              return .applied((entryMarks[player] ?? EntryMarks()).binds(entry: entry, lastIssued: lastIssued))
// diff --git a/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift b/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
// index bdb2d7bfc..3eb29d2cd 100644
// --- a/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
// +++ b/Sources/SwiftStateTreeTransport/TransportAdapter+TurnActor.swift
// @@ -41,6 +41,13 @@ extension TransportAdapter: TurnActor {
//          core.read { MembershipLanesSnapshot(sessions: $0.sessionLanes, land: $0.landLane) }
//      }
//  
// +    /// PROBE #1295: ends `session`'s join starts not yet granted; returns how many were kept as
// +    /// past their commit.
// +    func endQueuedJoinStartsProbe(_ session: SessionID) -> Int {
// +        guard case .count(let count) = query(.endQueuedJoinStartsProbe(session)) else { return -1 }
// +        return count
// +    }
// +
//      /// Tests: how many callers wait on `key` now.
//      func waiterCountForTesting(_ key: AdapterMachine.BarrierKey) -> Int {
//          guard case .count(let count) = query(.waiterCountForTesting(key)) else { return -1 }
// diff --git a/Sources/SwiftStateTurns/Flow.swift b/Sources/SwiftStateTurns/Flow.swift
// index c923a9dc5..8f63b6926 100644
// --- a/Sources/SwiftStateTurns/Flow.swift
// +++ b/Sources/SwiftStateTurns/Flow.swift
// @@ -1273,12 +1273,19 @@ extension FlowHost {
//          guard let began = record.beganUnder else { return nil }
//          let definition = Self.flowDefinitions(behavior)[record.definition]
//          guard let source = definition.generation else { return nil }
// -        if !pastCommitToo, let commit = definition.commitLink, record.link > commit { return nil }
// +        if !pastCommitToo, isPastCommit(record, definition) { return nil }
//          FlowTripwire.userCode("a flow's generation source")
//          let current = source(self, record.call)
//          return current == began ? nil : .generationEnded(began: began, current: current)
//      }
//  
// +    /// Whether `record` is past its flow's commit link (rule 6): from there it makes no effect
// +    /// that a compare or an end before the commit could still stop.
// +    func isPastCommit(_ record: FlowRecord<Self>, _ definition: FlowDefinition<Self>) -> Bool {
// +        if let commit = definition.commitLink, record.link > commit { return true }
// +        return false
// +    }
// +
//      /// Whether `instance` is still in the table: a begin that ended its instance at once leaves
//      /// none (#1266).
//      package func flowIsLive(_ instance: FlowInstanceID) -> Bool { flows.records[instance] != nil }
// @@ -1846,10 +1853,18 @@ extension FlowHost {
//      /// Fail-stop: after a recorded failure it ends nothing and runs no host code (not even
//      /// `matches`); the end's walk answers every instance, as for `flowRelease`. On an ended
//      /// core (a control input after `endAll`) it is a no-op too, as `flowBegin`'s check.
// -    package mutating func flowEnd(where matches: (FlowInstanceID, String) -> Bool, _ turn: inout Turn<Self>) {
// -        if rule(.failStop), flows.landFailure != nil, !mutant(.flowEndIgnoresFailure) { return }
// +    ///
// +    /// Ending an instance past its commit releases its acquires at once and relies on the act
// +    /// fence (a kept worker's act is refused): a link whose effects aren't acts must not be
// +    /// picked. With `skippingCommitted`, a picked instance past its commit isn't ended; it is
// +    /// returned, so the host sees it (#1295).
// +    @discardableResult
// +    package mutating func flowEnd(where matches: (FlowInstanceID, String) -> Bool, skippingCommitted: Bool = false,
// +                                  _ turn: inout Turn<Self>) -> [FlowInstanceID] {
// +        var skipped: [FlowInstanceID] = []
// +        if rule(.failStop), flows.landFailure != nil, !mutant(.flowEndIgnoresFailure) { return skipped }
//          // An ended core: the end's walk took every instance, and no host code runs after it.
// -        if turn.core.rt.ended, !mutant(.flowEndRunsAfterEnd) { return }
// +        if turn.core.rt.ended, !mutant(.flowEndRunsAfterEnd) { return skipped }
//          // The host's code runs here (`matches`), so the key counts left for later are applied first.
//          turn.core.rt.settleBarrierCounts()
//          let definitions = Self.flowDefinitions(turn.behavior)
// @@ -1857,10 +1872,15 @@ extension FlowHost {
//          for id in flows.records.keys.sorted() {
//              guard let record = flows.records[id],
//                    mutant(.flowEndIgnoresMatch) || matches(id, definitions[record.definition].name) else { continue }
// +            if skippingCommitted, isPastCommit(record, definitions[record.definition]) {
// +                skipped.append(id)
// +                continue
// +            }
//              if !mutant(.flowEndSkipsOwnWait), let own = ownWait(record, &turn) { staging.takes.append(own) }
//              exit(record, id, .drain, &staging, &turn)
//          }
//          finishStep(&staging, &turn)
// +        return skipped
//      }
//  
//      /// The host's sweep in the step that moves a generation (#1266): every live instance before
// diff --git a/Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift b/Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift
// index 861326465..366c3cde7 100644
// --- a/Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift
// +++ b/Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift
// @@ -1117,3 +1117,61 @@ struct B3IntakeStampTests {
//          #expect(await f.adapter.flowBehavior.membershipItems.count == 0)
//      }
//  }
// +
// +/// PROBE #1295 (throwaway): a join start ended by key before its grant, and one already granted.
// +@Suite("PROBE #1295: ending a queued join start", .timeLimit(.minutes(1)))
// +struct Probe1295JoinStartEnd {
// +    let s1 = SessionID("s1"), c1 = ClientID("c1")
// +    let s3 = SessionID("s3"), c3 = ClientID("c3")
// +
// +    @Test("P1': queued behind a held owner, the start is ended at once; admitJoin answers nil; it leaves its queues")
// +    func endedBeforeGrant() async throws {
// +        let f = await RegisterSessionFixture()
// +        try await f.libraryJoin(s1, c1, as: PlayerID("p1"))
// +        let leaveGate = TestGate()
// +        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
// +        let queued = await f.queuedSignal()
// +        let owner = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
// +        #expect(await leaveGate.waitForArrivals(1))
// +        await f.adapter.onConnect(sessionID: s3, clientID: c3)
// +        let join = Task { [s3, c3] in
// +            try await f.adapter.performJoin(
// +                playerSession: PlayerSession(playerID: "p3", deviceID: "dev", metadata: [:]),
// +                clientID: c3, sessionID: s3, authInfo: nil)
// +        }
// +        #expect(await queued.waitForArrivals(2))
// +        let before = await f.adapter.membershipLanesForTesting()
// +        let skipped = await f.adapter.endQueuedJoinStartsProbe(s3)
// +        let after = await f.adapter.membershipLanesForTesting()
// +        let result = try await join.value
// +        print("PROBE1295 A1 skipped=\(skipped) result=\(String(describing: result)) before=\(before.land) after=\(after.land) refused=\(await f.adapter.staleJoinAttemptsRefused)")
// +        #expect(skipped == 0)
// +        #expect(result == nil)
// +        #expect(after.land.queue.isEmpty)
// +        leaveGate.open()
// +        await owner.value
// +        print("PROBE1295 A1 joins=\(await f.keeper.currentState().joins) allFree=\(await f.adapter.membershipLanesForTesting().allFree)")
// +    }
// +
// +    @Test("P2': granted and held at the start's entry, the start is kept (reported) and its join runs")
// +    func grantedIsKept() async throws {
// +        let f = await RegisterSessionFixture()
// +        let entryGate = TestGate()
// +        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinStartEntry, arrival: 1) { await entryGate.arrive() }.hook)
// +        await f.adapter.onConnect(sessionID: s3, clientID: c3)
// +        let join = Task { [s3, c3] in
// +            try await f.adapter.performJoin(
// +                playerSession: PlayerSession(playerID: "p3", deviceID: "dev", metadata: [:]),
// +                clientID: c3, sessionID: s3, authInfo: nil)
// +        }
// +        #expect(await entryGate.waitForArrivals(1))
// +        let skipped = await f.adapter.endQueuedJoinStartsProbe(s3)
// +        let held = await f.adapter.membershipLanesForTesting()
// +        entryGate.open()
// +        let result = try await join.value
// +        print("PROBE1295 A2 skipped=\(skipped) lanesHeldAtEnd=\(!held.allFree) result=\(String(describing: result)) joins=\(await f.keeper.currentState().joins)")
// +        #expect(skipped == 1)
// +        #expect(!held.allFree, "the kept start's lanes were released")
// +        #expect(result != nil)
// +    }
// +}
// diff --git a/Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift b/Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift
// index 04c353da0..c030b91d6 100644
// --- a/Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift
// +++ b/Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift
// @@ -21,6 +21,14 @@ private final class Count: @unchecked Sendable {
//      var count: Int { lock.withLock { value } }
//  }
//  
// +/// PROBE #1295: a count set inside a host step.
// +private final class Skipped: @unchecked Sendable {
// +    private let lock = NSLock()
// +    private var stored = -1
// +    func set(_ value: Int) { lock.withLock { stored = value } }
// +    var value: Int { lock.withLock { stored } }
// +}
// +
//  /// The carried value as the probe's `Int` (the engine holds it erased, plan §4.1).
//  private func int(_ value: any FlowValue) -> Int { value as! Int }
//  
// @@ -2285,6 +2293,68 @@ extension FlowEngineRuleTests {
//          await actor.send(.end)
//      }
//  
// +    // PROBE #1295 (throwaway, P1/P2): does flowEnd(where:) end an instance before its commit
// +    // only, or past it too? An instance past its commit still holds its acquires (the adapter's
// +    // lanes) while its after-commit worker runs.
// +    @Test("PROBE #1295 P1: before its commit, parked at the gate: flowEnd ends it and releases its acquire")
// +    func probe1295BeforeCommit() async throws {
// +        let actor = FlowProbeActor([{ () -> FlowDefinition<FlowProbeMachine> in
// +            let e = ProbeExits()
// +            // The commit is `insert` (link 2); `join` (link 3) runs after it.
// +            return FlowDefinition(name: "first", links: [intake(), takeover(), insert, join()], commitLink: 2, kind: .flow,
// +                                  onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
// +        }()])
// +        let first = call(actor, 1)
// +        try #require(await actor.fixture.reach("barrier wait #1"))
// +        print("PROBE1295 P1 before: reservations=\(await actor.reservations) committed=\(await actor.committed)")
// +        await endFirst(actor)
// +        print("PROBE1295 P1 answer=\(await answer(first)) reservations=\(await actor.reservations) committed=\(await actor.committed) records=\(await actor.flows.records.count)")
// +        await actor.send(.end)
// +    }
// +
// +    @Test("PROBE #1295 P2: past its commit, its worker in flight: does flowEnd end it and release its acquire?")
// +    func probe1295PastCommit() async throws {
// +        let actor = FlowProbeActor([{ () -> FlowDefinition<FlowProbeMachine> in
// +            let e = ProbeExits()
// +            // The commit is `insert` (link 2); `join` (link 3) runs after it.
// +            return FlowDefinition(name: "first", links: [intake(), takeover(), insert, join()], commitLink: 2, kind: .flow,
// +                                  onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
// +        }()])
// +        let first = call(actor, 1)
// +        try #require(await actor.fixture.reach("barrier wait #1"))
// +        await actor.send(.release("leave"))
// +        try #require(await actor.fixture.reach("at g1"))
// +        print("PROBE1295 P2 before: reservations=\(await actor.reservations) committed=\(await actor.committed) records=\(await actor.flows.records.count)")
// +        await endFirst(actor)
// +        print("PROBE1295 P2 after end: reservations=\(await actor.reservations) committed=\(await actor.committed) records=\(await actor.flows.records.count)")
// +        actor.fixture.open("g1")
// +        print("PROBE1295 P2 answer=\(await answer(first)) reservations=\(await actor.reservations) committed=\(await actor.committed)")
// +        await actor.send(.end)
// +    }
// +
// +    @Test("PROBE #1295 P2b: skippingCommitted keeps a picked instance past its commit (its acquire too) and reports it")
// +    func probe1295SkipsCommitted() async throws {
// +        let actor = FlowProbeActor([{ () -> FlowDefinition<FlowProbeMachine> in
// +            let e = ProbeExits()
// +            return FlowDefinition(name: "first", links: [intake(), takeover(), insert, join()], commitLink: 2, kind: .flow,
// +                                  onDrain: e.onDrain, onSuperseded: e.onSuperseded, onCancelled: e.onCancelled, onFailure: e.onFailure)
// +        }()])
// +        let first = call(actor, 1)
// +        try #require(await actor.fixture.reach("barrier wait #1"))
// +        await actor.send(.release("leave"))
// +        try #require(await actor.fixture.reach("at g1"))
// +        let skipped = Skipped()
// +        await actor.send(.hostStep { model, turn in
// +            skipped.set(model.flowEnd(where: { _, name in name == "first" }, skippingCommitted: true, &turn).count)
// +        })
// +        print("PROBE1295 P2b skipped=\(skipped.value) reservations=\(await actor.reservations) records=\(await actor.flows.records.count)")
// +        #expect(skipped.value == 1)
// +        #expect(await actor.reservations == 1, "a past-commit pick lost its acquire")
// +        actor.fixture.open("g1")
// +        print("PROBE1295 P2b answer=\(await answer(first)) reservations=\(await actor.reservations) committed=\(await actor.committed)")
// +        await actor.send(.end)
// +    }
// +
//      @Test("B2's flowEnd(where:): a picked instance waiting on its timer ends; the timer's instant runs no link")
//      func flowEndDropsATimer() async throws {
//          let actor = FlowProbeActor([named("first", [intake(), .after("pause", delay: .seconds(5)), join()])])
