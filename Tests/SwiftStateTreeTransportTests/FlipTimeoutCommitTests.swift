import Foundation
import Logging
import Synchronization
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting
@testable import SwiftStateTurns
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

private final class TimeoutCount: Sendable {
    let count = Mutex(0)
}

private final class TimeoutLines: Sendable {
    let log = EventLog()
    let inHandoff = Mutex<(@Sendable () -> Bool)?>(nil)
    /// Runs inside the log call of a joined disconnect's last line (plan D14).
    let onDisconnected = Mutex<(@Sendable () -> Void)?>(nil)

    func record(_ name: String) {
        let probe = inHandoff.withLock { $0 }
        if probe?() == true { log.append("inside " + name) }
        log.append(name)
    }
}

private struct TimeoutLog: LogHandler {
    let lines: TimeoutLines
    var logLevel: Logger.Level = .debug
    var metadata: Logger.Metadata = [:]
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        if message.description == "Join failed before it completed", case .string("timeout")? = metadata?["reason"] {
            lines.record("timeout")
        } else if message.description == "Targeted events to a joining session were not delivered" {
            lines.record("drop")
        } else if message.description.hasPrefix("Client disconnected: session=") {
            let body = lines.onDisconnected.withLock { $0 }
            body?()
            lines.record("disconnected")
        }
    }
}

private struct TimeoutFixture {
    let clock: HeldTurnClock
    let harness: AdapterTestHarness<FlipTimeoutClockState>
    let lines: TimeoutLines
    let session = SessionID("timeout")
    let client = ClientID("client")
    var adapter: TransportAdapter { harness.adapter }

    init() async throws {
        let clock = HeldTurnClock()
        self.clock = clock
        let lines = TimeoutLines()
        self.lines = lines
        let land = Land("timeout-commit", using: FlipTimeoutClockState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        harness = try await AdapterTestHarness(
            land, initialState: FlipTimeoutClockState(), transport: UntypedPayloadTransport(), landID: "timeout-commit",
            logger: Logger(label: "timeout") { _ in TimeoutLog(lines: lines) },
            adapterOptions: AdapterTestOptions(clock: clock)
        ) { adapter in
            #if DEBUG
            await adapter.recordTimeouts()
            #endif
            await adapter.setJoinFlipLimitsForTesting(timeout: .seconds(3600), budget: nil)
        }
    }

    /// Keep the waiter available after admission, including across two deliveries of one ticket.
    func admit(generation: UInt64 = 1) async throws -> SessionTicket {
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.onConnect(sessionID: session, clientID: client)
        let admission = try await adapter.admitJoin( // keeper-entry: allow observe and fire the timer between admission and awaitJoined
            playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: session, authInfo: nil,
            connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "timeout-commit"))
        try #require(admission != nil)
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        return try #require(await adapter.joiningSession(of: session)?.ticket)
    }

    func flip() async throws {
        await adapter.setJoinFlipHeldForTesting(false)
        try await adapter.awaitJoined(sessionID: session)
    }
}

#if DEBUG
/// Runs `body` on the adapter from its own synchronous log callback, which is on its executor.
private func onAdapter<T: Sendable>(_ adapter: TransportAdapter, _ body: @Sendable (isolated TransportAdapter) -> T) -> T {
    adapter.assumeIsolated { body($0) } // lint-allow: turns-isolated: a log handler reads the adapter from the adapter's synchronous log callback
}
#endif

@Suite("Flip timeout commit and handoff", .timeLimit(.minutes(2)))
struct FlipTimeoutCommitTests {
    #if DEBUG
    @Test("Both timeout log callbacks run after the owed handoff")
    func timeoutLogHandoff() async throws {
        let f = try await TimeoutFixture()
        _ = try await f.admit()
        let adapter = f.adapter
        let fire = try #require(await adapter.flipTimeoutForTesting(f.session))
        await adapter.holdOrDropEvent(EncodedFrame(data: Data([1]), kind: .text), for: f.session)
        probeHandoff(f)
        await fire()
        try #require(await f.lines.log.waitFor("drop"))
        try #require(await f.lines.log.waitFor("timeout"))
        let events = f.lines.log.events
        #expect(!events.contains("inside drop"))
        #expect(!events.contains("inside timeout"))
        await f.harness.keeper.forceShutdown()
    }

