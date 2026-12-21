// #1625 PR C: the adapter's retirement guard is gone (`keeperStepDepth`, `deferredRetires`). A
// keeper step's port call is a nested entry into the adapter's core: it takes no mail and its
// products are delivered after the keeper's borrow (PR B), so a removal pending in the adapter's
// mailbox is received, and its session retired, only on the adapter's next own take.
//
// The witness is where the adapter's core works, read at the work itself: a mailbox check
// (`onMailboxCheckForTesting`, which steps every mail at or below its watermark) and a delivered
// output (`flushObserverForTesting`), each with the core's `binding.nested`, true inside another
// member's borrow. The final retirement agrees with or without the guard; these traces don't.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTurns
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

#if DEBUG
/// What the adapter's core did, and whether inside another member's borrow.
final class BorrowTrace: Sendable {
    struct Take: Equatable, Sendable { let nested: Bool; let pending: Bool }
    struct Delivery: Equatable, Sendable { let nested: Bool; let output: String }
    struct Match: Equatable, Sendable { let nested: Bool; let player: String; let sessions: [String] }
    struct Mark: Equatable, Sendable { let player: String; let byRetire: Bool; let removed: Bool }
    /// A flip timeout sent to the adapter's core: armed due `due`, or cancelled (`due` nil).
    struct FlipTimer: Equatable, Sendable { let arm: UInt64; let due: TurnInstant? }
    struct End: Equatable, Sendable { let nested: Bool; let session: String; let cause: String; let returned: Int?; let index: [UInt64]; let records: [UInt64] }

    private let state = Mutex<(takes: [Take], deliveries: [Delivery], matches: [Match], ends: [End], marks: [Mark], flipTimers: [FlipTimer])>(([], [], [], [], [], []))

    var takes: [Take] { state.withLock { $0.takes } }
    var deliveries: [Delivery] { state.withLock { $0.deliveries } }
    /// Retires that found a bound session (each stopped before it ended one).
    var matches: [Match] { state.withLock { $0.matches } }

    func take(_ take: Take) { state.withLock { $0.takes.append(take) } }
    func deliver(_ delivery: Delivery) { state.withLock { $0.deliveries.append(delivery) } }
    func match(_ match: Match) { state.withLock { $0.matches.append(match) } }
    func end(_ end: End) { state.withLock { $0.ends.append(end) } }
    func mark(_ mark: Mark) { state.withLock { $0.marks.append(mark) } }
    func flipTimer(_ timer: FlipTimer) { state.withLock { $0.flipTimers.append(timer) } }
    /// Each flip timeout arm and cancel, in order.
    var flipTimers: [FlipTimer] { state.withLock { $0.flipTimers } }
    /// Each removal of a join answer's own-leave mark, in order.
    var marks: [Mark] { state.withLock { $0.marks } }
    /// Each actions end of `session` (an `.endSession` or `.endSuperseded` step), with both indexes read right after.
    func ends(of session: String) -> [End] { state.withLock { $0.ends.filter { $0.session == session } } }
    /// The server's ends of `session` (a retirement or a supersede: `endServerClosedSession`).
    func serverEnds(of session: String) -> [End] { ends(of: session).filter { $0.cause == "serverClosed" } }
    /// The other ends of `session`: the connection's own disconnect after the server's close.
    func laterEnds(of session: String) -> [End] { ends(of: session).filter { $0.cause != "serverClosed" } }

    /// Mail stepped inside another member's borrow: a check that found mail with budget left.
    var nestedReceipts: Int { takes.filter { $0.nested && $0.pending }.count }
    /// Mail stepped on the adapter's own entries.
    var ownReceipts: Int { takes.filter { !$0.nested && $0.pending }.count }
    func delivered(_ prefix: String, nested: Bool) -> Int {
        deliveries.filter { $0.nested == nested && $0.output.hasPrefix(prefix) }.count
    }
}

