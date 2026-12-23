// Sources/SwiftStateTreeTransport/AdapterTestPort.swift
//
// The adapter's port for a test harness (#1626 part b, `Notes/plans/2026-12-16-settle-helper.md`),
// as `KeeperTestPort` is the keeper's: a settle of the adapter's turn core and the reads a
// fixture's settle needs of the executors around it. A harness reads the adapter through here,
// not through new `…ForTesting` hooks.

import Foundation
import SwiftStateTree
import SwiftStateTurns

/// How the adapter's core settled.
package enum AdapterSettleOutcome: Equatable, Sendable {
    case settled
    /// A debug freeze holds a span (`.freeze` is live).
    case frozen
    /// The bound ran out first.
    case hung
}

extension AdapterMachine {
    /// The keys that stay live while the adapter is at rest: `.joinAnswers`, `.land`,
    /// `.entryRetires` (#1623) and `.actionCompletions` (#1632) never end while the adapter lives,
    /// and `.lagTimer` is live while its timer runs, like a keeper's loop.
    /// The list is checked against the source by a row (`AdapterSettleKeysTests`): a key that a
    /// step starts and no step ends must be here.
    package static func isLiveAtRest(_ key: Key) -> Bool {
        switch key {
        case .joinAnswers, .land, .lagTimer, .entryRetires, .actionCompletions, .flipTimer: return true
        case .flow, .freeze, .freezeResume, .inboundDrain, .action: return false
        }
    }

    /// The names of `isLiveAtRest`'s keys, for the row that checks them against the source.
    package static let liveAtRestKeyNames: Set<String> = ["joinAnswers", "land", "lagTimer", "entryRetires", "actionCompletions", "flipTimer"]

    /// A harness's settle check of the adapter's core, in one read: settled when no mail waits,
    /// no released input is left for a later batch (no step of this machine parks one today), no
    /// attempt's request or reply is on its way, no untracked effect is in flight unless parked on a test gate, no disconnect's owed work is
    /// running, and no key is live but the ones live at rest. A committed disconnect's host work
    /// begins in its owed hand-off, and no settle check runs before the hand-off has finished
    /// (#1743), so a pending disconnect is always running host work here. `.frozen` while a
    /// debug freeze holds a span.
    static func harnessSettle(_ view: TurnSettleView<AdapterMachine>) -> AdapterSettleOutcome? {
        if view.isLive(.freeze) { return .frozen }
        let wake = view.hostWork[.joinReplyWake]
        let replyWakeParked = wake.outstanding > 0 && wake.busy == 0
        // A parked join-reply wake (mail mode, 1c-3 S5/S6) holds its reply in the mailbox, and the
        // mail behind it waits with it: at rest, as a parked answer's host work is by calls.
        guard !view.hasMail || replyWakeParked, !view.hasReleasedInput else { return nil }
        // Mail mode (#546 cut 1, A7): a request the keeper hasn't taken yet, or its reply on the way
        // back. One the keeper took is the keeper's to settle.
        guard view.outstandingReplies == 0 || replyWakeParked else { return nil }
        // A committed disconnect's owed work (plan D9, #1740 Q1): the disconnect's flow ended at
        // its commit, so no live key stands for it, only its host work, begun in the hand-off.
        // Parked work counts as at rest (`AdapterTestPort.parked`).
        guard view.hostWork[.leave].busy == 0 else { return nil }
        guard view.untrackedEffects - view.parkedUntracked == 0 else { return nil }
        guard !view.hasLiveKey(where: { !isLiveAtRest($0) }) else { return nil }
        return .settled
    }
}