    /// #1740 MF3: a joining session with a held targeted event disconnects. The handoff counts
    /// the dropped event; its log line is the owed task's, after the handoff (C5): a user log
    /// handler can enter a core. Mutant: log in `finishSessionEndHost` (the handoff).
    @Test("The disconnect's dropped-event log line runs after the owed handoff")
    func disconnectDropLogAfterHandoff() async throws {
        let f = try await TimeoutFixture()
        _ = try await f.admit()
        let adapter = f.adapter
        await adapter.holdOrDropEvent(EncodedFrame(data: Data([1]), kind: .text), for: f.session)
        probeHandoff(f)
        let dropsBefore = await adapter.eventsDroppedForJoiningSessions
        await adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        try #require(await f.lines.log.waitFor("drop"), "the dropped event was never logged")
        #expect(!f.lines.log.events.contains("inside drop"), "the drop line ran inside the owed handoff")
        #expect(await adapter.eventsDroppedForJoiningSessions == dropsBefore + 1)
        await f.harness.keeper.forceShutdown()
    }

    /// #546 B3-1c PR 4 plan D14, the reentrant logger: the log handler of a joined disconnect's
    /// last line reads the adapter and enters its core. It is outside the handoff, the completed
    /// leave is already in the model (no transfer, free lanes, no session), and the caller isn't
    /// answered yet: it waits for the logs. Mutants: answer the slot before the log; log before
    /// `.leaveCompleted`.
    @Test("D14: a reentrant logger sees the completed leave outside the core, before the caller is answered")
    func disconnectLogSeesTheCompletedLeave() async throws {
        struct Seen: Equatable {
            var inHandoff: Bool, lanesEmpty: Bool, transfers: Int, sessions: Int, answers: [String], entered: Bool
        }
        let f = try await TimeoutFixture()
        _ = try await f.admit()
        let adapter = f.adapter
        let seen = Mutex<[Seen]>([])
        try await confirmation("the disconnect's last line", expectedCount: 1) { logged in
            f.lines.onDisconnected.withLock { hook in
                hook = { [weak adapter] in
                    guard let adapter else { return }
                    let now = onAdapter(adapter) { isolated -> Seen in
                        let lanes = isolated.membershipLanesForTesting()
                        // A core entry of the handler's own: a ticket no disconnect has.
                        let answer = isolated.modelQuery("reentrantLogger", .disconnectEnds(ticket: .max))
                        let entered = if case .applied(false)? = answer { true } else { false }
                        return Seen(
                            inHandoff: isolated.core.binding?.delivery.runningOwed ?? isolated.core.runningOwed,
                            lanesEmpty: lanes.sessions.isEmpty && lanes.land.isFree,
                            transfers: isolated.core.read { $0.disconnectTransfers.count },
                            sessions: isolated.membershipSessionIDs(for: PlayerID("p")).count,
                            answers: isolated.disconnectSlots.values.map { $0.result == nil ? "pending" : "answered" },
                            entered: entered)
                    }
                    seen.withLock { $0.append(now) }
                    logged()
                }
            }
            await adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        }
        #expect(seen.withLock { $0 } == [Seen(inHandoff: false, lanesEmpty: true, transfers: 0, sessions: 0, answers: ["pending"], entered: true)])
        await f.harness.keeper.forceShutdown()
    }

    /// Marks each recorded line that arrives while the adapter's core runs its owed handoff.
    private func probeHandoff(_ f: TimeoutFixture) {
        let adapter = f.adapter
        f.lines.inHandoff.withLock { probe in
            probe = { [weak adapter] in
                guard let adapter else { return false }
                return onAdapter(adapter) { isolated in
                    isolated.core.binding?.delivery.runningOwed ?? isolated.core.runningOwed
                }
            }
        }
    }
    #endif

