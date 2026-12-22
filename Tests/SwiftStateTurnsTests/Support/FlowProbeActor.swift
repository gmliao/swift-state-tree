import Foundation
import SwiftStateTree
import SwiftStateTurns

// `FlowProbeMachine`'s actor and the board written from outside the core. They sit apart from
// the machine's file, which holds its steps and so starts no task and shares nothing
// (lint-turns' machine-file rule).

/// What is written from outside the core: the land's failure (the keeper's noted failure,
/// `KeeperNotedFailure`) and the `.ignoresCancel` callers' set-once cancel flags.
final class ProbeBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: String?
    /// A failure the next read reports, once (`failOnce`).
    private var onceFailure: String?
    private var cancelled: Set<InputID> = []
    private var everyoneCancelled = false
    private var flagReads = 0
    private var takesMail = false
    /// The host takes `.fail` mail before its final check (#1335 F5-0's row).
    var takesFailureMail: Bool {
        get { lock.withLock { takesMail } }
        set { lock.withLock { takesMail = newValue } }
    }
    private var onEvent: (@Sendable (String) -> Void)?
    /// Counts the host predicates a probe step reads (#1213's D48 cases).
    let meter = HostCallMeter()

    /// A step's event for the test to reach ("late #n": a late result stepped).
    func event(_ name: String) { lock.withLock { onEvent }?(name) }
    func onEvent(_ hook: @escaping @Sendable (String) -> Void) { lock.withLock { onEvent = hook } }

    var landFailure: String? {
        lock.withLock {
            if let once = onceFailure {
                onceFailure = nil
                return once
            }
            return failure
        }
    }
    /// The check reports `reason` at its next read only, then reads clear: a check that recovers
    /// right after the read that recorded it (#1263 r3).
    func failOnce(_ reason: String) { lock.withLock { onceFailure = reason } }
    func fail(_ reason: String) { lock.withLock { if failure == nil { failure = reason } } }
    /// The mailbox reads clear again: a final check that reads a condition other than the one
    /// the engine recorded (the release's fail-stop case).
    func recover() { lock.withLock { failure = nil } }
    func cancel(_ caller: InputID) { lock.withLock { _ = cancelled.insert(caller) } }
    /// Every caller reads as cancelled from now on: a cancel that lands from another thread in the
    /// middle of a segment, set by a link's own closure so the row needs no timing.
    func cancelEveryone() { lock.withLock { everyoneCancelled = true } }

    #if DEBUG
    private var seams: [FlowSeamPassage] = []
    private var seamsDropped = 0
    /// The seam witness a `.takeSeams` step took out of the model.
    func addSeams(_ passages: [FlowSeamPassage], dropped: Int) {
        lock.withLock {
            seams += passages
            seamsDropped += dropped
        }
    }
    func takeSeams() -> (passages: [FlowSeamPassage], dropped: Int) {
        lock.withLock {
            defer {
                seams = []
                seamsDropped = 0
            }
            return (seams, seamsDropped)
        }
    }
    #endif
    /// How many times the host's caller flag was read (`flowCallerFlag`): a failed land's act
    /// reads none (D48).
    var callerFlagReads: Int { lock.withLock { flagReads } }

    func isCancelled(_ caller: InputID) -> Bool {
        lock.withLock {
            flagReads += 1
            return everyoneCancelled || cancelled.contains(caller)
        }
    }
}

/// The probe's access (D64): what a worker's value act gets from `FlowProbeActor`. Not
/// `Sendable`, and it never hands out the actor: it answers which actor it runs on and reads the
/// committed values, on that actor (`assumeIsolated` traps anywhere else).
struct ProbeAccess {
    private unowned let actor: FlowProbeActor
    fileprivate init(_ actor: FlowProbeActor) { self.actor = actor }
    func isOn(_ other: FlowProbeActor) -> Bool { other === actor }
    var committed: [Int] { actor.assumeIsolated { $0.core.read { $0.committed } } }
}

