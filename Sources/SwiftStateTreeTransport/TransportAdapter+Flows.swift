import Foundation
import Synchronization
import SwiftStateTree
import SwiftStateTurns

// B2-1 (#546, Notes/plans/2026-12-09-b2-adapter-chains.md): the adapter's two background syncs as
// flows on its turn core (#954). The machine (`AdapterMachine`) begins and ends them; this file
// holds their definitions, the behavior that carries them, and the access a worker acts through.

/// The flows' names: the machine ends the lag syncs by name.
package enum AdapterFlows {
    /// The behind-commit repair: a ticket now, a sync after `followUpDelay` under it.
    package static let repair = "repair"
    /// The lag timer's sync request: a ticket, then a sync under it.
    package static let lagSync = "lagSync"
    /// A join's end: its session's lane only (B3-1).
    package static let sessionItem = "membershipSession"
    /// Any other membership item: its session's lane, then the land-wide `.membership` lane
    /// (B3-1's interim).
    package static let landWideItem = "membershipLandWide"
}

/// A sync ticket is a flow's value: the repair carries it across its delay.
extension Ticket: FlowValue where Key == SyncBindingKey {}

/// What a worker's act gets from the adapter (D64): the two keeper calls a background sync makes,
/// through the adapter, on their shared executor. Not `Sendable`, and it keeps the adapter
/// private: a worker can't send to the adapter or keep it.
package struct AdapterAccess {
    private unowned let adapter: TransportAdapter

    fileprivate init(_ adapter: TransportAdapter) { self.adapter = adapter }

    /// The keeper's sync ticket for this adapter (`AdapterKeeperPort.syncTurnTicket(via:)`).
    package func syncTurnTicket() -> SyncTurnTicket? {
        adapter.assumeIsolated { $0.keeperSyncTurnTicket() }
    }

    /// One sync-only turn on the keeper under `ticket` (`AdapterKeeperPort.syncTurnNow`).
    package func syncTurnNow(reason: SyncTurnReason, ticket: SyncTurnTicket) -> InTurnSyncResult {
        adapter.assumeIsolated { $0.keeperSyncTurnNow(reason: reason, ticket: ticket) }
    }
}

@available(*, unavailable) extension AdapterAccess: Sendable {}

