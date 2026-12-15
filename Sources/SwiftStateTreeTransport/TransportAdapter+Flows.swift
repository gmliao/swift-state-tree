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
    /// A disconnect's leave chain (B3-1b): its lanes, `detach`, then `keeperLeave`, the commit
    /// and the last link.
    package static let disconnect = "disconnect"
    /// A registration's chain (#546 B3-1): its lanes, `read`, `transport`, then `bind`, the
    /// commit and the last link.
    package static let register = "register"
    /// A join's end (#546 B3-2a): its lanes, `decide`, `transport`, then `bind`, the commit and
    /// the last link.
    package static let joinEnd = "joinEnd"
    /// A join's start (#546 B3-2b): its lanes, then `run`, the commit, and `start`, the last link.
    package static let joinStart = "joinStart"
    /// A join's flip timeout (#546 B3-2c): its lanes, then `run`, the commit, and `timeout`, the
    /// last link.
    package static let flipTimeout = "flipTimeout"
}

/// A sync ticket is a flow's value: the repair carries it across its delay.
extension Ticket: FlowValue where Key == SyncBindingKey {}

/// What a worker's act gets from the adapter (D64): the two keeper calls a background sync makes,
/// through the adapter, on their shared executor. Not `Sendable`, and it keeps the adapter
/// private: a worker can't send to the adapter or keep it.
package struct AdapterAccess {
    private unowned let adapter: TransportAdapter

    fileprivate init(_ adapter: TransportAdapter) { self.adapter = adapter }

    /// The keeper's sync ticket for this adapter (`AdapterKeeperPort.syncTurnTicket(attachment:)`).
    package func syncTurnTicket() -> SyncTurnTicket? {
        adapter.assumeIsolated { $0.keeperSyncTurnTicket() }
    }

    /// One sync-only turn on the keeper under `ticket` (`AdapterKeeperPort.syncTurnNow`).
    package func syncTurnNow(reason: SyncTurnReason, ticket: SyncTurnTicket) -> InTurnSyncResult {
        adapter.assumeIsolated { $0.keeperSyncTurnNow(reason: reason, ticket: ticket) }
    }

    /// A disconnect's first part, on the adapter's state (`disconnectDetach`, B3-1b's interim:
    /// the state stays on the actor until B3-1c, reached only through fenced acts).
    package func disconnectDetach(sessionID: SessionID, clientID: ClientID, generation: UInt64?) -> LeavePlan {
        adapter.assumeIsolated { $0.disconnectDetach(sessionID: sessionID, clientID: clientID, generation: generation) }
    }

    /// A disconnect's clear after the keeper's leave (`disconnectClear`, G6's re-read).
    package func disconnectClear(_ plan: LeavePlan, leaveFailure: (any Error)?) {
        adapter.assumeIsolated { $0.disconnectClear(plan, leaveFailure: leaveFailure) }
    }

    /// A registration's checks after the keeper's read (`registerCheck`, #546 B3-1).
    package func registerCheck(_ item: MembershipItem, read: KeeperEntryRead, noticeTicket: UInt64?) -> RegisterPlan {
        adapter.assumeIsolated { $0.registerCheck(item, read: read, noticeTicket: noticeTicket) }
    }

    /// A registration's bind after the transport's answer (`registerBind`, rows c and e):
    /// whether the transport's mapping must be undone.
    package func registerBind(_ plan: RegisterPlan) -> TransportAdapter.RegisterBindResult {
        adapter.assumeIsolated { $0.registerBind(plan) }
    }

    /// A flip timeout's act (`flipTimeoutAct`, #546 B3-2c).
    package func flipTimeoutAct(_ item: MembershipItem) {
        adapter.assumeIsolated { $0.flipTimeoutAct(item) }
    }

    /// A join start's checks, record, keeper join and completion (`joinStartAct`, #546 B3-2b),
    /// after the transport's answer to its map (1c-2a).
    package func joinStartAct(_ item: MembershipItem, mapped: JoinStartMapping) -> KeeperJoinHandle? {
        adapter.assumeIsolated { $0.joinStartAct(item, mapped: mapped) }
    }

    /// A join end's checks up to its registration (`joinEndDecide`, #546 B3-2a).
    package func joinEndDecide(_ item: MembershipItem) -> JoinEndPlan {
        adapter.assumeIsolated { $0.joinEndDecide(item) }
    }

    /// A join end's admission after the keeper's entry read, for a join the keeper didn't admit
    /// in its step (`joinEndAdmit`).
    package func joinEndAdmit(_ plan: JoinEndPlan, entry: Epoch?) -> JoinEndPlan {
        adapter.assumeIsolated { $0.joinEndAdmit(plan, entry: entry) }
    }

    /// A join end's bind after the transport's answer (`joinEndBind`): what the worker does next.
    package func joinEndBind(_ plan: JoinEndPlan) -> JoinEndFollowUp {
        adapter.assumeIsolated { $0.joinEndBind(plan) }
    }

    /// The closed admission's undo before the keeper's leave (`joinEndUndoClosed`).
    package func joinEndUndoClosed(_ plan: JoinEndPlan) {
        adapter.assumeIsolated { $0.joinEndUndoClosed(plan) }
    }

    /// The closed admission's undo after the keeper's leave (`joinEndClearPlayer`).
    package func joinEndClearPlayer(_ plan: JoinEndPlan) {
        adapter.assumeIsolated { $0.joinEndClearPlayer(plan) }
    }

    /// A join end's leave failure, logged (`logJoinEndLeaveFailure`).
    package func logJoinEndLeaveFailure(_ plan: JoinEndPlan, _ error: any Error) {
        adapter.assumeIsolated { $0.logJoinEndLeaveFailure(plan, error) }
    }

    /// A join end's last act (`joinEndFinish`): the record goes, and the slot is released.
    package func joinEndFinish(_ plan: JoinEndPlan) {
        adapter.assumeIsolated { $0.joinEndFinish(plan) }
    }
}