/// A live adapter's port for a test harness.
package struct AdapterTestPort: Sendable {
    let adapter: TransportAdapter

    package init(adapter: TransportAdapter) { self.adapter = adapter }

    static func onNextSync(
        on adapter: isolated TransportAdapter, _ probe: @escaping @Sendable (isolated TransportAdapter) -> Void
    ) {
        adapter.beforeSyncPhaseForHarness = probe
    }

    /// Insert synchronously so a competing enqueue cannot slip in across an actor hop.
    static func holdWriter(_ writer: OutboundWriter, _ hold: @escaping @Sendable () async -> Void) {
        writer.barrierForHarness(hold)
    }

    /// Scope both injections to one retirement on the adapter's executor (both configurations).
    static func withSupersedeProbes(
        on adapter: isolated TransportAdapter, refusal: TransportAdapter.SupersedeRefusal?,
        afterPreflight: (@Sendable () -> Void)?, _ body: (isolated TransportAdapter) -> Void
    ) {
        adapter.supersedeRefusalForHarness = refusal
        adapter.afterSupersedePreflightForHarness = afterPreflight
        defer {
            adapter.supersedeRefusalForHarness = nil
            adapter.afterSupersedePreflightForHarness = nil
        }
        body(adapter)
    }

    /// Waits until the adapter's core is settled (`AdapterMachine.harnessSettle`), answered in the
    /// segment that leaves it so. `hung`: `bound` ran out first.
    package func settle(within bound: Duration) async -> AdapterSettleOutcome {
        let adapter = self.adapter
        let call = Task { await Self.settle(adapter) }
        let timer = Task { try? await safeTaskSleep(for: bound); call.cancel() }
        defer { timer.cancel() }
        return await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() } ?? .hung
    }

    private static func settle(_ adapter: isolated TransportAdapter) async -> AdapterSettleOutcome? {
        await adapter.waitForSettle(AdapterMachine.harnessSettle)
    }

    /// Waits until the membership lanes meet `check` (#546 B3-1c PR 4, plan D7): re-checked at
    /// each of the core's segment ends, so a test waits for an item's place (taken, queued,
    /// granted) as an event, with no hold in the flow. Bounded by `withinHangBound` at the caller.
    package func waitForLanes(_ check: @escaping @Sendable (MembershipLanesSnapshot) -> Bool) async {
        _ = await Self.waitForLanes(adapter, check)
    }

    private static func waitForLanes(_ adapter: isolated TransportAdapter, _ check: @escaping @Sendable (MembershipLanesSnapshot) -> Bool) async -> Bool? {
        await adapter.waitForSettle { view in
            check(MembershipLanesSnapshot(sessions: view.machine.sessionLanes, land: view.machine.landLane)) ? true : nil
        }
    }

    /// Waits until at least `count` disconnects have decided (`disconnectsDecided`), re-checked
    /// at each of the core's segment ends. Bounded by `withinHangBound` at the caller.
    package func waitForDisconnectsDecided(_ count: Int) async {
        _ = await Self.waitForDecided(adapter, count)
    }

    private static func waitForDecided(_ adapter: isolated TransportAdapter, _ count: Int) async -> Bool? {
        await adapter.waitForSettle { view in view.machine.disconnectsDecided >= count ? true : nil }
    }

    /// Waits until every decided disconnect's end has its keeper answer, by either path (#546
    /// 1c-3): no disconnect's owed work outstanding, no committed end the model still holds, no E
    /// out on a session's records, no reply in transit or posted and not taken, no mail, and no
    /// released input still to step. It returns at once when nothing was decided: wait for
    /// `waitForDisconnectsDecided(_:)` first. Bounded by `withinHangBound` at the caller.
    package func waitForEndsAnswered() async {
        _ = await Self.waitForEndsAnswered(adapter)
    }

    private static func waitForEndsAnswered(_ adapter: isolated TransportAdapter) async -> Bool? {
        await adapter.waitForSettle { view in
            let machine = view.machine
            guard view.hostWork[.leave].outstanding == 0, machine.disconnectTransfers.isEmpty,
                  !machine.sessions.attempts.hasEndOut, view.outstandingReplies == 0,
                  !view.hasMail, !view.hasReleasedInput else { return nil }
            return true
        }
    }

    /// Whether the land's permanent end latched the membership (`AdapterMachine.membershipEnded`).
    package var membershipEnded: Bool {
        get async { await Self.read(adapter) { $0.membershipEnded } }
    }

    /// Steps that latched the permanent end (`AdapterMachine.membershipEndSteps`).
    package var membershipEndSteps: Int {
        get async { await Self.read(adapter) { $0.membershipEndSteps } }
    }

    /// Disconnect callers the permanent end answered `.ended`, counted in its handoff.
    package var disconnectsEndedDelivered: Int {
        get async { await adapter.disconnectsEndedDelivered }
    }

    /// Each outstanding disconnect caller's answer, by key order: "ended", "success", "failure"
    /// or "pending" (plan D5's slots), read at once: a row asserts the answer before awaiting
    /// the caller, so its failure doesn't depend on a hang bound (Review s4 on #1740).
    package var disconnectAnswers: [String] {
        get async { await Self.answers(adapter) }
    }

    /// Counts the adapter's disconnects into `counters`, the test's own, apart from the shared
    /// profiler's window (plan D16).
    package func countDisconnects(into counters: TransportProfilerCounters) async {
        await Self.countDisconnects(adapter, counters)
    }

    private static func countDisconnects(_ adapter: isolated TransportAdapter, _ counters: TransportProfilerCounters) {
        adapter.disconnectProfilerCounters = counters
    }

    private static func answers(_ adapter: isolated TransportAdapter) -> [String] {
        answers(adapter, of: slots(adapter))
    }

    /// The outstanding disconnect callers' slots, kept past their callers' return.
    package struct DisconnectSlots: @unchecked Sendable {
        /// Read on the adapter only (`answers(of:)`).
        fileprivate let slots: [TransportAdapter.AnswerSlot<Void>]
    }

    /// Takes hold of the outstanding disconnect callers' slots, by key order, so a row can read
    /// what a caller it can't await (the router's forward) was answered, after it returned.
    package func outstandingDisconnectSlots() async -> DisconnectSlots {
        await Self.slots(adapter)
    }

    /// Each slot's answer, as `disconnectAnswers` names them.
    package func answers(of held: DisconnectSlots) async -> [String] {
        await Self.answers(adapter, of: held)
    }

    private static func slots(_ adapter: isolated TransportAdapter) -> DisconnectSlots {
        DisconnectSlots(slots: adapter.disconnectSlots.keys.sorted().compactMap { adapter.disconnectSlots[$0] })
    }

    private static func answers(_ adapter: isolated TransportAdapter, of held: DisconnectSlots) -> [String] {
        held.slots.map { answer($0.result) }
    }

    private static func answer(_ result: Result<Void, any Error>?) -> String {
        switch result {
        case nil: "pending"
        case .success?: "success"
        case .failure(let error)?: (error as? MembershipItemRefused) == .ended ? "ended" : "failure"
        }
    }

    /// Committed disconnect ends the model still holds (`disconnectTransfers`).
    package var disconnectTransfers: Int {
        get async { await Self.read(adapter) { $0.disconnectTransfers.count } }
    }

    /// Disconnects' owed work outstanding (`HostWorkCategory.leave`, plan D9, D13b).
    package var leaveWork: Int {
        get async { await adapter.hostWork[.leave].outstanding }
    }

    /// What one settle evaluation sees of the disconnects' owed work (plan D13).
    package struct LeaveSettleView: Equatable, Sendable {
        /// Disconnects whose `detach` committed.
        package let decided: Int
        /// Committed ends whose first answered entry hasn't run (`pendingDisconnectTransfers`).
        package let pending: Int
        /// Their host work outstanding (`HostWorkCategory.leave`).
        package let outstanding: Int
    }

    /// Runs `observe` at every settle evaluation until it returns true (plan D13). The waiter is
    /// registered in the actor job of the first evaluation, before any other adapter call.
    package func observeLeaveSettle(until observe: @escaping @Sendable (LeaveSettleView) -> Bool) async {
        _ = await Self.observeLeaveSettle(adapter, observe)
    }

    private static func observeLeaveSettle(_ adapter: isolated TransportAdapter, _ observe: @escaping @Sendable (LeaveSettleView) -> Bool) async -> Bool? {
        await adapter.waitForSettle { view in
            let machine = view.machine
            return observe(LeaveSettleView(decided: machine.disconnectsDecided, pending: machine.pendingDisconnectTransfers,
                                           outstanding: view.hostWork[.leave].outstanding)) ? true : nil
        }
    }

    /// The attempts' requests made so far (mail mode, #546 cut 1, A7): a settle over both cores
    /// compares it, since one made after the keeper was read is the keeper's work again.
    package var attemptRequestsMade: UInt64 {
        get async { await Self.read(adapter) { $0.sessions.attempts.lastToken } }
    }

    /// `harnessSettle`'s answer now, without waiting: nil when the core isn't settled.
    package var settleNow: AdapterSettleOutcome? {
        get async { await Self.settleNow(adapter) }
    }

    private static func settleNow(_ adapter: isolated TransportAdapter) async -> AdapterSettleOutcome? {
        await adapter.waitForSettle { view -> AdapterSettleOutcome?? in .some(AdapterMachine.harnessSettle(view)) } ?? nil
    }

    /// Disconnects whose `detach` committed (`AdapterMachine.disconnectsDecided`).
    package var disconnectsDecided: Int {
        get async { await Self.read(adapter) { $0.disconnectsDecided } }
    }

    private static func read<T: Sendable>(_ adapter: isolated TransportAdapter, _ body: (AdapterMachine) -> T) -> T {
        adapter.core.read { body($0) }
    }

    package var joinWork: HostWorkSnapshot {
        get async { await adapter.hostWork }
    }

    package func waitForJoinAnswerWorkAtRest() async {
        _ = await adapter.waitForSettle { $0.hostWork.isAtRest ? true : nil }
    }

    /// Runs a test hold's `body` parked: while `isHeld` is true, the work stopped at the hold is
    /// at rest for a settle. A row that holds the join answer's work (`.keeperJoinOutcome`,
    /// `.joinFollowUpStarted`) wraps its hold in this (`parked(on:)` for a `TestGate`); a hook that
    /// only passes through doesn't, so it never counts as at rest (Review S2 on #1640).
    /// `isHeld` is read at each settle's busy count, synchronously: it must turn false in the
    /// segment that releases the hold (a gate's `open()`), so a settle after the release waits
    /// for the work the hold let go, not only for the body's return (Review-2 on #1654).
    package func parked(while isHeld: @escaping @Sendable () -> Bool, _ body: @Sendable () async -> Void) async {
        guard let work = JoinWorkContext.current,
              let park = await adapter.parkHostWork(work, owner: 0, while: isHeld) else {
            preconditionFailure("a parked join hold must identify its outstanding work")
        }
        await body()
        await adapter.releaseHostWorkPark(park)
    }

    /// Failed lands' close commands owed (`AdapterMachine.landFailureCloses`).
    package var landFailureCloses: UInt64 {
        get async { await Self.read(adapter) { $0.landFailureCloses } }
    }

    /// Failure close commands that ran, an empty one included.
    package var landFailureCloseLaunches: Int {
        get async { await adapter.landFailureCloseLaunches }
    }

    /// Failure closes launched and not yet taken by the call that awaits them.
    package var landFailureCloseTasks: Int {
        get async { await adapter.landFailureCloseTasks.count }
    }

    /// Detached closes (`closeSessionDetached`) not yet returned from the transport.
    package var detachedClosesInFlight: Int {
        get async { await adapter.detachedClosesInFlight }
    }

    /// Returns once every detached close has returned.
    package func waitForDetachedClosesIdle() async {
        await adapter.waitForDetachedClosesIdle()
    }

    /// Elements the outbound writer holds and hasn't handed to the transport.
    package var outboundQueuedElements: Int { adapter.outboundWriter.queuedElements }

    /// Returns once the outbound writer has handed every queued element to the transport.
    package func waitForOutboundIdle() async {
        await adapter.waitForOutboundIdleForTesting()
    }
}

extension HostWorkCategory {
    static let joinAnswer = HostWorkCategory()
    static let joinFollowUp = HostWorkCategory()
    /// A mail-mode adapter's join-reply wake while it passes the answer holds (DEBUG,
    /// `installJoinReplyWakeHolds`): the answer is the reply waiting in the mailbox, and this work
    /// stands for it, so a row's `parked(while:)` hold parks it as it parks a calls answer's.
    static let joinReplyWake = HostWorkCategory()
    /// A disconnect's owed work (#546 B3-1c PR 4, plan D9): from its launch until its task exits.
    static let leave = HostWorkCategory()
}

enum JoinWorkContext {
    @TaskLocal static var current: HostWork?
}

