import Foundation
import SwiftStateTree
import SwiftStateTurns

/// A flow's request in the probe: its worker waits at `gate`, then returns `value`, or fails
/// with `ProbeFailure` when `fails`. `acts`: before returning it acts on the actor (D20).
@PlainData
struct ProbeRequest: Sendable {
    var gate: String
    var value: Int
    var fails: Bool = false
    var acts: Bool = false
}

struct ProbeFailure: Error, Equatable {
    let value: Int
}

/// The land's own refusals in the probe's exits.
enum ProbeRefusal: Error, Equatable {
    case landShuttingDown
    case superseded
    case refused(Int)
}

enum ProbeKey: Hashable, Sendable {
    case flow(FlowInstanceID)
    case land
}

/// What is written from outside the core: the land's failure mailbox (#732's
/// `LandFailureMailbox`) and the `.ignoresCancel` callers' set-once cancel flags.
final class ProbeBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: String?
    private var cancelled: Set<InputID> = []
    private var onEvent: (@Sendable (String) -> Void)?

    /// A step's event for the test to reach ("late #n": a late result stepped).
    func event(_ name: String) { lock.withLock { onEvent }?(name) }
    func onEvent(_ hook: @escaping @Sendable (String) -> Void) { lock.withLock { onEvent = hook } }

    var landFailure: String? { lock.withLock { failure } }
    func fail(_ reason: String) { lock.withLock { if failure == nil { failure = reason } } }
    /// The mailbox reads clear again: a final check that reads a condition other than the one
    /// the engine recorded (the release's fail-stop case).
    func recover() { lock.withLock { failure = nil } }
    func cancel(_ caller: InputID) { lock.withLock { _ = cancelled.insert(caller) } }
    func isCancelled(_ caller: InputID) -> Bool { lock.withLock { cancelled.contains(caller) } }
}

struct ProbeBehavior: Sendable {
    let definitions: [FlowDefinition<FlowProbeMachine>]
    let board: ProbeBoard
}

enum ProbeMail: Sendable {
    case drain
    case end
}

/// A core-level host for #954's engine: begins flows, releases barrier keys, drains (dropping
/// the land inputs appended for `.inputTurn` links), ticks (taking them) and ends.
@PlainData
struct FlowProbeMachine: FlowHost {
    enum Input: Sendable {
        /// A normal call: begins `definition` with `value`, the call's caller as its caller.
        case begin(definition: Int, value: Int)
        /// A begin as a control input: it still steps after `.end` (the core takes control inputs
        /// after `endAll`), so a test can begin a flow on an ended core.
        case beginControl(definition: Int, value: Int)
        /// A flow with no caller (a trigger): nobody is answered.
        case trigger(definition: Int, value: Int)
        /// A typed flow's begin through its start (`FlowSet.add`): a caller's, and a trigger's.
        case call(FlowStart<FlowProbeMachine, FlowCaller, Int>, value: Int)
        case fire(FlowStart<FlowProbeMachine, FlowTrigger, Int>, value: Int)
        case resume(FlowInstanceID)
        /// The instance's timer armed for the instant.
        case timer(FlowInstanceID, at: TurnInstant)
        case result(FlowSeam, Result<Int, any Error>)
        /// Releases the barrier key: the event a gate waits for (a leave's end).
        case release(String)
        /// Releases the key with each waiting instance's key held by a request parked at `gate`,
        /// so the resume steps only after the test opens it (a cancel hop lands first).
        case releaseHeld(String, gate: String)
        /// An `.ignoresCancel` caller's wake, after its flag was set.
        case wake(InputID)
        /// The land starts draining: it drops the land inputs appended and not yet taken.
        case drain
        /// A tick: the land inputs appended so far take their turns.
        case tick
        /// The land closes: drops what is pending, then ends the core (`flowEndAll`).
        case end
        case noop
        /// An engine release that matches no key: a step whose final check records the land's
        /// failure, touching no other key (`.release` restarts `.land`, closing its requests).
        case check
        /// A `.block` request returned: its hold on the instance's key ends with this step.
        case unblocked
    }

    enum Effect: Sendable {
        case flow(FlowSeam, ProbeRequest)
        case block(String)
    }

