// Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
//
// #700 K2-2 commit 4c (plan §15): the turn core's adopter for a live land. It runs
// `KeeperModel` on a `TurnCore`, performs its effects (the resolvers, the record's hand-off, the
// port's waits) and does the owner work a step's outputs ask for. Unwired until the cutover
// (4d-5): only tests construct it, through the differential's harness.

import Foundation
import Synchronization
import SwiftStateTurns

/// Where `LiveLandTurns` lets a test hold its work or watch it (plan §15, rev 11): one optional
/// registry. Production passes none, so each point costs a nil check where it sits, with no hop,
/// no task and no await.
protocol LiveLandTurnsTestHooks: AnyObject, Sendable {
    /// Awaited in an effect, at `point`, before the work it names; return to let it go on.
    func hold(_ point: LiveLandTurnsHoldPoint) async
    /// A flush-time point (`.failureTeardown`, `.drainStart`), taken in the flush itself: the
    /// wait to await before the work, or nil for none. Nil keeps the unheld order: the drain
    /// start is then sent in the flush, behind it, with no task.
    func takeFlushHold(_ point: LiveLandTurnsHoldPoint) -> (@Sendable () async -> Void)?
    /// An input sent, or an effect's result returned, by route name, before it steps.
    func noteInput(_ name: String)
    /// What a flush received, in order (before the owner work it asks for).
    func noteFlush(_ outputs: [KeeperOutput])
    /// The initialization flow's resolvers request, as its run starts.
    func noteInitializeResolving(_ resolving: KeeperInitializeResolving)
    /// The initialization flow's record hand-off, as it starts its wait: whether the entry
    /// staged a submission.
    func noteInitializeRecord(hasSubmission: Bool)
    /// The initialization flow's resolvers' owner work returned and offered its result to the
    /// box (`holdResolved`), whether or not the box kept it (F6c-2 S3).
    func noteInitializeResolvedOffered()
    /// A sync follow-up's wake returned.
    func noteFollowUpWake(_ id: UInt64)
    /// Called at the end of each flush, on the actor, after the owner work: the differential's
    /// row on the `.drainStarting` arm reads the model here, to tell a `.drainStart` queued
    /// behind the flush from one stepped inside it (Review on #1445, S2).
    func afterFlush(_ turns: isolated LiveLandTurns, _ outputs: [KeeperOutput])
}

/// A land's turn-core limits, shared by the keeper's core (`LiveLandTurns`) and its adapter's
/// (#546 B1): the normal-input queue's bound and the releases taken per batch.
package enum LandTurnCoreLimits {
    package static let queueLimit = 1024
    package static let maxReleasesPerBatch = 64
    /// The keeper's stored credits (#546 B3-3d PR 1a): standing void and relist credits and one
    /// first-failure credit per reporter kind (a note, a submit), one unit each. The failure
    /// credits are one-shot, so a standing credit's re-arm never finds the limit taken.
    package static let mailCreditLimit = 4
}

/// The points `LiveLandTurnsTestHooks.hold` is awaited at.
enum LiveLandTurnsHoldPoint: Hashable, Sendable {
    /// Before an `.afterTurn` sync follow-up's wake returns.
    case followUpWake
    /// Before a tick's or an input turn's record hand-off is awaited (`.awaitRecordTaken`,
    /// `.awaitTickRecord`).
    case recordHandOff
    /// Before the initialization's record hand-off is awaited (the record link).
    case initializeRecordHandOff
    /// Before the initialization's resolvers start their run through the request's box.
    case initializeStart
    /// Before the port hears of a land failure (the keeper's `.landFailedTeardown`).
    case failureTeardown
    /// Before `.drainStart` is sent for a `.drainStarting` output (the keeper's `.drainStart`).
    case drainStart
    /// Before the facade's `forceShutdown` returns (the keeper's `.forceShutdownReturn`, plan
    /// §11.1).
    case forceShutdownReturn
}

/// The core's weak reference to its keeper (plan rev 4): filled once, at the core's creation.
/// The core asks it only for the owner identity the port's witness is asked about. Not generic
/// (#1097 step 4): it holds the keeper as an object, and `LiveLandTurns.ownerKeeper` gives it
/// back as an identity.
/// What the machine knows of its keeper (#1097 step 4): an object, the turn domain it
/// shares, and the two calls a step's staged work makes on it. `LandKeeper` conforms; the
/// machine never sees its `State`.
protocol KeeperOwnerIdentity: AnyObject, Sendable {
    nonisolated var domain: TurnDomain { get }
    /// The keeper path's empty-land timer fired (`LandKeeper.destroyTimerFired`).
    func destroyTimerFired(_ ticket: DestroyTicket) async
    /// A failed initialization's teardown, kept so a test can await it.
    nonisolated func beginFailedInitializationTeardown()
}