extension TransportAdapter {
    /// Installs `trace` on the adapter's core: its mailbox checks, its deliveries and its retire
    /// matches; `interceptsMatches` stops a matched retire before it ends a session.
    func traceBorrows(_ trace: BorrowTrace, interceptsMatches: Bool = false) {
        core.hooks.onMailboxCheckForTesting = { [weak self] in
            guard let self else { return }
            self.assumeIsolated { adapter in
                trace.take(.init(nested: adapter.core.binding?.nested == true, pending: !(adapter.mailbox?.isEmpty ?? true)))
            }
        }
        adapterTraceForTesting = { [weak self] event in
            guard let self else { return false }
            return self.assumeIsolated { adapter in
                let nested = adapter.core.binding?.nested == true
                switch event {
                case .delivery(let output):
                    trace.deliver(.init(nested: nested, output: "\(output)"))
                    return false
                case let .retireMatch(player, _, sessions):
                    trace.match(.init(nested: nested, player: player.rawValue, sessions: sessions.map(\.rawValue)))
                    return interceptsMatches
                case let .actionsEnded(session, cause, returned, index, records):
                    trace.end(.init(nested: nested, session: session.rawValue, cause: cause, returned: returned, index: index, records: records))
                    return false
                case let .ownLeaveMark(player, _, byRetire, removed):
                    trace.mark(.init(player: player.rawValue, byRetire: byRetire, removed: removed))
                    return false
                case let .flipTimer(arm, due):
                    trace.flipTimer(.init(arm: arm, due: due))
                    return false
                }
            }
        }
    }
}

extension TransportAdapter {
    /// Whether `session`'s end marker is still kept (`AdapterSessions.ended`).
    func endedSessionsContainForRetireTests(_ session: SessionID) -> Bool { sessionsRead { $0.ended.contains(session) } }
}

@Suite("A removal pending through a keeper step's port call is received after the borrow (#1625 PR C)")
struct NestedEntryRetirementTests {
    /// P5 (H2's kick, the guard gone): p2's removal is appended to the adapter's mailbox with its
    /// wake held, then a takeover of p1 runs the keeper's kick, whose port calls enter the adapter's
    /// core nested. The removal isn't stepped and nothing is retired inside the kick; the adapter's
    /// next own take receives it, retires p2's session once (4018) and records one clear of p2.
    /// Without the removal: nothing is received or retired at all.
    /// Mutants (each restores one receipt, delivery still deferred): M10 entry (`beginEntry`'s
    /// nested return), M10 dirty loop (the segment loop's `receives`).
    @Test("P5: no mail is received inside the kick; the removal retires its session once, after", arguments: [true, false])
    func pendingRemovalThroughTheKick(_ removal: Bool) async throws {
        let f = try await HostRemovalFixture(recording: true)
        _ = try await f.join("p1", session: "s1", client: "c1")
        let other = try await f.join("p2", session: "s2", client: "c2")
        let g2 = try #require(await f.generation("p2"), "control: no keeper entry for p2")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p2", client: "c2", session: "s2")
        _ = hold.park.takeAll()
        let appended = TestGate()
        defer { appended.open() }
        let trace = BorrowTrace()
        await f.adapter.traceBorrows(trace)
        let posting: Task<Bool, Never>? = removal
            ? Task { await f.adapter.postForTesting(.entryRemoved(PlayerID("p2"), g2), afterAppend: { await appended.arrive() }) }
            : nil
        if removal { #expect(await appended.waitForArrivals(1), "control: the removal wasn't appended") }
        let violations = await f.keeper.reentryViolationsForTesting
        _ = await f.counts()
        let clearsBefore = try await Self.recordedClears(of: "p2", f)
        // The takeover of p1: its kick's step calls the adapter in step.
        try await f.keeperJoin("p1", client: "c9", session: "s9")
        // Inside the kick: no receipt, no retirement.
        #expect(trace.nestedReceipts == 0, "mail was received inside the keeper's borrow: \(trace.takes)")
        #expect(trace.delivered("retireSessionsOfEntry", nested: true) == 0, "a retire ran inside the keeper's borrow")
        appended.open()
        _ = await posting?.value
        await f.takeNotices()
        #expect(f.keeper.failure == nil, "the land failed: \(String(describing: f.keeper.failure))")
        #expect(await f.keeper.reentryViolationsForTesting == violations, "a call re-entered the keeper inside its step")
        #expect(trace.nestedReceipts == 0, "mail was received inside a borrow after the kick: \(trace.takes)")
        #expect(trace.delivered("retireSessionsOfEntry", nested: true) == 0)
        _ = await f.counts()
        if removal {
            #expect(trace.ownReceipts >= 1, "the removal wasn't received on an own take")
            #expect(trace.delivered("retireSessionsOfEntry(p2", nested: false) == 1, "\(trace.deliveries)")
            #expect(await withinHangBound { await other.closed.waitForArrivals(1) }, "p2's session was never closed")
            #expect(await f.adapter.sessionsRemovedByHost == 1, "p2's session wasn't retired once")
            #expect(await other.closes == [SessionClose.Code.removedByHost])
            let clears = try await Self.recordedClears(of: "p2", f)
            #expect(clears == clearsBefore + 1, "not exactly one clear of p2 for the retire: \(clearsBefore) → \(clears)")
        } else {
            #expect(trace.delivered("retireSessionsOfEntry(p2", nested: false) == 0)
            let clears = try await Self.recordedClears(of: "p2", f)
            #expect(clears == clearsBefore, "a clear of p2 with no removal: \(clearsBefore) → \(clears)")
            #expect(await f.adapter.sessionsRemovedByHost == 0)
            #expect(await other.closes.isEmpty)
        }
    }
    /// The clear markers recorded for `player` so far (a recording fixture).
    private static func recordedClears(of player: String, _ f: HostRemovalFixture) async throws -> Int {
        await f.keeper.waitForRecorderSubmissionsForTesting()
        let recorder = try #require(await f.keeper.getReevaluationRecorder(), "control: the fixture doesn't record")
        return ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames()).filter { entry in
            if case .marker(let marker) = entry { return marker.kind == .clear && marker.playerID == player } else { return false }
        }.count
    }