@available(*, unavailable) extension ProbeAccess: Sendable {}

/// No children: `Mirror(reflecting:)` doesn't hand out the actor (D64's limits).
extension ProbeAccess: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

/// Runs `FlowProbeMachine` on a test clock. A flow's worker opens "at <gate>", waits there
/// (returning early when cancelled), and acts on the actor first when its request says so.
actor FlowProbeActor: TurnActor, FlowFenceHost {
    typealias ReturnPoint = ProbeReturnPoint

    /// Every `runOwed` hand-off, one element per entry that ended with an owing core (#546
    /// B3-1c 0a); `owedRun` flattens them in commit order.
    private(set) var owedHandOffs: [[String]] = []
    var owedRun: [String] { owedHandOffs.flatMap { $0 } }
    func runOwed(_ owed: [String]) { owedHandOffs.append(owed) }

    let core: TurnCore<FlowProbeMachine>
    nonisolated let mailbox: TurnMailbox<ProbeMail>?
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    nonisolated let board: ProbeBoard
    nonisolated let behavior: ProbeBehavior
    nonisolated let calls = ProbeCallLog()
    /// Each worker's result, with its seam, in the order the workers returned (#1637's replay row).
    nonisolated let results = ProbeResultLog()
    /// #1637's replay row: a filed request's worker doesn't run (`perform` holds it, then returns
    /// nothing); the test sends the live run's result for its seam.
    nonisolated let replaysResults: Bool
    /// The acts its workers made (`probeRun`, through their `FlowWorker`).
    var acts: [Bool] { behavior.acts.all }
    /// The mail each step took and a replay's divergences. A lock-guarded box, not actor state:
    /// the Windows 6.4.3 compiler's SIL verifier crashed on an `[unowned self]` hook appending
    /// to actor state (#1213).
    nonisolated let mailRecords = MailRecords<ProbeMail>()
    var recordedMail: [MailRecordEntry<ProbeMail>] { mailRecords.entries }
    var replayDivergences: [TurnReplayDivergence] { mailRecords.diverged }

    /// `FLOW_PROBE_RULES_OFF` (comma-separated rule names) turns rules off for a failing-first
    /// run: with a rule off the engine is plan rev 0.3.3's, and that rule's cases fail.
    static var rulesFromEnvironment: FlowRules {
        let names: [String: FlowRules] = [
            "liveCallerCancel": .liveCallerCancel, "wakeThroughSeam": .wakeThroughSeam,
            "oneTerminalPerRequest": .oneTerminalPerRequest, "settleOnFailedCheck": .settleOnFailedCheck,
            "stageUntilCommit": .stageUntilCommit, "dropStepOwnsInputTurn": .dropStepOwnsInputTurn,
            "resultOrderPerKind": .resultOrderPerKind, "scopeAtAct": .scopeAtAct,
            "deliveryEndsCancel": .deliveryEndsCancel, "waitKeepsItsOutcome": .waitKeepsItsOutcome,
            "settleClearsEvents": .settleClearsEvents, "failStop": .failStop,
            "deadlinesBeforeCheck": .deadlinesBeforeCheck, "supersedeWalk": .supersedeWalk,
        ]
        var rules = FlowRules.all
        for name in EnvHelpers.getEnvString(key: "FLOW_PROBE_RULES_OFF", defaultValue: "").split(separator: ",") {
            guard let rule = names[String(name)] else { fatalError("unknown rule \(name)") }
            rules.remove(rule)
        }
        return rules
    }

    /// `FLOW_PROBE_MUTANT` (comma-separated names): another wrong implementation per rule, which
    /// that rule's cases must also catch.
    static var mutationsFromEnvironment: FlowMutations {
        let names: [String: FlowMutations] = [
            "flagOnlyCancel": .flagOnlyCancel, "deliveryEndsCancelForFlows": .deliveryEndsCancelForFlows,
            "rewaitFullTimeout": .rewaitFullTimeout, "walkKeepsInFlight": .walkKeepsInFlight,
            "settleKeepsResumeFlags": .settleKeepsResumeFlags, "dropCleanupWithoutReply": .dropCleanupWithoutReply,
            "refuseEveryAct": .refuseEveryAct, "actReadsMirrorOnly": .actReadsMirrorOnly,
            "wakeSkipsSuperseded": .wakeSkipsSuperseded, "waitsFiledEagerly": .waitsFiledEagerly,
            "handlerLosesLoneFailure": .handlerLosesLoneFailure, "rewaitEarliestDeadline": .rewaitEarliestDeadline,
            "actSkipsBody": .actSkipsBody, "settleSkipsInputTurns": .settleSkipsInputTurns,
            "failStopResumesOnly": .failStopResumesOnly, "requestDeadlineInCommit": .requestDeadlineInCommit,
            "releaseTrustsCheck": .releaseTrustsCheck, "actIgnoresFailure": .actIgnoresFailure,
            "finishTrustsCheck": .finishTrustsCheck, "wakeIgnoresFailure": .wakeIgnoresFailure,
            "beginRunsAfterEnd": .beginRunsAfterEnd, "beginIgnoresCancel": .beginIgnoresCancel,
            "actIgnoresCancel": .actIgnoresCancel, "claimBeforeDecision": .claimBeforeDecision,
            "beginIgnoresDrain": .beginIgnoresDrain,
            "wakeRefilesCancelled": .wakeRefilesCancelled,
            "noResultIgnored": .noResultIgnored,
            "lateNilIgnored": .lateNilIgnored, "refusalSkipsSeam": .refusalSkipsSeam,
            "refusedActRunsBody": .refusedActRunsBody, "flowEndIgnoresMatch": .flowEndIgnoresMatch,
            "flowEndSkipsOwnWait": .flowEndSkipsOwnWait, "flowEndIgnoresFailure": .flowEndIgnoresFailure,
            "flowEndRunsAfterEnd": .flowEndRunsAfterEnd,
            "supersedeAfterCheck": .supersedeAfterCheck, "supersedeEndsInPartOne": .supersedeEndsInPartOne,
            "supersedeSkipsInputTurn": .supersedeSkipsInputTurn,
            "decidingLeftSet": .decidingLeftSet, "decidingSetAfterDecision": .decidingSetAfterDecision,
            "abandonedAfterKeyEnd": .abandonedAfterKeyEnd,
            "staleAnswerKeepsThen": .staleAnswerKeepsThen, "staleAnswerRunsOwes": .staleAnswerRunsOwes,
            "tokenFromCallersAtStart": .tokenFromCallersAtStart, "replyKeepsCaller": .replyKeepsCaller,
            "stepWaitWithoutCallerParks": .stepWaitWithoutCallerParks, "stepNowReadsWallClock": .stepNowReadsWallClock,
            "waitAnswerStagedFirst": .waitAnswerStagedFirst, "keepAnswerStagedFirst": .keepAnswerStagedFirst,
            // #1637 PR 1b-2 (M1–M9).
            "ownWakeBeforeQueue": .ownWakeBeforeQueue, "signalRunsAsOwnWake": .signalRunsAsOwnWake,
            "consumedWakeUncounted": .consumedWakeUncounted, "waitInSignalFlowStagedFirst": .waitInSignalFlowStagedFirst,
            "signalBoundOffByOne": .signalBoundOffByOne, "droppedSignalsUncounted": .droppedSignalsUncounted,
            "groupKeyedByName": .groupKeyedByName, "refusalAfterEnqueue": .refusalAfterEnqueue,
            "tokenAfterAnswer": .tokenAfterAnswer, "sequenceReadsSupersede": .sequenceReadsSupersede,
            "stepAfterCommitHostOnly": .stepAfterCommitHostOnly,
            "owesOutsideCommitStaged": .owesOutsideCommitStaged,
            "endingKeysOneStepLate": .endingKeysOneStepLate, "endingKeysBeforeFinalCheck": .endingKeysBeforeFinalCheck,
            "endingKeysOutsideCommitStaged": .endingKeysOutsideCommitStaged, "endingKeysEngineKeyStaged": .endingKeysEngineKeyStaged,
            // #1736 §5.4.
            "replySpentAtStaging": .replySpentAtStaging, "exitSkipsTerminalReply": .exitSkipsTerminalReply,
            "replySpentNotPersisted": .replySpentNotPersisted,
            "tokenWaitNotMinted": .tokenWaitNotMinted,
            "conversationAnswerOff": .conversationAnswerOff,
            "callerFlowRefusesConversation": .callerFlowRefusesConversation,
            "handoffKeepsRepliedToken": .handoffKeepsRepliedToken,
            "conversationRunsSteps": .conversationRunsSteps,
            "rewaitReadsCaller": .rewaitReadsCaller,
        ]
        var mutations: FlowMutations = []
        for name in EnvHelpers.getEnvString(key: "FLOW_PROBE_MUTANT", defaultValue: "").split(separator: ",") {
            guard let mutation = names[String(name)] else { fatalError("unknown mutant \(name)") }
            mutations.insert(mutation)
        }
        return mutations
    }

    init(_ definitions: [FlowDefinition<FlowProbeMachine>], rules: FlowRules = rulesFromEnvironment,
         mutations: FlowMutations = mutationsFromEnvironment, fixture: Fixture = Fixture(),
         board: ProbeBoard = ProbeBoard(), holdReturn: (@Sendable (ReturnPoint) async -> Void)? = nil, replaysResults: Bool = false,
         maxReleasesPerBatch: Int = 16) {
        self.replaysResults = replaysResults
        let clock = TestClock(fixture: fixture)
        var returnHolds = HoldPoints<ReturnPoint>()
        returnHolds.install(holdReturn)
        self.fixture = fixture
        self.clock = clock
        self.board = board
        let behavior = ProbeBehavior(definitions: definitions, board: board, fixture: fixture, returnHolds: returnHolds)
        self.behavior = behavior
        let core = TurnCore(machine: FlowProbeMachine(rules: rules, mutations: mutations), behavior: behavior,
                            queueLimit: 64, maxReleasesPerBatch: maxReleasesPerBatch, clock: clock)
        core.onDiagnostic = { event in
            fixture.observe(event)
            if case .idleCompletion = event { fixture.open("nil returned") }
        }
        board.onEvent { name in
            fixture.openCounted(name)
            if name == "abandoned noResult" { fixture.open("nil returned") }
        }
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: FlowProbeMachine.Effect) async -> FlowProbeMachine.Input? {
        switch effect {
        case .flow(let seam, let call):
            calls.append(seam, call)
            // #1637's replay row: the worker doesn't run; the test sends the recorded result.
            if replaysResults, let request = call.ask as? ProbeRequest {
                fixture.open("perform " + request.gate)
                _ = await fixture.waitUnlessCancelled("replay " + request.gate)
                return nil
            }
            // The host answers in place of the link's `run` (`hostAnswers`): another type than
            // the link resolves.
            if let request = call.ask as? ProbeRequest, request.hostAnswers {
                fixture.open("at " + request.gate)
                _ = await fixture.waitUnlessCancelled(request.gate)
                return .result(seam, .success(request.value))
            }
            if let request = call.ask as? ProbeRequest, request.holdsBeforeRun {
                fixture.open("perform " + request.gate)
                _ = await fixture.waitUnlessCancelled("before " + request.gate)
            }
            let result = await flowRun(seam, call, behavior: behavior)
            results.append(seam, result)
            if case .failure(let error) = result, error is ProbeNoResult { return nil }
            if let request = call.ask as? ProbeRequest, request.hostDropsResult { return nil }
            return .result(seam, result)
        case .block(let gate):
            fixture.open("at " + gate)
            _ = await fixture.waitUnlessCancelled(gate)
            return .unblocked
        case .hostNil(let gate):
            fixture.open("at " + gate)
            await fixture.wait(gate)
            return nil
        }
    }

    /// Cancelled by the next flush: between the release's step and the resume it queued.
    private var cancelOnFlush: Task<Int, any Error>?

    /// Every output the core flushed, in order (#1679's emit-and-end row).
    private(set) var flushedOutputs: [Int] = []

    func flush(_ outputs: consuming [Int]) {
        flushedOutputs.append(contentsOf: outputs)
        if let task = cancelOnFlush {
            cancelOnFlush = nil
            task.cancel()
        }
    }

    func cancel(onNextFlush task: Task<Int, any Error>) { cancelOnFlush = task }

    #if DEBUG
    // The deadline hook is the core's debug-only seam (`hooks.onDeadlineClosedForTesting`), so these
    // helpers and the cases that use them exist in debug builds only (rev 0.3.5, MF-2).

    /// An act for `seam` from this actor's own executor, between steps (a synchronous
    /// collaborator), right after the next deadline closes its request, before its abandonment.
    func actWhenTheDeadlineCloses(_ seam: FlowSeam) {
        // Strong, and one-shot: the hook clears itself, which breaks the core-to-actor cycle.
        // Not `unowned`: an Asserts toolchain's SIL verifier refuses an unowned capture as the
        // isolated argument of `flowAct` (Windows CI, 6.4.3+Asserts). Not `weak`: the closure
        // would lose the actor's isolation.
        core.hooks.onDeadlineClosedForTesting = { _ in
            self.core.hooks.onDeadlineClosedForTesting = nil
            self.noteAct(self.flowAct(seam) {})
        }
    }

    /// Calls `hook` right after the next deadline closes its request, before its abandonment.
    /// The hook must not capture this actor strongly (the core holds it).
    func onDeadlineClosed(_ hook: @escaping @Sendable (RequestID) -> Void) {
        core.hooks.onDeadlineClosedForTesting = hook
    }
    #endif

    #if DEBUG
    /// Takes the engine's seam witness: a step moves it to the board, and this reads it there.
    /// Between steps the core is idle, so the step runs inside `send`.
    func takeSeamWitness() -> (passages: [FlowSeamPassage], dropped: Int) {
        send(.takeSeams)
        return board.takeSeams()
    }
    #endif

    func withAccess<T: Sendable>(_ body: (borrowing ProbeAccess) -> T) -> T {
        body(ProbeAccess(self))
    }

    private func noteAct(_ current: Bool) {
        fixture.open("acted \(behavior.acts.append(current))")
    }


    func read<T>(_ body: (borrowing FlowProbeMachine) -> T) -> T { core.read(body) }
    var flows: FlowTable<FlowProbeMachine> { core.read { $0.flows } }
    /// #1746: the barrier's registered waiters, callers and minted ones.
    var barrierWaiterCount: Int { core.barrierWaitersForTesting }
    var log: [String] { core.read { $0.log } }
    var reservations: Int { core.read { $0.reservations } }
    var committed: [Int] { core.read { $0.committed } }
    var turnStats: TurnStats { core.stats }
    var model: FlowProbeMachine { core.read { $0 } }
    var barrierWaiters: Int { core.barrierWaitersForTesting }
    var cancellationFlags: Int { core.cancelledCallersForTesting }
    var staleActsRefused: Int { core.staleActsRefused }

    /// Records the mail each step takes, for a replay (#1213's host nil case).
    func recordMail() {
        let records = mailRecords
        core.onMailTaken = { key, mail, now in records.append(MailRecordEntry(key: key, mail: mail, now: now)) }
    }

    func replay(_ entries: [MailRecordEntry<ProbeMail>]) {
        let records = mailRecords
        core.onReplayDivergence = { records.diverged($0) }
        core.replayMail(entries)
    }
}
