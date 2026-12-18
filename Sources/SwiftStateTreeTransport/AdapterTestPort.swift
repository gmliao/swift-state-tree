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
    /// no untracked effect is in flight unless parked on a test gate, and no key is live but the
    /// ones live at rest. `.frozen` while a debug freeze holds a span.
    static func harnessSettle(_ view: TurnSettleView<AdapterMachine>) -> AdapterSettleOutcome? {
        if view.isLive(.freeze) { return .frozen }
        guard !view.hasMail else { return nil }
        guard view.untrackedEffects - view.parkedUntracked == 0 else { return nil }
        guard !view.hasLiveKey(where: { !isLiveAtRest($0) }) else { return nil }
        return .settled
    }
}

/// Ledgerless harness transports can observe consumption without implementing a WebSocket index.
protocol AdapterHarnessMappingSink: Transport {
    func recordMapping(_ session: SessionID, player: PlayerID, generation: UInt64?) async
}

/// A live adapter's port for a test harness.
package struct AdapterTestPort: Sendable {
    let adapter: TransportAdapter

    package init(adapter: TransportAdapter) { self.adapter = adapter }

    /// Exercise the real handoff, including a nested send from a keeper sync step.
    static func decideMapping(
        on adapter: isolated TransportAdapter, session: SessionID, player: PlayerID, generation: UInt64?
    ) -> Bool {
        adapter.checkedSend(.registerMappingForHarness(session, player, generation), in: adapter.domain)
    }

    static func onNextSync(
        on adapter: isolated TransportAdapter, _ probe: @escaping @Sendable (isolated TransportAdapter) -> Void
    ) {
        adapter.beforeSyncPhaseForHarness = probe
    }

    /// Insert synchronously so a competing enqueue cannot slip in across an actor hop.
    static func holdWriter(_ writer: OutboundWriter, _ hold: @escaping @Sendable () async -> Void) {
        writer.barrierForHarness(hold)
    }

    #if DEBUG
    /// Scope both injections to one retirement on the adapter's executor.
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
    #endif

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

    /// The join answers' work outside both cores, not parked: the owed calls (2e: they run after
    /// the answer) and the outcomes not yet posted as `.joinAnswered`.
    package var joinAnswerWorkBusy: Int {
        get async { await adapter.joinAnswerWorkBusy }
    }

    /// Returns once that work is done or parked.
    package func waitForJoinAnswerWorkAtRest() async {
        await adapter.waitForJoinAnswerWorkAtRest()
    }

    /// Runs a test hold's `body` parked: while `isHeld` is true, the work stopped at the hold is
    /// at rest for a settle. A row that holds the join answer's work (`.keeperJoinOutcome`,
    /// `.registrationBound`) wraps its hold in this (`parked(on:)` for a `TestGate`); a hook that
    /// only passes through doesn't, so it never counts as at rest (Review S2 on #1640).
    /// `isHeld` is read at each settle's busy count, synchronously: it must turn false in the
    /// segment that releases the hold (a gate's `open()`), so a settle after the release waits
    /// for the work the hold let go, not only for the body's return (Review-2 on #1654).
    package func parked(while isHeld: @escaping @Sendable () -> Bool, _ body: @Sendable () async -> Void) async {
        let id = await adapter.parkTestHold(while: isHeld)
        await body()
        await adapter.unparkTestHold(id)
    }

    /// Detached closes (`closeSessionDetached`) not yet returned from the transport.
    package var detachedClosesInFlight: Int {
        get async { await adapter.detachedClosesInFlight }
    }

    /// Returns once every detached close has returned.
    package func waitForDetachedClosesIdle() async {
        await adapter.waitForDetachedClosesIdle()
    }

    /// Retires deferred from inside a keeper step (#1623) and not yet run.
    package var deferredRetiresPending: Int {
        get async { await adapter.deferredRetiresPending }
    }

    /// Returns once no retire is deferred.
    package func waitForDeferredRetiresRun() async {
        await adapter.waitForDeferredRetiresRun()
    }

    /// Elements the outbound writer holds and hasn't handed to the transport.
    package var outboundQueuedElements: Int { adapter.outboundWriter.queuedElements }

    /// Returns once the outbound writer has handed every queued element to the transport.
    package func waitForOutboundIdle() async {
        await adapter.waitForOutboundIdleForTesting()
    }
}