    /// M10 dirty loop and M10 delivery: an output-producing nested entry inside the keeper's
    /// borrow. A join's flip commit runs in the keeper's sync phase, a port call, so its seam
    /// (`afterPlan`) runs inside the keeper's borrow. There a removal is posted (an edge, its wake
    /// a job that can't run inside) with mail budget left, then a nested entry emits an output
    /// (`runInCoreSegmentForTesting`), so the nested step's segment loop goes round. Inside: no
    /// mail received and nothing delivered. After the borrow: the output delivered once, the
    /// removal received on an own take, its session retired once (4018).
    /// Mutants: M10 dirty loop (the segment loop's `receives`) and M10 delivery (inline output
    /// delivery, `drainProducts`' `deferred`), each alone.
    @Test("M10: an output-producing nested entry in the keeper's borrow receives no mail and delivers after it")
    func outputProducingNestedEntry() async throws {
        let f = try await HostRemovalFixture()
        _ = try await f.join("p1", session: "s1", client: "c1")
        let other = try await f.join("p2", session: "s2", client: "c2")
        let g2 = try #require(await f.generation("p2"), "control: no keeper entry for p2")
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p2", client: "c2", session: "s2")
        _ = hold.park.takeAll()
        // An own entry first: the adapter's core takes its (empty) mailbox with a fresh budget.
        await f.takeNotices()
        let trace = BorrowTrace()
        await f.adapter.traceBorrows(trace)
        let inBorrow = Mutex<(nested: Bool, pending: Bool, budget: Int)?>(nil)
        await f.adapter.setCommitSeamForTesting(.afterPlan) { adapter in
            _ = adapter.post(.entryRemoved(PlayerID("p2"), g2))
            inBorrow.withLock {
                $0 = (adapter.core.binding?.nested == true, !(adapter.mailbox?.isEmpty ?? true), adapter.core.mailBudget)
            }
            adapter.runInCoreSegmentForTesting { _ in }
        }
        _ = try await f.join("p3", session: "s3", client: "c3")
        let seen = try #require(inBorrow.withLock { $0 }, "control: the flip commit's seam never ran")
        #expect(seen.nested, "control: the seam didn't run inside another member's borrow")
        #expect(seen.pending && seen.budget > 0, "control: no pending mail or no budget at the nested entry: \(seen)")
        await f.takeNotices()
        #expect(trace.nestedReceipts == 0, "mail was received inside the keeper's borrow: \(trace.takes)")
        #expect(trace.delivered("nestedEntryProbe", nested: true) == 0, "the nested output was delivered inside the borrow")
        #expect(trace.delivered("nestedEntryProbe", nested: false) == 1, "\(trace.deliveries)")
        #expect(trace.ownReceipts >= 1, "the removal wasn't received on an own take")
        #expect(trace.delivered("retireSessionsOfEntry(p2", nested: false) == 1, "\(trace.deliveries)")
        #expect(await withinHangBound { await other.closed.waitForArrivals(1) }, "p2's session was never closed")
        #expect(await other.closes == [SessionClose.Code.removedByHost])
        #expect(f.keeper.failure == nil, "the land failed: \(String(describing: f.keeper.failure))")
        // The detector saw the constructed output, under its seam's sanction, and nothing else.
        #expect(f.adapter.nestedOutputCountForTesting.sanctioned == 1)
        #expect(f.adapter.nestedOutputCountForTesting.count == 0)
    }

