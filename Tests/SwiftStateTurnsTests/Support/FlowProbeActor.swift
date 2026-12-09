import Foundation
import SwiftStateTree
import SwiftStateTurns

// `FlowProbeMachine`'s actor and the board written from outside the core. They sit apart from
// the machine's file, which holds its steps and so starts no task and shares nothing
// (lint-turns' machine-file rule).

/// What is written from outside the core: the land's failure mailbox (#732's
/// `LandFailureMailbox`) and the `.ignoresCancel` callers' set-once cancel flags.
final class ProbeBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: String?
    private var cancelled: Set<InputID> = []
    private var flagReads = 0
    private var onEvent: (@Sendable (String) -> Void)?
    /// Counts the host predicates a probe step reads (#1213's D48 cases).
    let meter = HostCallMeter()

    /// A step's event for the test to reach ("late #n": a late result stepped).
    func event(_ name: String) { lock.withLock { onEvent }?(name) }
    func onEvent(_ hook: @escaping @Sendable (String) -> Void) { lock.withLock { onEvent = hook } }

    var landFailure: String? { lock.withLock { failure } }
    func fail(_ reason: String) { lock.withLock { if failure == nil { failure = reason } } }
    /// The mailbox reads clear again: a final check that reads a condition other than the one
    /// the engine recorded (the release's fail-stop case).
    func recover() { lock.withLock { failure = nil } }
    func cancel(_ caller: InputID) { lock.withLock { _ = cancelled.insert(caller) } }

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
            return cancelled.contains(caller)
        }
    }
}

/// Runs `FlowProbeMachine` on a test clock. A flow's worker opens "at <gate>", waits there
/// (returning early when cancelled), and acts on the actor first when its request says so.
actor FlowProbeActor: TurnActor {
    /// Where a test holds a worker before it returns (#1213): right after its act.
    enum ReturnPoint: Hashable, Sendable { case afterAct }

    let core: TurnCore<FlowProbeMachine>
    nonisolated let mailbox: TurnMailbox<ProbeMail>?
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    nonisolated let board: ProbeBoard
    nonisolated let returnHolds: HoldPoints<ReturnPoint>
    private(set) var acts: [Bool] = []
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
            "deadlinesBeforeCheck": .deadlinesBeforeCheck,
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
         board: ProbeBoard = ProbeBoard(), holdReturn: (@Sendable (ReturnPoint) async -> Void)? = nil) {
        let clock = TestClock(fixture: fixture)
        var returnHolds = HoldPoints<ReturnPoint>()
        returnHolds.install(holdReturn)
        self.returnHolds = returnHolds
        self.fixture = fixture
        self.clock = clock
        self.board = board
        let core = TurnCore(machine: FlowProbeMachine(rules: rules, mutations: mutations), behavior: ProbeBehavior(definitions: definitions, board: board),
                            queueLimit: 64, maxReleasesPerBatch: 16, clock: clock)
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
        case .flow(let seam, let request):
            fixture.open("at " + request.gate)
            _ = await fixture.waitUnlessCancelled(request.gate)
            if request.returnsNil == .always { return nil }
            if request.acts {
                // The act's body opens "act body <instance>": a test sees that it ran.
                let fixture = fixture
                #if DEBUG
                let current = request.holdsAct
                    ? await flowAct(seam, before: {
                        fixture.open("act hold")
                        await fixture.wait("act release")
                    }) { fixture.open("act body \(seam.instance)") }
                    : await flowAct(seam) { fixture.open("act body \(seam.instance)") }
                #else
                let current = await flowAct(seam) { fixture.open("act body \(seam.instance)") }
                #endif
                await noteAct(current)
                await returnHolds.at(.afterAct)
                if request.returnsNil == .afterAct { return nil }
                if !current, request.returnsNil == .afterARefusedAct { return nil }
            }
            return .result(seam, request.fails ? .failure(ProbeFailure(value: request.value)) : .success(request.value))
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

    func flush(_ outputs: consuming [Int]) {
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

    private func noteAct(_ current: Bool) {
        acts.append(current)
        fixture.open("acted \(acts.count)")
    }


    func read<T>(_ body: (borrowing FlowProbeMachine) -> T) -> T { core.read(body) }
    var flows: FlowTable<FlowProbeMachine> { core.read { $0.flows } }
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
