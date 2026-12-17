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

    private let state = Mutex<(takes: [Take], deliveries: [Delivery], matches: [Match])>(([], [], []))

    var takes: [Take] { state.withLock { $0.takes } }
    var deliveries: [Delivery] { state.withLock { $0.deliveries } }
    /// Retires that found a bound session (each stopped before it ended one).
    var matches: [Match] { state.withLock { $0.matches } }

    func take(_ take: Take) { state.withLock { $0.takes.append(take) } }
    func deliver(_ delivery: Delivery) { state.withLock { $0.deliveries.append(delivery) } }
    func match(_ match: Match) { state.withLock { $0.matches.append(match) } }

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
        core.hooks.onMailboxCheckForTesting = { [unowned self] in
            self.assumeIsolated { adapter in
                trace.take(.init(nested: adapter.core.binding?.nested == true, pending: !(adapter.mailbox?.isEmpty ?? true)))
            }
        }
        adapterTraceForTesting = { [unowned self] event in
            self.assumeIsolated { adapter in
                let nested = adapter.core.binding?.nested == true
                switch event {
                case .delivery(let output):
                    trace.deliver(.init(nested: nested, output: "\(output)"))
                    return false
                case let .retireMatch(player, _, sessions):
                    trace.match(.init(nested: nested, player: player.rawValue, sessions: sessions.map(\.rawValue)))
                    return interceptsMatches
                }
            }
        }
    }
}

@Suite("A removal pending through a keeper step's port call is received after the borrow (#1625 PR C)")
struct NestedEntryRetirementTests {
    /// P5 (H2's kick, the guard gone): p2's removal is appended to the adapter's mailbox with its
    /// wake held, then a takeover of p1 runs the keeper's kick, whose port calls enter the adapter's
    /// core nested. The removal isn't stepped and nothing is retired inside the kick; the adapter's
    /// next own take receives it, retires p2's session once (4018) and records one clear.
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
        let streamBefore = await f.keeper.syncStreamCounterForTesting()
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
            #expect(await f.keeper.syncStreamCounterForTesting() > streamBefore, "the retire's clear wasn't recorded")
        } else {
            #expect(trace.delivered("retireSessionsOfEntry(p2", nested: false) == 0)
            #expect(await f.adapter.sessionsRemovedByHost == 0)
            #expect(await other.closes.isEmpty)
        }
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
}
#endif