    /// The standing check (#1625 PR C, Review on K4): no nested entry into the adapter's core
    /// emits an output, over a representative set of keeper-step port calls: joins (in-step
    /// admission and the flip commit), a takeover's kick, a host removal and its retire, a
    /// disconnect and an action. A debug build stops at the first one (`NestedOutputCount`);
    /// this row names the rule where it is run.
    @Test("No nested entry into the adapter's core emits an output (join, kick, removal, disconnect, action)")
    func noNestedEntryEmitsAnOutput() async throws {
        let f = try await HostRemovalFixture(recording: true)
        _ = try await f.join("p1", session: "s1", client: "c1")
        let other = try await f.join("p2", session: "s2", client: "c2")
        // An action answered on s2.
        let key = HostRemovalActionGates.freshKey()
        let resolver = HostRemovalActionGates.gate(key)
        defer { resolver.open() }
        let before = await f.adapter.actionResponsesFinishedForTesting()
        let envelope = ActionEnvelope(typeIdentifier: String(describing: HostRemovalPendingAction.self),
                                      payload: AnyCodable(HostRemovalPendingAction(key: key)))
        await f.adapter.onMessage(try JSONEncoder().encode(TransportMessage.action(requestID: "A", action: envelope)), from: SessionID("s2"))
        try #require(await withinHangBound { await resolver.waitForArrivals(1) })
        resolver.open()
        try #require(await withinHangBound { await f.adapter.waitForActionResponsesFinishedForTesting(before + 1) })
        // A takeover of p1: the keeper's kick.
        try await f.keeperJoin("p1", client: "c9", session: "s9")
        // A host removal of p2, and its retire.
        try await f.keeperLeave("p2", client: "c2", session: "s2")
        await f.takeNotices()
        #expect(await withinHangBound { await other.closed.waitForArrivals(1) }, "p2's session was never closed")
        // A disconnect.
        _ = try await f.join("p3", session: "s3", client: "c3")
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s3")) })
        await f.takeNotices()
        #expect(f.keeper.failure == nil, "the land failed: \(String(describing: f.keeper.failure))")
        #expect(f.adapter.nestedOutputCountForTesting.count == 0)
        #expect(f.adapter.nestedOutputCountForTesting.sanctioned == 0)
    }
    // MARK: Action observations (P12, P6b)