@available(*, unavailable) extension AdapterAccess: Sendable {}

/// What a join end's bind leaves its worker to do after the act (#546 B3-2a): the calls its
/// answer needs, made after the commit's act, outside the adapter.
package struct JoinEndFollowUp: Sendable, Equatable {
    /// Undo the mapping this chain inserted: the bind refused, or didn't run.
    package var undoMapping = false
    /// Leave the keeper's entry of this generation: the admission ended (Review 6291879680 S).
    package var leaveGeneration: Epoch? = nil
    /// Undo the closed admission (`joinEndUndoClosed`, the entry's leave, `joinEndClearPlayer`).
    package var undoClosed = false
    /// Request the in-turn join's sync (`requestJoinSyncTurn`).
    package var requestSync = false

    package init(undoMapping: Bool = false, leaveGeneration: Epoch? = nil, undoClosed: Bool = false, requestSync: Bool = false) {
        self.undoMapping = undoMapping
        self.leaveGeneration = leaveGeneration
        self.undoClosed = undoClosed
        self.requestSync = requestSync
    }
}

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
    let disconnectStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let registerStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let joinEndStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let joinStartStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let flipTimeoutStart: FlowStart<AdapterMachine, FlowCaller, MembershipItem>
    let holds = AdapterHoldBox()
    /// Row c's entry notice sink (#546; Review on #1269): here so the core can recover it when it
    /// takes its mailbox (`AdapterMachine.handleMail`). The adapter installs it on the keeper.
    let entryNoticeSink = KeeperEntryNoticeSink()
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

    init(followUpDelay: Duration, keeper: any AdapterKeeperPort, transport: any Transport) {
        let holds = holds
        var set = FlowSet<AdapterMachine>()
        repairStart = set.add(Self.repair(followUpDelay: followUpDelay, holds: holds))
        lagSyncStart = set.add(Self.lagSync(holds: holds))
        disconnectStart = set.add(Self.disconnect(keeper: keeper, holds: holds))
        registerStart = set.add(Self.register(keeper: keeper, transport: transport, holds: holds, notices: entryNoticeSink))
        joinEndStart = set.add(Self.joinEnd(keeper: keeper, transport: transport, holds: holds))
        joinStartStart = set.add(Self.joinStart(transport: transport, holds: holds))
        flipTimeoutStart = set.add(Self.flipTimeout(holds: holds))
        definitions = set.definitions
        precondition(disconnectStart.index == Self.disconnectIndex
                     && registerStart.index == Self.registerIndex && joinEndStart.index == Self.joinEndIndex
                     && joinStartStart.index == Self.joinStartIndex && flipTimeoutStart.index == Self.flipTimeoutIndex,
                     "AdapterFlowBehavior: the membership starts' indices moved; update membershipStartIndex")
    }

    private static let disconnectIndex = 2
    private static let registerIndex = 3
    private static let joinEndIndex = 4
    private static let joinStartIndex = 5
    private static let flipTimeoutIndex = 6

    /// The definition a membership input begins (#1266): the one choice the admission's stamp
    /// (`AdapterMachine.flowBeginTarget`) and the begin (`membershipStart(for:)`) both make, so
    /// the stamp's tag can't drift from the definition begun.
    static func membershipStartIndex(for item: MembershipItem) -> Int {
        if item.disconnect { return disconnectIndex }
        if item.register { return registerIndex }
        if item.joinEnd { return joinEndIndex }
        if item.joinStart { return joinStartIndex }
        if item.flipTimeout { return flipTimeoutIndex }
        preconditionFailure("AdapterFlowBehavior: a membership item of no kind (\(item.session))")
    }

    /// The start `item` begins: the definition `membershipStartIndex(for:)` names.
    func membershipStart(for item: MembershipItem) -> FlowStart<AdapterMachine, FlowCaller, MembershipItem> {
        switch Self.membershipStartIndex(for: item) {
        case Self.disconnectIndex: disconnectStart
        case Self.registerIndex: registerStart
        case Self.joinEndIndex: joinEndStart
        case Self.joinStartIndex: joinStartStart
        default: flipTimeoutStart
        }
    }

    /// The behind-commit repair: the ticket is taken first, so a repair armed under an older
    /// binding retires without a turn; then the delay, then the sync.
    private static func repair(followUpDelay: Duration, holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowTrigger, Bool> {
        AdapterMachine.flow(AdapterFlows.repair, trigger: Bool.self)
            .prepare("ticket", resolving: SyncTurnTicket?.self, yields: SyncTurnTicket?.self) { _, _ in true } run: { _, worker in
                await worker.interimAct { access in access.syncTurnTicket() } ?? nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ticket, _ in ticket }
            .after("delay", delay: followUpDelay)
            .prepare("sync", resolving: Bool.self, yields: Bool.self) { _, ticket in ticket } run: { ticket, worker in
                await holds.at(.failedPlanFollowUp)
                guard let ticket else { return false }
                return await worker.interimAct { access in _ = access.syncTurnNow(reason: .behindCommitRepair, ticket: ticket) } != nil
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
                let ticket = await worker.interimAct { access in access.syncTurnTicket() } ?? nil
                await holds.at(.syncLagTimerSync)
                guard let ticket else { return false }
                return await worker.interimAct { access in _ = access.syncTurnNow(reason: .lagTimer, ticket: ticket) } != nil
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
    /// A join's flip timeout (#546 B3-2c): the lane links every membership chain starts with
    /// (B3-1, plan §3.1.1; Review on #1262):
    /// - `lane` and `membership`, back to back in the begin's step: the item takes, or queues for,
    ///   its session's lane and then the land-wide `.membership` lane, so both places are taken
    ///   in enqueue order (a ticket lock's). The join start's chain shares these links; its
    ///   `.generation` refuses a start of an ended epoch at the first (G1's intake fence).
    /// - `wait`: a gate that opens once the item owns both; each handoff releases the item's own
    ///   key, and the gate re-checks both (a release that leaves one missing re-parks).
    /// - `run`, the commit, then `timeout`: one fenced act (`flipTimeoutAct`) with both lanes
    ///   held, as the timeout's queue item ran (`timeOutJoin` re-checks the admission's ticket).
    static func flipTimeout(holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLinks(AdapterMachine.flow(AdapterFlows.flipTimeout, call: MembershipItem.self), holds: holds)
            .validate("run", yields: MembershipItem.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, gated, _ in
                gated.value
            }
            .prepare("timeout", resolving: Bool.self, yields: Bool.self) { _, item in item } run: { item, worker in
                await worker.interimAct { access in access.flipTimeoutAct(item) } != nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, ran, _ in ran }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its caller ignores cancellation (`runFlipTimeout`).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session, MembershipHolds.land)
            .end()
    }

    /// A disconnect's leave chain (B3-1b, plan §3.1.2 "Leave"): its session's lane and
    /// `.membership` (held across OnLeave, as main's queue was), then
    /// - `detach`: a fenced act runs the disconnect's synchronous first part on the adapter's
    ///   state and returns the keeper leave to make;
    /// - `keeperLeave`, the commit and the last link: its worker awaits the keeper's leave
    ///   through the keeper port, then clears the player's state in one fenced act that re-reads
    ///   membership (G6).
    ///
    /// The interim exception to the reentrancy rule (Review on B3-1b): `keeperLeave`'s worker
    /// resumes after an await and acts on actor state, fenced by the flow's seam, until B3-1c
    /// moves the state into the model and the clear becomes the result link's apply. An ended
    /// flow's worker acts on nothing: its clear doesn't run (the core's end; the teardown
    /// doesn't end disconnects).
    static func disconnect(keeper: any AdapterKeeperPort, holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLinks(AdapterMachine.flow(AdapterFlows.disconnect, call: MembershipItem.self), holds: holds)
            .prepare("detach", resolving: LeavePlan.self, yields: LeavePlan.self) { _, gated in gated.value } run: { item, worker in
                let none = LeavePlan(sessionID: item.session, clientID: item.clientID ?? ClientID(""), playerID: nil,
                                     memberEntry: nil, attemptInFlight: false, droppedPlayerEvents: 0)
                guard let clientID = item.clientID else { return none }
                return await worker.interimAct { access in
                    access.disconnectDetach(sessionID: item.session, clientID: clientID, generation: item.generation)
                } ?? none
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, plan, _ in plan }
            .prepare("keeperLeave", resolving: Bool.self, yields: Bool.self, commits: .cancelContract) { _, plan in plan } run: { plan, worker in
                guard plan.playerID != nil else { return false }
                let failure = await TransportAdapter.keeperLeave(plan, keeper: keeper)
                return await worker.interimAct { access in access.disconnectClear(plan, leaveFailure: failure) } != nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, cleared, _ in cleared }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its caller ignores cancellation (`_onDisconnectImpl`).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session, MembershipHolds.land)
            .end()
    }

    /// A registration's chain (#546 B3-1, plan §3.0 rows c and e; Review's option B): its lanes,
    /// then
    /// - `read`: its worker reads the keeper's entry and the last entry generation issued
    ///   (`entryRead`), then a fenced act runs the checks on the adapter's state
    ///   (`registerCheck`): the ticket, a join in flight, an entry that names another session.
    ///   Nothing is written for the binding here.
    /// - `transport`: with a `WebSocketTransport`, its worker asks the transport to map the
    ///   player for the accepted connection only (`registerSession(_:for:connectionGeneration:)`),
    ///   the registration's success point: the transport compares the connection's generation
    ///   before it writes.
    /// - `bind`, the commit and the last link: one fenced act re-checks the ticket and row c's
    ///   marks and then makes every adapter write (`registerBind`). If the transport mapped the
    ///   player and the adapter refused, the worker undoes the mapping, for that connection only
    ///   (rule 6: the chain owns the cleanup).
    ///
    /// The interim exception to the reentrancy rule, as the leave chain's: the workers resume
    /// after an await and act on actor state, fenced, until the §2.4 state moves into the model.
    static func register(
        keeper: any AdapterKeeperPort, transport: any Transport, holds: AdapterHoldBox, notices: KeeperEntryNoticeSink
    ) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLinks(AdapterMachine.flow(AdapterFlows.register, call: MembershipItem.self), holds: holds)
            .prepare("read", resolving: RegisterPlan.self, yields: RegisterPlan.self) { _, gated in gated.value } run: { item, worker in
                let none = RegisterPlan(key: item.key ?? 0, sessionID: item.session, playerID: item.playerID ?? PlayerID(""),
                                        proceeds: false, entryGeneration: nil, lastIssued: Epoch(rawValue: 0),
                                        acceptedGeneration: item.generation)
                guard let playerID = item.playerID else { return none }
                // The sink's ticket before the keeper read: the bind needs it still current, so
                // a read from before a gap in the notices (a rebind, an overflow) never binds.
                let noticeTicket = notices.ticket
                let read = await keeper.entryRead(for: playerID)
                await holds.at(.registrationAfterKeeperRead)
                return await worker.interimAct { access in access.registerCheck(item, read: read, noticeTicket: noticeTicket) } ?? none
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, plan, _ in plan }
            .prepare("transport", resolving: RegisterPlan.self, yields: RegisterPlan.self) { _, plan in plan } run: { plan, _ in
                guard plan.proceeds else { return plan }
                await holds.at(.registrationGeneration)
                guard let webSocketTransport = transport as? WebSocketTransport else { return plan }
                var answered = plan
                answered.transportAsked = true
                let mapping = await webSocketTransport.mapSession(
                    plan.sessionID, for: plan.playerID, connectionGeneration: plan.acceptedGeneration
                )
                answered.acceptedByTransport = mapping?.generation
                // The chain's own hold on the mapping (#1274): committed or undone at the bind.
                answered.mappingOwner = mapping?.owner
                await holds.at(.registrationTransportAnswered)
                return answered
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, plan, _ in plan }
            .prepare("bind", resolving: Bool.self, yields: Bool.self, commits: .cancelContract) { _, plan in plan } run: { plan, worker in
                guard plan.proceeds else { return false }
                // An ended chain's act doesn't run: nothing was bound, so the hold is undone.
                let bound = await worker.interimAct { access in access.registerBind(plan) }
                let undo = bound?.undo ?? (plan.mappingOwner != nil)
                if let owner = plan.mappingOwner, let webSocketTransport = transport as? WebSocketTransport {
                    // Settled exactly once (#1274): undone after a refusal, committed after a bind.
                    if undo {
                        await webSocketTransport.unregisterSession(plan.sessionID, for: plan.playerID, owner: owner)
                    } else {
                        await holds.at(.registrationBound)
                        _ = await webSocketTransport.commitMapping(plan.sessionID, for: plan.playerID, owner: owner)
                    }
                }
                if bound?.closesForLandFailure == true {
                    // The land failed before the bind (#1563): the refused session is closed
                    // with 4016, by its accepted connection's generation, or by ID with none.
                    await transport.closeSession(plan.sessionID, with: .landFailed, generation: plan.acceptedByTransport ?? plan.acceptedGeneration)
                }
                return !undo
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, bound, _ in bound }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its caller ignores cancellation (`_registerSessionQueued`).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session, MembershipHolds.land)
            .end()
    }

    /// A join's end (#546 B3-2a, plan §2.2): its lanes (#1190's order: an end passes other
    /// sessions' starts), then
    /// - `decide`: one fenced act runs the checks up to the registration on the adapter's state
    ///   (`joinEndDecide`): the keeper's outcome, its refusal and deny, the admission's ticket.
    ///   A join the keeper didn't admit in its step reads the keeper's entry first, then admits
    ///   in a second act (`joinEndAdmit`). The keeper's leave of a stale or ended entry is made
    ///   here, after the act, as before.
    /// - No transport link since #546 B3-3d 1c-2a: the start maps the player for the attempt's
    ///   accepted connection before the keeper's join, and `decide` carries the start's mapping
    ///   (its generation and its hold) from the attempt's record to the bind.
    /// - `bind`, the commit and the last link: one fenced act re-checks the ticket and the
    ///   connection's close and makes every adapter write (`joinEndBind`). After it the worker
    ///   makes the calls its answer needs: the closed admission's undo, the ended admission's
    ///   leave (Review 6291879680 S: no disconnect follows a teardown), the commit or undo of the
    ///   start's hold, the in-turn join's sync. An end that binds nothing undoes the hold. Its
    ///   last act removes the record.
    ///
    /// The interim exception to the reentrancy rule, as the register chain's: the workers resume
    /// after an await and act on actor state, fenced, until the §2.4 state moves into the model.
    static func joinEnd(keeper: any AdapterKeeperPort, transport: any Transport, holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLinks(AdapterMachine.flow(AdapterFlows.joinEnd, call: MembershipItem.self), holds: holds)
            .prepare("decide", resolving: JoinEndPlan.self, yields: JoinEndPlan.self) { _, gated in gated.value } run: { item, worker in
                let none = JoinEndPlan(key: item.key ?? 0, sessionID: item.session, playerID: item.playerID ?? PlayerID(""))
                guard var plan = await worker.interimAct({ access in access.joinEndDecide(item) }) else { return none }
                if plan.needsEntryRead {
                    let entry = await keeper.entrySession(for: plan.playerID)
                    let read = plan
                    plan = await worker.interimAct { access in access.joinEndAdmit(read, entry: entry?.generation) } ?? none
                }
                if let leave = plan.leaveGeneration {
                    await leaveEntry(keeper, plan, leave, worker)
                }
                if plan.proceeds, plan.completesInTurn {
                    // Admitted and not yet registered with the transport: not ready to flip.
                    await holds.at(.keeperJoinReturned)
                }
                return plan
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, plan, _ in plan }
            .prepare("bind", resolving: Bool.self, yields: Bool.self, commits: .cancelContract) { _, plan in plan } run: { plan, worker in
                if plan.proceeds {
                    // The end's places before its bind, where its transport link was until the
                    // mapping moved to the start (#546 B3-3d 1c-2a); the end chain goes in 1c-2c.
                    await holds.at(.registrationGeneration)
                    await holds.at(.registrationTransportAnswered)
                    // An ended chain's act doesn't run: nothing was bound, so a mapping is undone.
                    let followUp = await worker.interimAct { access in access.joinEndBind(plan) }
                        ?? JoinEndFollowUp(undoMapping: plan.mappingOwner != nil)
                    if let owner = plan.mappingOwner, let webSocketTransport = transport as? WebSocketTransport {
                        // Settled exactly once (#1274): undone after a refusal, committed after a bind.
                        if followUp.undoMapping {
                            await webSocketTransport.unregisterSession(plan.sessionID, for: plan.playerID, owner: owner)
                        } else {
                            await holds.at(.registrationBound)
                            _ = await webSocketTransport.commitMapping(plan.sessionID, for: plan.playerID, owner: owner)
                        }
                    }
                    if let leave = followUp.leaveGeneration {
                        await leaveEntry(keeper, plan, leave, worker)
                    }
                    if followUp.undoClosed {
                        _ = await worker.interimAct { access in access.joinEndUndoClosed(plan) }
                        if let generation = plan.entryGeneration {
                            await leaveEntry(keeper, plan, generation, worker)
                        }
                        _ = await worker.interimAct { access in access.joinEndClearPlayer(plan) }
                    }
                    if followUp.requestSync {
                        await holds.at(.joinSyncRequested)
                        await keeper.requestJoinSyncTurn()
                    }
                } else if let owner = plan.mappingOwner, let webSocketTransport = transport as? WebSocketTransport {
                    // The start's hold on an end that binds nothing (#546 B3-3d 1c-2a, r18).
                    await webSocketTransport.unregisterSession(plan.sessionID, for: plan.playerID, owner: owner)
                }
                return await worker.interimAct { access in access.joinEndFinish(plan) } != nil
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, finished, _ in finished }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its caller ignores cancellation (the attempt's completion task).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session, MembershipHolds.land)
            .end()
    }

    /// A join's start (#546 B3-2b, plan §2.1): its lanes (stamped with the membership epoch,
    /// #1266: a start of an ended epoch is refused at its begin, and the teardown's sweep ends a
    /// start before its commit), then `run`, the commit, and `start`, the last link: its worker holds at
    /// `.joinStartEntry`, then runs one fenced act with the start's checks, the attempt's record,
    /// the keeper's join and the attempt's completion (`joinStartAct`). The act is fenced by the
    /// epoch past the commit too (G1): a teardown before it refuses it, and nothing was started.
    /// With a handle, the worker awaits the keeper join's intake, so both lanes stay held until
    /// the join has its place in the keeper's order.
    static func joinStart(transport: any Transport, holds: AdapterHoldBox) -> TypedFlow<AdapterMachine, FlowCaller, MembershipItem> {
        laneLinks(AdapterMachine.flow(AdapterFlows.joinStart, call: MembershipItem.self), holds: holds)
            // The commit, before the worker, as the flip timeout's `run` is: a start at its
            // entry hold is past it, so the budget's expiry keeps it (#1295 R1-b) and its act's
            // `isEnded` refuses it.
            .validate("run", yields: MembershipItem.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, gated, _ in
                gated.value
            }
            .prepare("start", resolving: Bool.self, yields: Bool.self) { _, item in item } run: { item, worker in
                await holds.at(.joinStartEntry)
                // The mapping before the keeper's join (#546 B3-3d D2d, 1c-2a): a start the
                // transport maps nothing for, whose accepted connection its ledger says ended,
                // starts no keeper join; the admission's ledger read names the generation mapped
                // here. Interim, until 1c-2d: the owed command maps once the
                // start holds nothing past its commit.
                // The item carries the requested player and the accepted generation (`admitJoin`).
                var mapped = JoinStartMapping.notAsked
                let playerID = item.playerID
                if let playerID, let webSocketTransport = transport as? WebSocketTransport {
                    await holds.at(.joinMapRequested)
                    if let mapping = await webSocketTransport.mapSession(item.session, for: playerID, connectionGeneration: item.generation) {
                        mapped = .held(generation: mapping.generation, owner: mapping.owner)
                    } else {
                        mapped = .unmapped
                    }
                    await holds.at(.joinMapAnswered)
                }
                let act = mapped
                guard let started = await worker.interimAct({ access in access.joinStartAct(item, mapped: act) }), let handle = started else {
                    // No keeper join started: its hold is undone here (r18).
                    if case .held(_, let owner) = mapped, let playerID, let webSocketTransport = transport as? WebSocketTransport {
                        await webSocketTransport.unregisterSession(item.session, for: playerID, owner: owner)
                    }
                    return false
                }
                await handle.waitForIntake()
                return true
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, started, _ in started }
            .onDrain { _, _ in .refused(MembershipItemRefused.ended) }
            .unsuperseded()
            // Its caller ignores cancellation (`admitJoin`).
            .onCancelled { _, _ in .refused(MembershipItemRefused.ended) }
            .onFailure { _, _, error in .failed(error) }
            .acquires(MembershipHolds.session, MembershipHolds.land)
            // G1's intake fence (#1266): the start's epoch.
            .generation { model, _ in model.membershipEpoch }
            .end()
    }

    /// A join end's keeper leave of `generation`'s entry; a failure is logged through a fenced
    /// act and the end goes on.
    private static func leaveEntry(
        _ keeper: any AdapterKeeperPort, _ plan: JoinEndPlan, _ generation: Epoch, _ worker: FlowWorker<AdapterMachine>
    ) async {
        guard let failure = await TransportAdapter.leaveEntryForJoinEnd(keeper: keeper, playerID: plan.playerID, generation: generation) else { return }
        _ = await worker.interimAct { access in access.logJoinEndLeaveFailure(plan, failure) }
    }

    /// The index of the lane links' `wait` gate in every membership item's flow (`lane`,
    /// `membership`, `queued`, `wait`): the one link with a deadline, a registration's (#1291).
    static let laneWaitLink = 3

    /// The lane links every membership item starts with: `lane` and `membership` (back to back in
    /// the begin's step, so both places are taken there), `queued` (the test hold
    /// `.membershipQueued`, after the places are taken and before the gate) and `wait`.
    private static func laneLinks(
        _ flow: Flow<AdapterMachine, FlowCaller, MembershipItem, MembershipItem, FlowCallerWaits<AdapterMachine>>,
        holds: AdapterHoldBox
    ) -> Flow<AdapterMachine, FlowCaller, MembershipItem, Gated<MembershipItem>, FlowCallerWaits<AdapterMachine>> {
        flow
            .validate("lane", yields: MembershipItem.self, acquires: MembershipHolds.session) { model, item -> FlowVerdict<Bool> in
                return .accept(model.sessionLaneIsFree(item.session))
            } apply: { model, item, free in
                model.takeOrQueueSessionLane(item, free: free)
                return item
            }
            .validate("membership", yields: MembershipItem.self, acquires: MembershipHolds.land) { model, _ -> FlowVerdict<Bool> in
                .accept(model.landLane.isFree)
            } apply: { model, item, free in
                model.takeOrQueueLandLane(item, free: free)
                return item
            }
            .prepare("queued", resolving: MembershipItem.self, yields: MembershipItem.self) { _, item in item } run: { item, _ in
                await holds.at(.membershipQueued)
                return item
            } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, item, _ in item }
            .gate("wait", yields: MembershipItem.self, maxRuns: 64) { model, item, _ in
                if model.ownsLanes(item) { return .open(item) }
                // #1291: a registration with its caller's deadline waits until its instant
                // (absolute, so a re-park after one lane's handoff keeps it); the rest unbounded.
                if let until = item.waitUntilNanoseconds { return .wait(.lane(item.id), until: TurnInstant(nanoseconds: until)) }
                return .wait(.lane(item.id))
            }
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