    typealias Output = Int
    typealias Key = ProbeKey
    typealias Reply = Int
    typealias BarrierKey = String
    typealias BarrierPayload = FlowWait<Never>
    typealias Behavior = ProbeBehavior
    typealias Mail = ProbeMail
    typealias FlowRequest = ProbeRequest

    var flows: FlowTable<FlowProbeMachine>
    var draining: Bool = false
    var pendingLand: [UInt64] = []
    /// The reservation a link's apply takes (`takesHold: "reservation"`); every release lowers it.
    var reservations: Int = 0
    /// What the commit links wrote (a join's insert).
    var committed: [Int] = []
    var log: [String] = []

    init(rules: FlowRules, mutations: FlowMutations) { flows = FlowTable(rules: rules, mutations: mutations) }

    func inputPolicy(for input: Input) -> InputPolicy<ProbeKey> {
        switch input {
        case .begin, .call: return .normal(waitsFor: nil, belongsTo: nil)
        default: return .control
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<FlowProbeMachine>) {
        switch input {
        case .begin(let definition, let value):
            flowBegin(definition, caller: turn.input, value: value, &turn)
            turn.behavior.board.event("begun")
        case .beginControl(let definition, let value):
            flowBegin(definition, caller: turn.input, value: value, &turn)
        case .trigger(let definition, let value):
            flowBegin(definition, caller: nil, value: value, &turn)
        case .call(let start, let value):
            if let caller = turn.input { flowBegin(start, caller: caller, value: value, &turn) }
            turn.behavior.board.event("begun")
        case .fire(let start, let value):
            flowBegin(start, value: value, &turn)
        case .resume(let id):
            flowResume(id, &turn)
            turn.behavior.board.event("resumed")
        case .timer(let id, let at):
            flowTimer(id, at: at, &turn)
            turn.behavior.board.event("timer")
        case .result(let seam, let result):
            flowResult(seam, result.map { $0 }, &turn)
            turn.behavior.board.event("result")
        case .release(let key):
            flowRelease(where: { $0 == key }, &turn)
            // An output, so the actor's flush runs between this step and the resumes it queued.
            turn.start(.land)
            turn.emit(0, for: .land)
        case .releaseHeld(let key, let gate):
            turn.start(.land)
            for id in flows.records.filter({ $0.value.waitKey == key }).map(\.key).sorted() {
                turn.request(.block(gate), for: .land, holding: .untilRequestCloses(.flow(id), deadline: .seconds(1000)))
            }
            flowRelease(where: { $0 == key }, &turn)
        case .wake(let caller):
            flowCallerWake(caller, &turn)
        case .drain:
            draining = true
            let dropped = pendingLand
            pendingLand = []
            for sequence in dropped { flowInputDropped(sequence, &turn) }
        case .tick:
            let due = pendingLand
            pendingLand = []
            for sequence in due { flowInputTurn(sequence, &turn) }
        case .end:
            // The engine drops what the land still holds (MF-4), then walks.
            flowEndAll(&turn)
        case .noop:
            break
        case .check:
            flowRelease(where: { _ in false }, &turn)
        case .unblocked:
            turn.behavior.board.event("unblocked")
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<FlowProbeMachine>) {
        flowAbandoned(request, why, &turn)
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<FlowProbeMachine>) {
        if case .result(let seam, _) = input { flowLateResult(seam) }
        turn.behavior.board.event("late")
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<FlowProbeMachine>, _ why: WaitEnd, _ turn: inout Turn<FlowProbeMachine>) {
        // Every barrier wait of this host is a flow's.
        _ = flowWaitEnded(ended, why, &turn)
        turn.behavior.board.event("wait ended")
    }

    mutating func handleMail(_ mail: ProbeMail, _ turn: inout MailTurn<FlowProbeMachine>) {
        switch mail {
        case .drain: draining = true
        case .end: flowEndAll(&turn)
        }
    }

    static func flowDefinitions(_ behavior: ProbeBehavior) -> [FlowDefinition<FlowProbeMachine>] { behavior.definitions }
    static func flowKey(_ instance: FlowInstanceID) -> ProbeKey { .flow(instance) }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at: at) }
    static func flowEffect(_ seam: FlowSeam, _ request: ProbeRequest) -> Effect { .flow(seam, request) }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining() -> Bool { draining }
    func flowCallerFlag(_ caller: InputID, _ behavior: ProbeBehavior) -> Bool { behavior.board.isCancelled(caller) }
    func flowFinalCheck(_ behavior: ProbeBehavior) -> String? { behavior.board.landFailure }
    mutating func flowReleaseHold(_ hold: String, of instance: FlowInstanceID) {
        reservations -= 1
        log.append("release \(hold) \(instance)")
    }
    mutating func flowAppendInputTurn(_ sequence: UInt64) { pendingLand.append(sequence) }
    mutating func flowTakePendingInputTurns() -> [UInt64] {
        defer { pendingLand = [] }
        return pendingLand
    }
}