/// No children: `Mirror(reflecting:)` doesn't hand out the adapter (D64's limits).
extension AdapterAccess: CustomReflectable {
    package var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

/// The adapter's hold points, where a flow's worker reaches them (tests install the hook).
package final class AdapterHoldBox: @unchecked Sendable {
    private let lock = NSLock()
    private var holds = HoldPoints<TransportAdapterHoldPoint>()

    func install(_ hook: (@Sendable (TransportAdapterHoldPoint) async -> Void)?) {
        lock.withLock { holds.install(hook) }
    }

    func at(_ point: TransportAdapterHoldPoint) async {
        let holds = lock.withLock { self.holds }
        await holds.at(point)
    }

    #if DEBUG
    /// Tests: for each lag sync's `onDrain` (an exit body), whether it ran inside a commit's
    /// part 3 (`FlowTripwire.isCommitting`); none may (#954 §4.8, Review on #1246).
    private var lagSyncDrains: [Bool] = []

    func noteLagSyncDrain() {
        let committing = FlowTripwire.isCommitting
        lock.withLock { lagSyncDrains.append(committing) }
    }

    var lagSyncDrainsCommitting: [Bool] { lock.withLock { lagSyncDrains } }
    #endif
}

/// The adapter machine's behavior: its flows and what their workers read.
package final class AdapterFlowBehavior: Sendable {
    package let definitions: [FlowDefinition<AdapterMachine>]
    let repairStart: FlowStart<AdapterMachine, FlowTrigger, Bool>
    let lagSyncStart: FlowStart<AdapterMachine, FlowTrigger, UInt64>
    let sessionItemStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let landWideItemStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let holds = AdapterHoldBox()
    /// The membership items' boxes, which their flows' last worker reaches.
    let membershipItems = MembershipItems()
    #if DEBUG
    /// Tests: what a `.nestedEntryProbe` step runs (`TransportAdapter.nestedEntryProbeForTesting`).
    private let nestedEntryProbe = Mutex<(@Sendable () -> Void)?>(nil)

    func setNestedEntryProbe(_ probe: (@Sendable () -> Void)?) {
        nestedEntryProbe.withLock { $0 = probe }
    }

    func runNestedEntryProbe() {
        nestedEntryProbe.withLock { $0 }?()
    }
    #endif

    init(followUpDelay: Duration) {
        let holds = holds
        var set = FlowSet<AdapterMachine>()
        repairStart = set.add(Self.repair(followUpDelay: followUpDelay, holds: holds))
        lagSyncStart = set.add(Self.lagSync(holds: holds))
        let items = membershipItems
        sessionItemStart = set.add(Self.sessionItem(items: items))
        landWideItemStart = set.add(Self.landWideItem(items: items))
        definitions = set.definitions
    }

    /// The behind-commit repair: the ticket is taken first, so a repair armed under an older
    /// binding retires without a turn; then the delay, then the sync.
    private static func repair(followUpDelay: Duration, holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowTrigger, Bool> {
        AdapterMachine.flow(AdapterFlows.repair, trigger: Bool.self)
            .prepare("ticket", resolving: SyncTurnTicket?.self, yields: SyncTurnTicket?.self) { _, _ in true } run: { _, worker in
                await worker.act { access in access.syncTurnTicket() } ?? nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ticket, _ in ticket }
            .after("delay", delay: followUpDelay)
            .prepare("sync", resolving: Bool.self, yields: Bool.self) { _, ticket in ticket } run: { ticket, worker in
                await holds.at(.failedPlanFollowUp)
                guard let ticket else { return false }
                return await worker.act { access in _ = access.syncTurnNow(reason: .behindCommitRepair, ticket: ticket) } != nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ran, _ in ran }
            .onDrain { _, _ in .done(false) }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .end()
    }

    /// The lag timer's sync request for an epoch: a ticket, the hold, then the sync. The epoch's
    /// end (`.endLagSyncs`) ends it, so a worker of an older epoch acts on nothing.
    private static func lagSync(holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowTrigger, UInt64> {
        AdapterMachine.flow(AdapterFlows.lagSync, trigger: UInt64.self)
            .prepare("sync", resolving: Bool.self, yields: Bool.self) { _, epoch in epoch } run: { _, worker in
                let ticket = await worker.act { access in access.syncTurnTicket() } ?? nil
                await holds.at(.syncLagTimerSync)
                guard let ticket else { return false }
                return await worker.act { access in _ = access.syncTurnNow(reason: .lagTimer, ticket: ticket) } != nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ran, _ in ran }
            .onDrain { _, _ in
                #if DEBUG
                holds.noteLagSyncDrain()
                #endif
                return .done(false)
            }
            .unsuperseded()
            .uncancellable()
            .onFailure { _, _, error in .failed(error) }
            .end()
    }
}

extension AdapterFlowBehavior {
    /// The session lane's first link: take it or queue (plan §3.1.1). A join start of an ended
    /// epoch is refused here (G1's intake fence).
    private static func laneLink(
        _ flow: Flow<AdapterMachine, FlowCaller, MembershipItem, MembershipItem, FlowCallerWaits<AdapterMachine>>
    ) -> Flow<AdapterMachine, FlowCaller, MembershipItem, Gated<MembershipItem>, FlowCallerWaits<AdapterMachine>> {
        flow
            .validate("lane", yields: MembershipItem.self, acquires: MembershipHolds.session) { model, item -> FlowVerdict<Bool> in
                if item.joinStart, item.epoch != model.membershipEpoch { return .refuse(MembershipItemRefused.epochEnded) }
                return .accept(model.sessionLaneIsFree(item.session))
            } apply: { model, item, free in
                model.takeOrQueueSessionLane(item, free: free)
                return item
            }
            // A stale wake (a release with no handoff) re-parks; the handoff wakes once.
            .gate("laneWait", yields: MembershipItem.self, maxRuns: 64) { model, item, _ in
                model.sessionLanes[item.session]?.owner == item.id ? .open(item) : .wait(.lane(item.id))
            }
    }

    /// A join's end: its session's lane, then its body.
    static func sessionItem(items: MembershipItems) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLink(AdapterMachine.flow(AdapterFlows.sessionItem, call: MembershipItem.self))
            .validate("run", yields: UInt64.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { model, gated, _ in
                model.membershipRunning.insert(gated.value.id)
                return gated.value.id
            }
            .prepare("body", resolving: Bool.self, yields: Bool.self) { _, id in id } run: { id, _ in
                await items.run(id)
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ran, _ in ran }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its callers ignore cancellation (`enqueueMembership`).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session)
            .end()
    }

    /// Any other item: its session's lane, then `.membership` (the fixed order), then its body.
    static func landWideItem(items: MembershipItems) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLink(AdapterMachine.flow(AdapterFlows.landWideItem, call: MembershipItem.self))
            .validate("membership", yields: MembershipItem.self, acquires: MembershipHolds.land) { model, _ -> FlowVerdict<Bool> in
                .accept(model.landLane.isFree)
            } apply: { model, gated, free in
                model.takeOrQueueLandLane(gated.value, free: free)
                return gated.value
            }
            .gate("membershipWait", yields: MembershipItem.self, maxRuns: 64) { model, item, _ in
                model.landLane.owner == item.id ? .open(item) : .wait(.landLane(item.id))
            }
            .validate("run", yields: UInt64.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { model, gated, _ in
                model.membershipRunning.insert(gated.value.id)
                return gated.value.id
            }
            .prepare("body", resolving: Bool.self, yields: Bool.self) { _, id in id } run: { id, _ in
                await items.run(id)
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ran, _ in ran }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its callers ignore cancellation (`enqueueMembership`).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session, MembershipHolds.land)
            .end()
    }
}

extension TransportAdapter: FlowFenceHost {
    package func withAccess<T: Sendable>(_ body: (borrowing AdapterAccess) -> T) -> T {
        body(AdapterAccess(self))
    }