extension LandKeeper: KeeperOwnerIdentity {}

final class LiveLandTurnsOwnerBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: (any KeeperOwnerIdentity)?
    private var hadKeeper = false
    init(_ keeper: (any KeeperOwnerIdentity)?) {
        stored = keeper
        hadKeeper = keeper != nil
    }
    /// Set once, at the end of the keeper's init, for a core the keeper builds.
    var keeper: (any KeeperOwnerIdentity)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue; if newValue != nil { hadKeeper = true } } }
    }
    /// Whether the keeper this core was built for has been released. A core with no owner (the
    /// differential's twin) is never released.
    var isReleased: Bool { lock.withLock { hadKeeper && stored == nil } }
}

/// The keeper's test holds, as the core's action-job effect reads them (4d-5 PR B, 3c): set by
/// `LandKeeper.installHolds` on a keeper built on the core path, read without the side store (a
/// hold may be installed before the store is bound).
final class LiveLandTurnsKeeperHolds: @unchecked Sendable {
    private let lock = NSLock()
    /// Whether a hook is installed: read without the lock, so a production core (no hook) pays
    /// one atomic load per seam, not a lock and a copy (Review r1 on #1063).
    private let installed = Atomic<Bool>(false)
    private var stored = HoldPoints<LandKeeperHoldPoint>()
    private var detoursDrainStart = false
    /// Whether a test harness is attached (#1136): read without the lock, as `installed` is, so a
    /// production core pays one atomic load per resolver run.
    private let harnessAttached = Atomic<Bool>(false)
    private var harnessStored = KeeperHarnessSeams()
    /// Tests: the join cancel requests made on this keeper's handles (`KeeperRequestCount`).
    let joinCancelRequests = KeeperRequestCount()
    /// Tests: the void wakes requested on this keeper (`LandKeeper.wakeVoidedJoins()`).
    let voidWakeRequests = KeeperRequestCount()

    /// The attached harness's seams, or nil when none is attached.
    var harness: KeeperHarnessSeams? {
        guard harnessAttached.load(ordering: .acquiring) else { return nil }
        return lock.withLock { harnessStored }
    }

    /// Attaches (or, with nil, detaches) a test harness's seams.
    func attachHarness(_ seams: KeeperHarnessSeams?) {
        lock.withLock {
            harnessStored = seams ?? KeeperHarnessSeams()
            harnessAttached.store(seams != nil, ordering: .releasing)
        }
    }

    /// The installed hold points, or empty ones when no hook is installed.
    var holds: HoldPoints<LandKeeperHoldPoint> {
        guard installed.load(ordering: .acquiring) else { return HoldPoints() }
        return lock.withLock { stored }
    }

    /// The hold points a drain's start takes before `.drainStart`, or nil when it takes none:
    /// the flag and the hook read under one lock (Review r3 on #1063), at the flush that decides.
    /// Only a test that asks for it (`holdsDrainStart` at install): a hook for another point
    /// leaves the unheld order alone (Review r1 on #1063).
    var drainStartDetour: HoldPoints<LandKeeperHoldPoint>? {
        guard installed.load(ordering: .acquiring) else { return nil }
        return lock.withLock { detoursDrainStart ? stored : nil }
    }

    #if DEBUG
    /// The last attempt mail on its way through the hold points (#546 cut 1, 1c-3).
    private var attemptMail: (id: UInt64, task: Task<Void, Never>)?
    private var lastAttemptMail: UInt64 = 0

    /// Tests with a hook installed: `post`s an attempt's mail once the hold at `point` lets it go,
    /// where the call it replaces would hold (`.join`, `.leave`); nil: no hold of its own. All of a
    /// keeper's attempt mail is one chain, in the order it was posted, as one mailbox takes it. So
    /// everything posted behind a held mail waits with it: a row that wants another session to go on
    /// while a leave runs holds OnLeave's resolver instead. A held mail isn't in the mailbox yet; for
    /// one that is posted and not taken, a row holds the mailbox's wakes. False, with nothing done,
    /// when no hook is installed: the caller posts.
    func holdAttemptMail(at point: LandKeeperHoldPoint?, _ post: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            let before = attemptMail?.task
            guard before != nil || installed.load(ordering: .acquiring) else { return false }
            lastAttemptMail += 1
            let id = lastAttemptMail, holds = stored
            attemptMail = (id, Task {
                await before?.value
                if let point { await holds.at(point) }
                post()
                self.attemptMailPosted(id)
            })
            return true
        }
    }

    private func attemptMailPosted(_ id: UInt64) {
        lock.withLock { if attemptMail?.id == id { attemptMail = nil } }
    }
    #endif

    /// Installs (or, with nil, removes) the hook.
    func install(_ hook: (@Sendable (LandKeeperHoldPoint) async -> Void)?, holdsDrainStart: Bool) {
        // The flag is stored under the lock, with the hook (Review r2 on #1063): two installs
        // can't leave the flag of one with the hook of the other.
        lock.withLock {
            stored.install(hook)
            detoursDrainStart = hook != nil && holdsDrainStart
            installed.store(hook != nil, ordering: .releasing)
        }
    }
}