/// Runs `FlowProbeMachine` on a test clock. A flow's worker opens "at <gate>", waits there
/// (returning early when cancelled), and acts on the actor first when its request says so.
actor FlowProbeActor: TurnActor {
    let core: TurnCore<FlowProbeMachine>
    nonisolated let mailbox: TurnMailbox<ProbeMail>?
    nonisolated let fixture: Fixture
    nonisolated let clock: TestClock
    nonisolated let board: ProbeBoard
    private(set) var acts: [Bool] = []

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
            "beginRunsAfterEnd": .beginRunsAfterEnd,
        ]
        var mutations: FlowMutations = []
        for name in EnvHelpers.getEnvString(key: "FLOW_PROBE_MUTANT", defaultValue: "").split(separator: ",") {
            guard let mutation = names[String(name)] else { fatalError("unknown mutant \(name)") }
            mutations.insert(mutation)
        }
        return mutations
    }

    init(_ definitions: [FlowDefinition<FlowProbeMachine>], rules: FlowRules = rulesFromEnvironment,
         mutations: FlowMutations = mutationsFromEnvironment, fixture: Fixture = Fixture()) {
        let clock = TestClock(fixture: fixture)
        let board = ProbeBoard()
        self.fixture = fixture
        self.clock = clock
        self.board = board
        let core = TurnCore(machine: FlowProbeMachine(rules: rules, mutations: mutations), behavior: ProbeBehavior(definitions: definitions, board: board),
                            queueLimit: 64, maxReleasesPerBatch: 16, clock: clock)
        core.onDiagnostic = { event in fixture.observe(event) }
        board.onEvent { name in fixture.openCounted(name) }
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: FlowProbeMachine.Effect) async -> FlowProbeMachine.Input? {
        switch effect {
        case .flow(let seam, let request):
            fixture.open("at " + request.gate)
            _ = await fixture.waitUnlessCancelled(request.gate)
            if request.acts {
                // The act's body opens "act body <instance>": a test sees that it ran.
                let fixture = fixture
                let current = await flowAct(seam) { fixture.open("act body \(seam.instance)") }
                await noteAct(current)
            }
            return .result(seam, request.fails ? .failure(ProbeFailure(value: request.value)) : .success(request.value))
        case .block(let gate):
            fixture.open("at " + gate)
            _ = await fixture.waitUnlessCancelled(gate)
            return .unblocked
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
    // The deadline hook is the core's debug-only seam (`onDeadlineClosedForTesting`), so these
    // helpers and the cases that use them exist in debug builds only (rev 0.3.5, MF-2).

    /// An act for `seam` from this actor's own executor, between steps (a synchronous
    /// collaborator), right after the next deadline closes its request, before its abandonment.
    func actWhenTheDeadlineCloses(_ seam: FlowSeam) {
        // Strong, and one-shot: the hook clears itself, which breaks the core-to-actor cycle.
        // Not `unowned`: an Asserts toolchain's SIL verifier refuses an unowned capture as the
        // isolated argument of `flowAct` (Windows CI, 6.4.3+Asserts). Not `weak`: the closure
        // would lose the actor's isolation.
        core.onDeadlineClosedForTesting = { _ in
            self.core.onDeadlineClosedForTesting = nil
            self.noteAct(self.flowAct(seam) {})
        }
    }

    /// Calls `hook` right after the next deadline closes its request, before its abandonment.
    /// The hook must not capture this actor strongly (the core holds it).
    func onDeadlineClosed(_ hook: @escaping @Sendable (RequestID) -> Void) {
        core.onDeadlineClosedForTesting = hook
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
    var barrierWaiters: Int { core.barrierWaitersForTesting }
}