    /// An awaiting action on `session`, its answer held at `.actionResponse` (its first arrival):
    /// the resolver ran, the adapter tracks the answer. Returns the hold and the finished count.
    private func seedHeldAction(_ f: HostRemovalFixture, on session: String) async throws -> (held: TestGate, finished: Int) {
        let key = HostRemovalActionGates.freshKey()
        let resolver = HostRemovalActionGates.gate(key)
        let held = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.actionResponse, arrival: 1) { await held.arrive() }.hook)
        let finished = await f.adapter.actionResponsesFinishedForTesting()
        let envelope = ActionEnvelope(typeIdentifier: String(describing: HostRemovalPendingAction.self),
                                      payload: AnyCodable(HostRemovalPendingAction(key: key)))
        await f.adapter.onMessage(try JSONEncoder().encode(TransportMessage.action(requestID: "x", action: envelope)), from: SessionID(session))
        try #require(await withinHangBound { await resolver.waitForArrivals(1) }, "control: the resolver never ran")
        resolver.open()
        try #require(await withinHangBound { await held.waitForArrivals(1) }, "control: the answer wasn't held")
        try #require(await f.adapter.pendingActionCountForTesting(SessionID(session)) == 1, "control: x isn't awaiting on \(session)")
        return (held, finished)
    }

    /// The request IDs of the action answers in `frames`, and of the errors that name one.
    private static func answerIDs(_ frames: [Data]) -> (answers: [String], errors: [String]) {
        var answers: [String] = [], errors: [String] = []
        for frame in frames {
            guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame) else { continue }
            switch message.payload {
            case .actionResponse(let payload): answers.append(payload.requestID)
            case .error(let payload): errors.append(payload.details?["requestID"]?.base as? String ?? "?")
            default: break
            }
        }
        return (answers, errors)
    }

    /// No action answer or error frame reached `connection`.
    private func noAnswer(_ connection: HostRemovalConnection) async -> Bool {
        for frame in await connection.sent {
            guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame) else { continue }
            if case .actionResponse = message.payload { return false }
            if case .error = message.payload { return false }
        }
        return true
    }

    /// P12, host removal (`keeperRemovalDropsHeldActionAnswer`): with the removal held, x is
    /// awaiting; the retirement's actions end counts 1 and leaves both indexes empty, once;
    /// after the late answer's release: one 4018 and no answer for x. The connection's own
    /// disconnect after the close ends its actions again and finds nothing.
    /// Mutants: retain x across the end, skip the end, end twice.
    @Test("P12: a host removal ends the session's actions once, emptying both indexes, before its close")
    func hostRemovalEndsActionsOnce() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let trace = BorrowTrace()
        await f.adapter.traceBorrows(trace)
        let (held, finished) = try await seedHeldAction(f, on: "s1")
        defer { held.open() }
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperLeave("p1", client: "c1", session: "s1")
        #expect(await f.adapter.pendingActionCountForTesting(SessionID("s1")) == 1, "before the removal's delivery: x is awaiting")
        #expect(trace.ends(of: "s1").isEmpty)
        hold.release()
        await f.takeNotices()
        #expect(trace.serverEnds(of: "s1") == [.init(nested: false, session: "s1", cause: "serverClosed", returned: 1, index: [], records: [])], "\(trace.ends(of: "s1"))")
        held.open()
        try #require(await withinHangBound { await f.adapter.waitForActionResponsesFinishedForTesting(finished + 1) })
        #expect(await withinHangBound { await connection.closed.waitForArrivals(1) })
        #expect(await connection.closes == [SessionClose.Code.removedByHost])
        #expect(await noAnswer(connection), "an answer for x reached the retired session")
        #expect(await f.adapter.actionTablesEmpty())
        #expect(trace.serverEnds(of: "s1").count == 1, "a second retirement: \(trace.ends(of: "s1"))")
        // The connection's own disconnect after the close: it ends the actions again and finds
        // nothing.
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        await f.takeNotices()
        #expect(trace.laterEnds(of: "s1") == [.init(nested: false, session: "s1", cause: "ownState", returned: 0, index: [], records: [])], "\(trace.ends(of: "s1"))")
        #expect(trace.serverEnds(of: "s1").count == 1)
    }

    /// P12, supersede (`serverEndTakeover`): a takeover's kick ends the old session inside the
    /// keeper's borrow, its removal held through the kick. The kick's actions end counts 1 and
    /// leaves both indexes empty while the removal is still pending; after: one 4017, no 4018,
    /// no answer for x, and no second end when the removal is received.
    @Test("P12: a takeover's kick ends the old session's actions once, before its removal is received")
    func kickEndsActionsOnce() async throws {
        let f = try await HostRemovalFixture()
        let connection = try await f.join("p1", session: "s1", client: "c1")
        let trace = BorrowTrace()
        await f.adapter.traceBorrows(trace)
        let (held, finished) = try await seedHeldAction(f, on: "s1")
        defer { held.open() }
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeperJoin("p1", client: "c9", session: "s9")
        #expect(!hold.parked.isEmpty, "control: the kick's removal wasn't held")
        // The kick's end, inside the keeper's borrow. (The transport may already have handled
        // the old connection's disconnect after its 4017: that later end is checked below.)
        #expect(trace.serverEnds(of: "s1") == [.init(nested: true, session: "s1", cause: "serverClosed", returned: 1, index: [], records: [])], "\(trace.ends(of: "s1"))")
        hold.release()
        await f.takeNotices()
        held.open()
        try #require(await withinHangBound { await f.adapter.waitForActionResponsesFinishedForTesting(finished + 1) })
        #expect(await withinHangBound { await connection.closed.waitForArrivals(1) })
        let closes = await connection.closes
        #expect(closes == [SessionClose.Code.superseded], "\(closes)")
        #expect(await noAnswer(connection), "an answer for x reached the superseded session")
        #expect(await f.adapter.sessionsRemovedByHost == 0)
        #expect(trace.serverEnds(of: "s1").count == 1, "a second end by the server: \(trace.ends(of: "s1"))")
        // The old connection's own disconnect after its 4017 (the transport's, or this one if it
        // hasn't come yet): it ends the actions again and finds nothing, once.
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        await f.takeNotices()
        #expect(trace.laterEnds(of: "s1") == [.init(nested: false, session: "s1", cause: "ownState", returned: 0, index: [], records: [])], "\(trace.ends(of: "s1"))")
        #expect(trace.serverEnds(of: "s1").count == 1)
    }

    /// P6b (stale action): x awaiting on s1, its answer held across s1's disconnect. Right after
    /// the disconnect's actions end, x is in neither index. With s1's end marker evicted, the
    /// late answer sends nothing (read at the adapter's outbound input, before the marker's
    /// filter); a fresh action y on s2 gets its answer and no error.
    @Test("P6b: a disconnect drops a held action from both indexes at once; a fresh action still succeeds")
    func disconnectDropsAHeldAction() async throws {
        let f = try await HostRemovalFixture()
        let first = try await f.join("p1", session: "s1", client: "c1")
        let other = try await f.join("p2", session: "s2", client: "c2")
        await f.adapter.setEndedSessionCapacityForTesting(1)
        await f.adapter.recordOutboundInputForTesting()
        let trace = BorrowTrace()
        await f.adapter.traceBorrows(trace)
        let (held, finished) = try await seedHeldAction(f, on: "s1")
        defer { held.open() }
        #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: SessionID("s1")) }, "the disconnect never ended")
        #expect(trace.ends(of: "s1") == [.init(nested: false, session: "s1", cause: "ownState", returned: 1, index: [], records: [])], "\(trace.ends(of: "s1"))")
        await f.adapter.endAndCloseSessionForTesting(SessionID("another"), code: 4010)
        #expect(await !f.adapter.endedSessionsContainForRetireTests(SessionID("s1")), "control: s1's end marker wasn't evicted")
        held.open()
        try #require(await withinHangBound { await f.adapter.waitForActionResponsesFinishedForTesting(finished + 1) })
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.actionTablesEmpty())
        // The late answer sends nothing: no frame for x reached the adapter's outbound path for s1
        // (recorded before the end marker's filter, which no longer holds s1), nor s1's connection.
        let s1Input = Self.answerIDs((await f.adapter.outboundInputForTesting?[SessionID("s1")] ?? []).map(\.data))
        #expect(s1Input.answers.isEmpty && s1Input.errors.isEmpty, "a frame for x was sent toward s1: \(s1Input)")
        #expect(await noAnswer(first), "an answer reached s1's connection")
        // A fresh action on s2 is answered.
        let key = HostRemovalActionGates.freshKey()
        let resolver = HostRemovalActionGates.gate(key)
        defer { resolver.open() }
        resolver.open()
        let envelope = ActionEnvelope(typeIdentifier: String(describing: HostRemovalPendingAction.self),
                                      payload: AnyCodable(HostRemovalPendingAction(key: key)))
        await f.adapter.onMessage(try JSONEncoder().encode(TransportMessage.action(requestID: "y", action: envelope)), from: SessionID("s2"))
        try #require(await withinHangBound { await f.adapter.waitForActionResponsesFinishedForTesting(finished + 2) })
        await f.adapter.waitForOutboundIdleForTesting()
        // Writer idle means handed to the transport. Wait for the socket drain too.
        await f.transport.flushSessionQueues()
        let s2 = Self.answerIDs(await other.sent)
        #expect(s2.answers == ["y"] && s2.errors.isEmpty, "s2's fresh action wasn't answered successfully: \(s2)")
        #expect(trace.ends(of: "s1").count == 1)
    }
}
#endif