/// A resolver run a test harness can hold, by its handler's kind (#1136).
package enum KeeperResolverRunKind: Hashable, Sendable {
    case canJoin, onLeave
}

/// What an attached test harness gives the keeper (#1136).
package struct KeeperHarnessSeams: Sendable {
    /// Awaited by a resolver run of the kind before it starts. `filing`: the run's identity in
    /// the core when it is a flow request's worker (`FlowSeam.filing`), which a hold parks it
    /// under (`TurnParkKey.filing`); nil for an untracked run, which the harness names itself
    /// (#1154 D2).
    package var resolverHold: (@Sendable (KeeperResolverRunKind, _ filing: UInt64?) async -> Void)?
    /// Whether initialization, join, leave and action resolver runs take no deadline. A harness-built land is
    /// never settled with a wall-clock deadline armed under a run a test holds or gates.
    package var resolverDeadlinesOff = false
    /// Called in the segment where a join takes its place in the keeper's order (the `.join`
    /// step), or where the keeper refuses it before that: its arrival, by the joining session
    /// (#1154 D3). Synchronous; never awaits, never sends the keeper an input.
    package var joinTaken: (@Sendable (SessionID) -> Void)?
    /// Called in the segment that fixes a join's reply (the step whose end prunes its row, or
    /// the refusal before intake), by the joining session (#1154 D3, P8). Synchronous.
    package var joinReplied: (@Sendable (SessionID) -> Void)?
    /// Called in the step of a join's insert, right after its caller's `inserted` callback and
    /// before the in-step admission, by the joining session (#546 B3-3d 1c-1). Synchronous; a
    /// row ends the attempt there, as the router's off-actor `removeSession` can.
    package var joinInserted: (@Sendable (SessionID) -> Void)?

    package init(
        resolverHold: (@Sendable (KeeperResolverRunKind, _ filing: UInt64?) async -> Void)? = nil,
        resolverDeadlinesOff: Bool = false,
        joinTaken: (@Sendable (SessionID) -> Void)? = nil,
        joinReplied: (@Sendable (SessionID) -> Void)? = nil,
        joinInserted: (@Sendable (SessionID) -> Void)? = nil
    ) {
        self.resolverHold = resolverHold
        self.resolverDeadlinesOff = resolverDeadlinesOff
        self.joinTaken = joinTaken
        self.joinReplied = joinReplied
        self.joinInserted = joinInserted
    }
}

/// A weak reference to a core, filled once it exists (4d-5): the core's side is built before
/// the core, and the empty-room timer and a body's server-input submitter reach the core
/// through it.
final class LiveLandTurnsReference: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: LiveLandTurns?
    var core: LiveLandTurns? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