    /// #546 B3-1c PR 4 plan D16: each valid disconnect end counts one disconnect and adds
    /// exactly its own drops. The joining session's end (a keeper leave) drops its one deferred
    /// frame and its one held event; a connected session that never joined ends with no player
    /// and no keys (`.endSessionKeys`) and drops nothing; a session with two frames parked in its
    /// inbound queue drops those two. Mutants: drop the disconnect count, the deferred frames'
    /// add, or the inbound queue's add (`facts.inboundDropped`) in `finishSessionEndHost`.
    @Test("D16: a joining and a playerless disconnect each count once and add exactly their drops")
    func disconnectCountsAndDrops() async throws {
        let f = try await TimeoutFixture()
        _ = try await f.admit()
        let adapter = f.adapter
        let counters = TransportProfilerCounters()
        await AdapterTestPort(adapter: adapter).countDisconnects(into: counters)
        await adapter.holdOrDropEvent(EncodedFrame(data: Data([1]), kind: .text), for: f.session)
        await adapter.onMessage(Data([2]), from: f.session)
        try #require(await adapter.joiningSession(of: f.session)?.deferredInbound.count == 1)
        let inboundBefore = await adapter.inboundDroppedForJoiningSessions
        let eventsBefore = await adapter.eventsDroppedForJoiningSessions

        await adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        #expect(counters.takeAndReset().disconnects == 1, "the joining end didn't count one disconnect")
        #expect(await adapter.inboundDroppedForJoiningSessions == inboundBefore + 1)
        #expect(await adapter.eventsDroppedForJoiningSessions == eventsBefore + 1)

        let idle = SessionID("idle"), idleClient = ClientID("idle-client")
        await adapter.onConnect(sessionID: idle, clientID: idleClient)
        await adapter.onDisconnect(sessionID: idle, clientID: idleClient)
        #expect(counters.takeAndReset().disconnects == 1, "the playerless end didn't count one disconnect")
        #expect(await adapter.inboundDroppedForJoiningSessions == inboundBefore + 1, "the playerless end added drops")
        #expect(await adapter.eventsDroppedForJoiningSessions == eventsBefore + 1)

        // The queue's own drop: its frames parked (no drain takes them) by the core input a flip
        // with the output gate closed sends.
        let queued = SessionID("queued"), queuedClient = ClientID("queued-client")
        await adapter.onConnect(sessionID: queued, clientID: queuedClient)
        await adapter.send(.inboundDrainStart(queued, frames: [Data([3]), Data([4])], bytes: 2, runs: false))
        try #require(await adapter.inboundAfterFlipCount(queued) == 2, "control: the frames aren't queued")
        await adapter.onDisconnect(sessionID: queued, clientID: queuedClient)
        #expect(counters.takeAndReset().disconnects == 1, "the queued session's end didn't count one disconnect")
        #expect(await adapter.inboundDroppedForJoiningSessions == inboundBefore + 3, "the queue's two frames weren't counted")
        #expect(await adapter.eventsDroppedForJoiningSessions == eventsBefore + 1)

        await f.harness.keeper.forceShutdown()
    }