    #if DEBUG
    /// Where the nested-entry probe calls into the adapter's core from.
    package enum NestedEntryProbe: Sendable, CaseIterable {
        /// Inside a `read` of the core.
        case read
        /// Inside a step (`handle`).
        case step
        /// Inside the core's segment (`flush`).
        case segment
        /// Inside a `read` opened in the core's segment (`flush`): a send queues there.
        case readInSegment
    }

    /// Tests: makes an entry of `kind` into the core from inside the core's work at `probe`, and
    /// returns whether `refusesNestedCoreEntry` refused it.
    package func nestedEntryProbeForTesting(_ probe: NestedEntryProbe, _ kind: CoreEntryKind) -> Bool {
        nestedEntryProbeRefused = nil
        nestedEntryProbeKind = kind
        switch probe {
        case .read:
            core.read { _ in noteNestedEntryProbe() }
        case .step:
            flowBehavior.setNestedEntryProbe { [weak self] in
                // The probe step calls the adapter on its executor, as a nested entry would.
                self?.assumeIsolated { $0.noteNestedEntryProbe() }
            }
            defer { flowBehavior.setNestedEntryProbe(nil) }
            send(.nestedEntryProbe(emits: false))
        case .segment:
            send(.nestedEntryProbe(emits: true))
        case .readInSegment:
            nestedEntryProbeInRead = true
            defer { nestedEntryProbeInRead = false }
            send(.nestedEntryProbe(emits: true))
        }
        return nestedEntryProbeRefused ?? false
    }

    /// The probe's entry, from a read, a step or `flush`. Each kind is one the actor makes: a
    /// lag query, the send that ends the lag syncs (none live here), a lag read.
    func noteNestedEntryProbe() {
        switch nestedEntryProbeKind {
        case .query: nestedEntryProbeRefused = lagQuery("nestedEntryProbe", .lagEndAll) == nil
        case .send: nestedEntryProbeRefused = !coreSend("nestedEntryProbe", .endLagSyncs)
        case .read: nestedEntryProbeRefused = lagRead("nestedEntryProbe") { _ in true } == nil
        }
    }
    #endif

}