actor LiveLandTurns: TurnActor, DomainMember {
    typealias M = KeeperModel
    let core: TurnCore<KeeperModel>
    /// The core's mailbox (#1335 F5-0): the `landFailure` mail, posted from any thread.
    nonisolated let mailbox: TurnMailbox<KeeperMail>?
    let store: KeeperSideStore
    /// The core's behavior (the machine's, fixed at init), for the facade's reads that need it.
    nonisolated let keeperBehavior: KeeperBehavior
    /// The keeper this core is the owner for, held weak (plan rev 4): nil once it is released.
    nonisolated let ownerBox: LiveLandTurnsOwnerBox
    /// The box holds only this core's own keeper; the core passes it on as an identity
    /// (`AnyObject`), never as a typed keeper.
    nonisolated var ownerKeeper: (any AnyObject & Sendable)? { ownerBox.keeper }
    /// The land's turn domain, the keeper's: its executor is this core's (`DomainMember`
    /// supplies `unownedExecutor`), shared with the keeper and the adapter
    /// (`TransportAdapter.unownedExecutor`), so a port callback can `assumeIsolated`.
    nonisolated let domain: TurnDomain
    /// The keeper's test holds the core's effects reach (`.actionComplete`), tests only.
    nonisolated let keeperHolds = LiveLandTurnsKeeperHolds()
    /// The land's abandoned-resolver counter (the side's), for the resolver runs.
    nonisolated let abandonmentCounter: LandAbandonmentCounter
    nonisolated let hooks: (any LiveLandTurnsTestHooks)?
    /// The behavior's re-entry sentinel, the one a step's `callOut` reads: a facade entry
    /// refused during a step counts and reports through it (`refusesDuringStep`). Used on the
    /// owner's executor only.
    let sentinel: KeeperReentrySentinel

    init(
        model: KeeperModel,
        behavior: KeeperBehavior,
        store: KeeperSideStore,
        owner: (any KeeperOwnerIdentity)?,
        domain: TurnDomain? = nil,
        clock: any TurnClock = SystemTurnClock(),
        hooks: (any LiveLandTurnsTestHooks)? = nil
    ) {
        let ownerBox = LiveLandTurnsOwnerBox(owner)
        self.ownerBox = ownerBox
        // The loops' fire reads it in its step (F6d): a released keeper's loops end there.
        store.ownerReleased = { ownerBox.isReleased }
        // The keeper's domain: given by a keeper that builds this core in its init (it isn't
        // initialized yet), else the owner's.
        let givenDomain = domain
        guard let domain = givenDomain ?? owner?.domain else { preconditionFailure("LiveLandTurns: a turn domain or an owner") }
        // Given both, they are one: a core on another executor than its keeper's is no core of it.
        if let givenDomain, let owned = owner?.domain { precondition(givenDomain === owned, "LiveLandTurns: the owner's domain is the core's") }
        self.domain = domain
        self.store = store
        self.keeperBehavior = behavior
        self.abandonmentCounter = store.abandonmentCounter
        self.hooks = hooks
        self.sentinel = behavior.reentrySentinel
        self.core = TurnCore(machine: model, behavior: behavior, queueLimit: LandTurnCoreLimits.queueLimit,
                            maxReleasesPerBatch: LandTurnCoreLimits.maxReleasesPerBatch, clock: clock,
                            mailCreditLimit: LandTurnCoreLimits.mailCreditLimit)
        core.bind(to: domain)
        self.mailbox = core.mailbox
        // The keeper's credits reserve through this core (#546 B3-3d PR 1a), holding it weakly.
        behavior.flowReads?.credits.bindReserve { [weak self] in self?.reserveMail() }
        #if DEBUG
        // Weak: the core owns the holds and the test's harness in them, and is alive in every step that asks.
        behavior.flowReads?.mailedJoinMarks = { [weak holds = keeperHolds] session in KeeperHarnessJoinMarks(holds?.harness, session: session) }
        #endif
    }

    /// A core a live keeper builds in its init (4d-5 step 3a): no owner yet (the keeper fills
    /// the weak box once it exists) and the keeper's turn domain. Its loops run on `clock`
    /// (`KeeperTurnClock.forNewKeepers` at the keeper's creation, F6d).
    init(owned model: KeeperModel, behavior: KeeperBehavior, store: KeeperSideStore, domain: TurnDomain, clock: any TurnClock = SystemTurnClock()) {
        self.init(model: model, behavior: behavior, store: store, owner: nil, domain: domain, clock: clock)
    }

    /// The failure teardown's task (`.failureTeardown`), set at most once by the flush that
    /// stages it: kept so a test can await its end (`waitForTeardownTasksForTesting`).
    nonisolated let failureTeardown = KeeperDrainHandle()

    // MARK: The loops (4e; on the core's timer since F6d, #762)

    /// The loops' phase offsets and the tick loop's start instant, as the keeper's
    /// (`LandKeeper.appliedTickPhaseOffset` and the others read them on the core path): nil
    /// until the loops first start, kept after they end.
    var appliedTickPhaseOffset: Duration? { loopOffset(keeperBehavior.ops.tickLoopInterval) }
    var appliedSyncPhaseOffset: Duration? { loopOffset(keeperBehavior.ops.syncLoopInterval) }
    var tickLoopConfiguredAt: ContinuousClock.Instant? {
        guard keeperBehavior.ops.tickLoopInterval != nil else { return nil }
        return core.read { $0.loopsStartedAt }?.continuous
    }

    private func loopOffset(_ interval: Duration?) -> Duration? {
        guard let interval, core.read({ $0.loopsStartedAt }) != nil else { return nil }
        return keeperBehavior.loopPhaseOffset(interval: interval)
    }

    /// Tests: the loops' schedule (nil when none runs).
    func loopScheduleForTesting() -> LoopSchedule? { core.read { $0.loops } }

    /// Tests: the sync folded into the next tick.
    func loopFoldForTesting() -> LoopFold? { core.read { $0.loopFold } }

    /// Tests: a read of the core's model, between its jobs.
    func readModelForTesting<R: Sendable>(_ body: @Sendable (borrowing KeeperModel) -> R) -> R { core.read(body) }

    /// Tests: the core's armed deadlines and timers.
    var liveDeadlinesForTesting: Int { core.liveDeadlinesForTesting }

    /// Tests: one `.syncDue` with fixed readings, as `loopSync` sends it, then a barrier call
    /// behind it in the core's FIFO (`.awaitActionJobs`, answered at once with no job), so the
    /// sync's step has run when this returns.
    func driveSyncDueForTesting(now: ContinuousClock.Instant?, tickDeadline: ContinuousClock.Instant?) async {
        sendNoted(.syncDue(now: now.map(TurnInstant.init), tickDeadline: tickDeadline.map(TurnInstant.init)))
        _ = try? await callNoted(.awaitActionJobs, cancellation: .ignoresCancel)
    }

    /// Tests: the clock the sync step reads after its handler (`syncNowForTesting`).
    func setSyncNowForTesting(_ now: (@Sendable () -> ContinuousClock.Instant)?) {
        bindOwned()
        store.testHooks.syncNowForTesting = now
    }

    /// Tests: starts the loops again in a step, as a second start would (S2): `.loops` is
    /// superseded, with a fresh schedule from now. Returns once the step ran.
    func restartLoopsForTesting() async {
        _ = try? await callNoted(.restartLoopsForTesting, cancellation: .ignoresCancel)
    }

    /// Tests: waits until the failure teardown's task, if one was started, has returned, and then
    /// for the drain's end. The task only sends `.drainStart`; the port's notice and the destroy
    /// handlers run on the drain flow's links (F5a), so "the teardown returned" means the drain
    /// ended, which comes after the flow's last request has returned.
    func waitForTeardownTasksForTesting() async {
        guard let task = failureTeardown.task else { return }
        store.testHooks.teardownWaitParked?()
        await task.value
        _ = try? await callNoted(.awaitDrained, cancellation: .ignoresCancel)
    }

    /// Whether `bindOwned` ran: a core a live keeper builds is bound once (#700 4d-5).
    private var ownedBind = false
    /// Whether `startOwned` sent `.initialize`: once.
    private var ownedInitialize = false

    /// The binding of a core a live keeper built (#700 K2-2 4d-5), once: binds the side store,
    /// attaches the transport given at the keeper's init and starts `.land`. It sends no
    /// `.initialize`: the keeper calls it before each forwarded entry that doesn't initialize on
    /// the actor path either (`setTransport`, the debug reads, the sync queries, the waits), so
    /// none of them orders the initialization ahead of a later `setTransport`.
    ///
    /// The init's transport goes through `.attachTransport`'s step, as a later attach does: its
    /// witness and fold flag are read by the step's `callOut`, whose guard refuses a witness
    /// that re-enters the keeper (Review MF1 on #1037), and never inside a side borrow.
    func bindOwned() {
        guard !ownedBind else { return }
        ownedBind = true
        store.bind(to: self)
        sendNoted(.startLand)
        // After `.startLand`, as a facade attach lands after it.
        if let owner = ownerKeeper, let transport = store.withSide({ $0.attachedTransport }) {
            sendNoted(.attachTransport(transport, owner: owner))
        }
    }

    /// The start of a core a live keeper built: `bindOwned`, then `.initialize`, once. The keeper
    /// calls it before each forwarded entry that initializes on the actor path (the joins, the
    /// leave, the actions, the events, the server inputs, the shutdown, the initialization
    /// waits) and from its eager start task.
    func startOwned() {
        bindOwned()
        guard !ownedInitialize else { return }
        ownedInitialize = true
        sendNoted(.initialize)
    }

    /// Sends `input` (no reply), noted for the hooks first.
    func sendNoted(_ input: KeeperInput) {
        hooks?.noteInput(input.routeName)
        send(input)
    }

    /// `sendAndWait`, noted to the test hooks as `sendNoted` notes a send (the facade's calls).
    func callNoted(_ input: KeeperInput, cancellation: CallerCancellation) async throws -> KeeperReply {
        hooks?.noteInput(input.routeName)
        return try await sendAndWait(input, cancellation: cancellation)
    }

    @concurrent nonisolated func perform(_ effect: KeeperEffect) async -> KeeperInput? {
        let handlers = keeperBehavior.ops
        let counter = abandonmentCounter
        let result: KeeperInput?
        switch effect {
        case let .flow(seam, call):
            let behavior = keeperBehavior
            if call.definition == behavior.joinFlowIndex, call.link == behavior.joinLandEndAnswers?.links["resolve"] {
                // The join flow's merged resolvers (#954 5c, F1 seam a): a harness holds them as
                // CanJoin's run, the group's deadline kind (F-d).
                result = .flowStep(.result(seam, await harnessRun(.canJoin, filing: seam.filing) { await self.flowRun(seam, call, behavior: behavior) }))
            } else if call.definition == behavior.initializationFlowIndex {
                // The initialization flow's requests (F6a-1): the owner's work, with its
                // holds and notes, before the worker's run.
                await initializationFlowWork(call, behavior: behavior)
                result = .flowStep(.result(seam, await flowRun(seam, call, behavior: behavior)))
            } else if call.definition == behavior.leaveFlowIndex || call.definition == behavior.takeoverLeaveFlowIndex,
                      behavior.flowDefinitions[call.definition].links[call.link].label == "resolve" {
                // A leave flow's OnLeave resolvers (F4a): a harness holds them by the seam's filing.
                result = .flowStep(.result(seam, await harnessRun(.onLeave, filing: seam.filing) { await self.flowRun(seam, call, behavior: behavior) }))
            } else {
                result = .flowStep(.result(seam, await flowRun(seam, call, behavior: behavior)))
            }
        case let .syncFollowUp(id, kind, port):
            // The follow-up's wake (K2-2 commit 3c), as the keeper's staged Task: at once, after
            // the delay, or once the writer drained; a cancelled wait returns early.
            switch kind {
            case .afterTurn:
                if let hooks { await hooks.hold(.followUpWake) }
            case let .joinSync(delay):
                if delay > .zero { try? await safeTaskSleep(for: delay) }
            case .writerDrain:
                await port.waitForWriterDrainForInTurnSync()
            }
            hooks?.noteFollowUpWake(id)
            // A follow-up's worker holds this core, and a sync-only turn can arm the next one
            // (events kept by the commit, joins left after it). The keeper's staged Task held
            // the keeper weakly and ended with it; here the worker stops once the keeper this
            // core was built for is gone, or the chain would keep the core alive and running
            // (#700 4d-5 PR C). Nobody can wait on the follow-up's work then, so returning nil
            // here, which skips `endSyncFollowUp`, leaves no waiter behind. The check runs after
            // the wait: a custom port whose writer wait never ends keeps the core alive until it
            // does (the stock ports' waits end with their writers).
            if ownerBox.isReleased { return nil }
            result = .syncFollowUpDue(id: id)
        case let .landFailureCheck(failure):
            // #1498: no work; the hold lets a row keep the noted-not-applied window open.
            await keeperHolds.holds.at(.landFailureCheck)
            result = .landFailure(failure)
        case let .awaitRecordTaken(submission, applied, results, endsTickWork):
            if let hooks { await hooks.hold(.recordHandOff) }
            // A live keeper's `.turnRecord` (4d-5 PR B, from PR C's 0da11d62): the seam the
            // keeper's input drain takes it at, the record enqueued and not yet taken.
            await keeperHolds.holds.at(.turnRecord)
            await submission?.taken()
            result = .recordTaken(applied: applied, results: results, endsTickWork: endsTickWork)
        case let .actionJob(start):
            // As the keeper's staged start: the task goes into the box (a cancel that came first
            // cancels it), runs the resolvers under the job's own abandonment, and its result
            // comes back as `.actionResolved`.
            let resolved = LiveLandTurnsResolved()
            let holds = keeperHolds.holds
            // An attached test harness's deadline setting covers an action's resolvers too.
            let deadlinesOff = keeperHolds.harness?.resolverDeadlinesOff ?? false
            let task = Task<Void, Never> {
                // The keeper's `.actionJobStart` hold, at its seam: the job's task started, its
                // resolvers not yet (the values were built at admission, #769 §3.2).
                await holds.at(.actionJobStart)
                do {
                    let ctx = try await Self.withResolverDeadlines(off: deadlinesOff) {
                        try await ResolverExecutor.executeResolvers(
                            executors: start.executors, resolverContext: start.resolverContext,
                            landContext: start.landContext, abandonment: start.box.abandonment)
                    }
                    resolved.set(.success(ctx.getAllResolverOutputs()))
                } catch {
                    resolved.set(.failure(error))
                }
            }
            start.box.install(task)
            await task.value
            // The keeper's `.actionComplete` hold, at the same point: the resolvers ended, the
            // result not yet delivered (4d-5 PR B, 3c; #1006's `jobCompletesInsideTheWait`).
            await keeperHolds.holds.at(.actionComplete)
            result = .actionResolved(sequence: start.sequence, resolved.value)
        case let .actionJobRelease(sequence, abandonment):
            await abandonment.waitUntilEnded()
            result = .actionJobReleased(sequence: sequence)
        case let .awaitTickRecord(submission, tickId):
            if let hooks { await hooks.hold(.recordHandOff) }
            // A live keeper's `.turnRecord` (4d-5 PR B, from PR C's 0da11d62): the seam
            // `submitTurnRecord` takes it at, the record enqueued and not yet taken.
            await keeperHolds.holds.at(.turnRecord)
            await submission?.taken()
            result = .tickRecordTaken(tickId: tickId)
        case let .shutdownRecord(submission):
            // The core's record hold, as the other record effects take it (Review r1 on #1074).
            if let hooks { await hooks.hold(.recordHandOff) }
            // The keeper's `submitTurnRecord` takes `.turnRecord` for the shutdown turn's record
            // too: the same seam, so a test can hold a stop at its record on both paths.
            await keeperHolds.holds.at(.turnRecord)
            await submission?.taken()
            result = .shutdownRecorded
        }
        if let result, let hooks { hooks.noteInput(result.routeName) }
        // A test harness's settle is re-checked at the end of the keeper's steps (#1136). Every
        // effect handled above returns an input, so its return runs a step; the two paths that
        // return nothing left earlier (a tracked request, and a failed assertion). An effect
        // that returned nothing here would lower the core's count with no step to re-check in.
        assert(result != nil, "LiveLandTurns: an effect returned no input; a harness's settle would not be re-checked")
        return result
    }

    /// OnInitialize's resolvers, for the initialization flow's resolvers link: the run's result, and whether this task was
    /// cancelled (`KeeperInitializationResolved.cancelled`).
    private nonisolated func runInitializeResolvers(
        _ resolving: KeeperInitializeResolving, counter: LandAbandonmentCounter
    ) async -> (Result<LandContext, any Error>, Bool) {
        hooks?.noteInitializeResolving(resolving)
        // As the keeper's driver: the resolvers in a task started through the request's box,
        // which a land failure cancels (#955), then this task's cancellation, read here
        // (Notes/solutions/2026-11-27-a-core-step-reads-the-drivers-task-not-the-callers.md).
        let abandonment = ResolverAbandonment(kind: .onInitialize, counter: counter, metrics: ResolverDeadline.metrics)
        // An attached test harness's deadline setting covers the initialization's run too.
        let deadlinesOff = keeperHolds.harness?.resolverDeadlinesOff ?? false
        let makeRun = {
            Task { () -> Result<LandContext, any Error> in
                do {
                    // Off for the harness: the init override for the run's timer, and the
                    // general and per-kind ones as the other runs bind them, so
                    // `current(for: .onInitialize)` answers nil as well.
                    return .success(try await Self.withResolverDeadlines(off: deadlinesOff) {
                        try await ResolverDeadline.$initOverrideForTesting.withValue(deadlinesOff ? .zero : ResolverDeadline.initOverrideForTesting) {
                            try await ResolverExecutor.executeInitializeResolvers(
                                executors: resolving.executors,
                                resolverContext: resolving.resolverContext,
                                landContext: resolving.ctx,
                                abandonment: abandonment
                            )
                        }
                    })
                } catch {
                    return .failure(error)
                }
            }
        }
        if let hooks { await hooks.hold(.initializeStart) }
        let resolved: Result<LandContext, any Error>
        if let run = resolving.cancellation.start(makeRun) {
            resolved = await withTaskCancellationHandler { await run.value } onCancel: { run.cancel() }
        } else {
            // The box was cancelled before the start (a land failure stepped first).
            resolved = .failure(CancellationError())
        }
        return (resolved, Task.isCancelled)
    }

    /// The initialization's record hand-off, for the initialization flow's record link.
    private nonisolated func awaitInitializeRecord(_ submission: RecorderSubmission?) async {
        if let hooks { await hooks.hold(.initializeRecordHandOff) }
        hooks?.noteInitializeRecord(hasSubmission: submission != nil)
        // A live keeper's `.turnRecord` for the initialization's record (K2-3): the seam the
        // keeper's `performInitialization` takes it at (`submitTurnRecord`), the record
        // enqueued and not yet taken. Only with a submission, as the core's other record
        // effects, which run only when there is one.
        if submission != nil { await keeperHolds.holds.at(.turnRecord) }
        await submission?.taken()
    }

    /// The initialization flow's owner work before its worker runs (F6a-1), by gate: the
    /// resolvers' run, left in the flow's box; the record's hand-off; the loops' hold.
    private nonisolated func initializationFlowWork(_ call: FlowCall, behavior: KeeperBehavior) async {
        guard let box = behavior.flowReads?.initialization else { return }
        switch behavior.flowDefinitions[call.definition].links[call.link].label {
        case KeeperInitializationLink.resolvers:
            guard let resolving = box.pendingResolving else { return }
            let (resolved, cancelled) = await runInitializeResolvers(resolving, counter: abandonmentCounter)
            box.holdResolved(resolved, cancelled: cancelled, for: resolving.cancellation)
            hooks?.noteInitializeResolvedOffered()
        case KeeperInitializationLink.record:
            let record = box.takeRecord()
            guard record.staged else { return }
            await awaitInitializeRecord(record.submission)
        default:
            return
        }
    }

    /// A join's or a leave's resolver run, through an attached test harness's seams (#1136): its
    /// hold first, then the run, with resolver deadlines off when the harness asked. One atomic
    /// load when no harness is attached. `filing`: the flow request's filing when the run is a
    /// flow's worker, so a hold parks it under its own identity (#1154 D2); nil for an
    /// untracked run.
    private nonisolated func harnessRun<T: Sendable>(_ kind: KeeperResolverRunKind, filing: UInt64?, _ run: @Sendable () async -> T) async -> T {
        guard let harness = keeperHolds.harness else { return await run() }
        if let hold = harness.resolverHold { await hold(kind, filing) }
        return await Self.withResolverDeadlines(off: harness.resolverDeadlinesOff, run)
    }

    /// Runs `run` with resolver deadlines off when a test harness asked (#1136): the setting is
    /// bound in the run's own task, so it holds whichever task began the call.
    private nonisolated static func withResolverDeadlines<T: Sendable>(off: Bool, _ run: @Sendable () async throws -> T) async rethrows -> T {
        guard off else { return try await run() }
        // The per-kind overrides are read ahead of the general one, so they are emptied too: a
        // test's short deadline for one kind doesn't reach a run the harness drives.
        return try await ResolverDeadline.$kindOverridesForTesting.withValue([:]) {
            try await ResolverDeadline.$overrideForTesting.withValue(.zero) { try await run() }
        }
    }

    func flush(_ outputs: consuming [KeeperOutput]) {
        let outputs = Array(outputs)
        hooks?.noteFlush(outputs)
        for case .failureTeardown in outputs {
            // A failing land sends `.drainStart` from this task and emits no `.drainStarting`;
            // its loops ended in the step that asked for the teardown (F6d).
            // The keeper's `runFailureTeardown`: the drain, whose notice link tells the port of the
            // failure. Kept, so a test can await it.
            let wait = hooks?.takeFlushHold(.failureTeardown)
            let holds = keeperHolds.holds
            let detour = keeperHolds.drainStartDetour
            failureTeardown.task = Task {
                if let wait { await wait() }
                // The keeper's `.landFailedTeardown` hold (4d-5 PR B, from PR C's e5996072): the
                // failing step already cleared the players; the transport hasn't heard yet.
                // The hold is here, before `.drainStart`: the teardown hasn't begun, so no
                // teardown request is in flight while a test holds it (a test port's settle waits
                // for requests). The drain flow tells the port on its notice link.
                await holds.at(.landFailedTeardown)
                // The keeper's `runFailureTeardown` drains through `drainAfterIdleCheck`, which
                // takes `.drainStart` too (Review r2 on #1063): the same seam when a test asks.
                if let detour { await detour.at(.drainStart) }
                await self.sendNoted(.drainStart)
            }
        }
        if outputs.contains(where: { if case .drainStarting = $0 { true } else { false } }) {
            // The owner's drain start (M7). Unheld, `.drainStart` is queued behind this flush;
            // held, it is sent from a task once the hold returns, as the keeper's
            // `drainAfterIdleCheck` awaits its hold before `drainBegin`. A failing land's drain
            // takes the same hold in its teardown task (above).
            if let wait = hooks?.takeFlushHold(.drainStart) {
                Task {
                    await wait()
                    await self.sendNoted(.drainStart)
                }
            } else if let detour = keeperHolds.drainStartDetour {
                // A live keeper's test hold at `.drainStart` (4d-5 PR B, from PR C's 0da11d62):
                // the same seam, the drain's start held before `drainBegin`, as the keeper's
                // `drainAfterIdleCheck`.
                Task {
                    await detour.at(.drainStart)
                    await self.sendNoted(.drainStart)
                }
            } else {
                sendNoted(.drainStart)
            }
        }
        hooks?.afterFlush(self, outputs)
    }

    private static func resolve(
        _ executors: [any AnyResolverExecutor],
        _ resolverContext: ResolverContext,
        _ landContext: LandContext,
        _ kind: ResolverAbandonment.Kind,
        _ counter: LandAbandonmentCounter
    ) async -> Result<[String: HeldResolverOutput], any Error> {
        do {
            let ctx = try await ResolverExecutor.executeResolvers(
                executors: executors,
                resolverContext: resolverContext,
                landContext: landContext,
                abandonment: ResolverAbandonment(kind: kind, counter: counter, metrics: ResolverDeadline.metrics)
            )
            return .success(ctx.getAllResolverOutputs())
        } catch {
            return .failure(error)
        }
    }
}

/// An action job's result, set by its task and read after it returns.
private final class LiveLandTurnsResolved: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<[String: HeldResolverOutput], any Error> = .failure(CancellationError())
    func set(_ value: Result<[String: HeldResolverOutput], any Error>) { lock.withLock { stored = value } }
    var value: Result<[String: HeldResolverOutput], any Error> { lock.withLock { stored } }
}