    @Test("T1 A current timer fails the waiter once and discards both buffers")
    func currentTimer() async throws {
        let f = try await TimeoutFixture()
        let due = f.clock.now + .seconds(3600)
        let ticket = try await f.admit()
        let adapter = f.adapter, session = f.session
        await adapter.holdOrDropEvent(EncodedFrame(data: Data([1]), kind: .text), for: session)
        await adapter.onMessage(Data([2]), from: session)
        #expect(await adapter.joiningSession(of: session)?.heldEvents.count == 1)
        #expect(await adapter.joiningSession(of: session)?.deferredInbound.count == 1)
        try #require(await f.clock.waitForSleep(until: due))
        f.clock.advance(to: due)
        // The timer's commit marks the record failed and owes `.flipTimedOut`, which runs in that
        // entry's runOwed: once the mark is seen, the command's effects are in. Read them before
        // any wait on the join (a commit that owes nothing never fails the waiter, mutant T1).
        // `inTurn.failed` is the apply's own write, so it can't tell the two apart.
        try #require(await withinHangBound { await waitForJoinFailed(adapter, session) })
        try #require(await adapter.eventsDroppedForJoiningSessions == 1, "the timeout's command didn't run in the commit's entry")
        try #require(await adapter.joiningSession(of: session)?.heldEvents.isEmpty == true)
        try #require(await withinHangBound {
            await #expect(throws: JoinFlipError.timeout) { try await adapter.awaitJoined(sessionID: session) }
        })
        #expect(await adapter.joiningSession(of: session)?.inTurn.failed == true)
        #expect(await adapter.joiningSession(of: session)?.heldEvents.isEmpty == true)
        #expect(await adapter.joiningSession(of: session)?.deferredInbound.isEmpty == true)
        #expect(await adapter.eventsDroppedForJoiningSessions == 1)
        #expect(await adapter.inboundDroppedForJoiningSessions == 1)
        #expect(await adapter.joiningSession(of: session)?.ticket == ticket)
        #if DEBUG
        #expect(await adapter.flipTimeoutDeliveriesForTesting?[ticket] == 1)
        #endif
        #expect(await adapter.inTurnJoinFailures[.timeout] == 1)
        try #require(await f.lines.log.waitFor("timeout"))
        #expect(f.lines.log.events.filter { $0 == "timeout" }.count == 1)
        await f.harness.keeper.forceShutdown()
    }

    #if DEBUG
    @Test("T2 A reused session refuses the old ticket before command delivery")
    func staleTicket() async throws {
        let f = try await TimeoutFixture()
        let old = try await f.admit()
        let fire = try #require(await f.adapter.flipTimeoutForTesting(f.session))
        try await f.flip()
        await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        let newer = try await f.admit(generation: 2)
        #expect(old != newer)
        await fire()
        #expect(await f.adapter.flipTimeoutDeliveriesForTesting?[old] == nil)
        #expect(await f.adapter.flipTimeoutDeliveriesForTesting?[newer] == nil)
        try await f.flip()
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil)
        await f.harness.keeper.forceShutdown()
    }

    @Test("T3 A missing record refuses the timeout after flip or disconnect", arguments: [false, true])
    func missingRecord(disconnect: Bool) async throws {
        let f = try await TimeoutFixture()
        let ticket = try await f.admit()
        let fire = try #require(await f.adapter.flipTimeoutForTesting(f.session))
        if disconnect {
            await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        } else {
            try await f.flip()
        }
        try #require(await f.adapter.joiningSession(of: f.session) == nil)
        await fire()
        #expect(await f.adapter.flipTimeoutDeliveriesForTesting?[ticket] == nil)
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil)
        await f.harness.keeper.forceShutdown()
    }

    @Test("T5 The failed mark blocks events, inbound and a ready flip before timeout delivery")
    func beforeHandoff() async throws {
        let f = try await TimeoutFixture()
        let ticket = try await f.admit()
        let fire = try #require(await f.adapter.flipTimeoutForTesting(f.session))
        await f.adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
        try #require(await f.adapter.hasJoinsAwaitingSyncIsolated())
        let observed = TimeoutCount()
        let session = f.session
        await f.adapter.setCommitSeamForTesting(.beforeFlipTimeoutDelivery) { adapter in
            #expect(adapter.flipWaiterResultForTesting(session) == "unresolved")
            #expect(adapter.flipTimeoutDeliveriesForTesting?[ticket] == nil)
            let failed = adapter.isJoinFailedForTesting(session)
            #expect(failed)
            let ready = adapter.hasJoinsAwaitingSyncIsolated()
            #expect(!ready)
            adapter.holdOrDropEvent(EncodedFrame(data: Data([1]), kind: .text), for: session)
            let handled = adapter.deferJoiningFrame(Data([2]), from: session)
            #expect(handled)
            #expect(adapter.eventsDroppedForJoiningSessions == 1)
            #expect(adapter.inboundDroppedForJoiningSessions == 1)
            #expect(adapter.eventsHeldForJoiningSessions == 0)
            #expect(adapter.inboundDeferredForJoiningSessions == 0)
            observed.count.withLock { $0 += 1 }
        }
        await fire()
        #expect(observed.count.withLock { $0 } == 1)
        await f.harness.keeper.forceShutdown()
    }

    @Test("T6 Settling a fired timer clears the arm without stepping cancelFlipTimeout")
    func noReentry() async throws {
        let f = try await TimeoutFixture()
        _ = try await f.admit()
        try #require(await f.adapter.flipArmForTesting(f.session) != nil)
        let fire = try #require(await f.adapter.flipTimeoutForTesting(f.session))
        await fire()
        #expect(await f.adapter.flipArmForTesting(f.session) == nil)
        #expect(await f.adapter.cancelSteps() == 0)
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1)
        await f.harness.keeper.forceShutdown()
    }

    /// Parked behind another session's leave, which owns `.membership` at the keeper's leave
    /// (#546 B3-1c PR 4 plan D7: no `queued` hold); the lane snapshot is the event.
    @Test("T7 A parked timeout counts once until its lane chain ends")
    func parkedCount() async throws {
        let f = try await TimeoutFixture()
        _ = try await f.harness.join("q", session: "other")
        _ = try await f.admit()
        let fire = try #require(await f.adapter.flipTimeoutForTesting(f.session))
        let leave = TestGate()
        defer { leave.open() }
        await f.harness.keeper.installHolds(HoldRegistry.at(.leave) { await leave.arrive() })
        let other = Task { await f.adapter.onDisconnect(sessionID: SessionID("other"), clientID: ClientID("other")) }
        try #require(await leave.waitForArrivals(1), "control: the other session's leave never held")
        let pending = Task { await fire() }
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.land.queue.count == 1 }, "the timeout never parked behind the leave")
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 1)
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 1, "the parked timeout counted more than once")
        leave.open()
        await other.value
        await pending.value
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 0)
        await f.harness.keeper.forceShutdown()
    }

    @Test("T7 No timeout rendezvous table remains in Sources")
    func noTimeoutTable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let files = try #require(FileManager.default.enumerator(at: root.appendingPathComponent("Sources"),
                                                               includingPropertiesForKeys: nil))
        var sawAdapter = false
        for case let file as URL in files where file.pathExtension == "swift" {
            if file.lastPathComponent == "TransportAdapter.swift" { sawAdapter = true }
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains("pendingFlipTimeouts") { Issue.record("Timeout table in \(file.path)") }
        }
        #expect(sawAdapter)
    }

    @Test("T8 A failed ticket still commits twice but only the first command counts and logs")
    func duplicate() async throws {
        let f = try await TimeoutFixture()
        let ticket = try await f.admit()
        let fire = try #require(await f.adapter.flipTimeoutForTesting(f.session))
        await fire()
        await fire()
        #expect(await f.adapter.flipTimeoutDeliveriesForTesting?[ticket] == 2)
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1)
        try #require(await f.lines.log.waitFor("timeout"))
        #expect(f.lines.log.events.filter { $0 == "timeout" }.count == 1)
        await #expect(throws: JoinFlipError.timeout) { try await f.adapter.awaitJoined(sessionID: f.session) }
        await f.harness.keeper.forceShutdown()
    }
    #endif
}

#if DEBUG
private extension TransportAdapter {
    func recordTimeouts() {
        flipTimeoutDeliveriesForTesting = [:]
    }

    func cancelSteps() -> Int {
        core.read { $0.flipCancelsForTesting }
    }
}
#endif

/// Tests: returns once `session`'s joining record is marked failed, read at each re-check of the
/// adapter core's settle waiters (a segment's end), so the entry that marked it has ended.
private func waitForJoinFailed(_ adapter: isolated TransportAdapter, _ session: SessionID) async {
    _ = await adapter.waitForSettle { $0.machine.sessions.joining[session]?.inTurn.failed == true ? true : nil }
}
