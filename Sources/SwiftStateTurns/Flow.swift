// #954 step 1 (a probe branch, never merged): the chain engine's minimum on the turn core.
//
// It pins the engine's precedence and settlement rules (Review's NOT GO on plan rev 0.3.3,
// MF-1 to MF-5, and the fence at a cross-core act) as tests on a core-level machine, before the
// engine lands (plan step 3). The typed chain is P9's and isn't here: a link is an untyped
// value over one carried type per host. The keeper's join on the engine waits for #1097 step 3.
//
// Each rule has a switch (`FlowRules`). With a rule off, the engine behaves as plan rev 0.3.3
// wrote it, which is how each rule's test was seen to fail first; the switches are the probe's
// mutants too.

/// One flow instance's ID, from the engine's counter.
package struct FlowInstanceID: Hashable, Comparable, Sendable, CustomStringConvertible {
    package let raw: UInt64
    package init(raw: UInt64) { self.raw = raw }
    package static func < (a: Self, b: Self) -> Bool { a.raw < b.raw }
    package var description: String { "f\(raw)" }
}

/// A supersede scope (plan §4.3): the latest instance that claimed it is the only live one.
package struct FlowScope: Hashable, Sendable {
    package let name: String
    package init(_ name: String) { self.name = name }
}

/// A request's identity: its instance, the instance key's generation, its link and a filing
/// number unique in the engine, so a late result names exactly one request.
package struct FlowSeam: Hashable, Sendable {
    package let instance: FlowInstanceID
    package let generation: Generation
    package let link: Int
    package let filing: UInt64
}

/// The engine's own failures.
package enum FlowError: Error, Equatable, Sendable {
    case deadline(link: Int)
    case gateBound(link: Int)
    /// A `runsIn: .inputTurn` link's input was dropped before its turn (the land closing).
    case landClosed
    /// The land failed its final check: the framework's answer, no exit body (§4.8).
    case landFailed(String)
}

/// Where a `.prepare` link's result is decided: in its completion's step, or in the land input
/// turn that takes the appended result (the join, plan §3.1).
package enum FlowRunsIn: Sendable { case completion, inputTurn }

package enum FlowVerdict<Value: Sendable>: Sendable {
    case accept(Value)
    case refuse(any Error)
}

package enum FlowGateStep<M: FlowHost> {
    case open(M.FlowValue)
    case wait(M.BarrierKey, timeout: Duration?)
}

/// What an exit answers the caller.
package enum FlowExit<Value: Sendable>: Sendable {
    case done(Value)
    case refused(any Error)
    case failed(any Error)
}

/// A link: named by its first stage (plan §3.2). `validate` reads, `apply` writes and can't fail.
package enum FlowLink<M: FlowHost>: Sendable {
    case apply(String, apply: @Sendable (inout M, M.FlowValue) -> M.FlowValue)
    /// `supersedes`: the scope this link's first run claims, read from the link's input, before
    /// its validate. `takesHold`: a hold its apply takes, provisional until the step commits.
    case validate(
        String,
        supersedes: (@Sendable (M.FlowValue) -> FlowScope)?,
        takesHold: String?,
        validate: @Sendable (M, M.FlowValue) -> FlowVerdict<M.FlowValue>,
        apply: @Sendable (inout M, M.FlowValue, M.FlowValue) -> M.FlowValue
    )
    /// `prepare` returns the request; its result reaches `validate` and `apply` in one segment.
    case prepare(
        String,
        deadline: Duration?,
        runsIn: FlowRunsIn,
        prepare: @Sendable (M, M.FlowValue) -> M.FlowRequest,
        validate: @Sendable (M, M.FlowValue) -> FlowVerdict<M.FlowValue>,
        apply: @Sendable (inout M, M.FlowValue, M.FlowValue) -> M.FlowValue
    )
    case gate(String, maxRuns: Int, body: @Sendable (M, M.FlowValue, _ waited: Bool) -> FlowGateStep<M>)

    var name: String {
        switch self {
        case .apply(let name, _), .validate(let name, _, _, _, _), .prepare(let name, _, _, _, _, _), .gate(let name, _, _): name
        }
    }
}

/// Which of a failed result and the caller's cancel a result seam routes first (MF-5).
package enum FlowResultOrder: Sendable {
    /// A flow's order (§4.2): the cancel is checked before the failure is routed (today's join).
    case cancelFirst
    /// A handler's (an action's) order: today's `completeActionBody` answers a failed resolution
    /// with its error whatever the cancel, and checks the cancel on success only (LK:6905–6910).
    case failureFirst
}

package struct FlowDefinition<M: FlowHost>: Sendable {
    package var name: String
    package var links: [FlowLink<M>]
    /// The link that carries `commits: .cancelContract`: past it the caller's cancel isn't read.
    package var commitLink: Int?
    /// Holds the engine releases on every exit (`holds(.reservation)`).
    package var holds: [String]
    package var resultOrder: FlowResultOrder
    package var onDrain: @Sendable (M, Int) -> FlowExit<M.FlowValue>
    package var onSuperseded: @Sendable (M, Int) -> FlowExit<M.FlowValue>
    package var onCancelled: @Sendable (M, Int) -> FlowExit<M.FlowValue>
    package var onFailure: @Sendable (M, Int, any Error) -> FlowExit<M.FlowValue>

    package init(
        name: String,
        links: [FlowLink<M>],
        commitLink: Int? = nil,
        holds: [String] = [],
        resultOrder: FlowResultOrder = .cancelFirst,
        onDrain: @escaping @Sendable (M, Int) -> FlowExit<M.FlowValue>,
        onSuperseded: @escaping @Sendable (M, Int) -> FlowExit<M.FlowValue>,
        onCancelled: @escaping @Sendable (M, Int) -> FlowExit<M.FlowValue>,
        onFailure: @escaping @Sendable (M, Int, any Error) -> FlowExit<M.FlowValue>
    ) {
        self.name = name
        self.links = links
        self.commitLink = commitLink
        self.holds = holds
        self.resultOrder = resultOrder
        self.onDrain = onDrain
        self.onSuperseded = onSuperseded
        self.onCancelled = onCancelled
        self.onFailure = onFailure
    }
}

/// The rules Review's second NOT GO asked for, one switch each. Off: plan rev 0.3.3's behavior.
package struct FlowRules: OptionSet, Sendable, Hashable {
    package let rawValue: UInt16
    package init(rawValue: UInt16) { self.rawValue = rawValue }

    /// MF-1: a seam reads the caller's cancel live (the host's flag, or `Turn.callerWaits`),
    /// never the release's snapshot carried into the resume's step.
    package static let liveCallerCancel = FlowRules(rawValue: 1 << 0)
    /// MF-1: the `.ignoresCancel` caller's wake goes through the seam order (drain and
    /// superseded first), not straight to `onCancelled`.
    package static let wakeThroughSeam = FlowRules(rawValue: 1 << 1)
    /// MF-2: one terminal transition per request: an abandonment is a seam (drain, superseded,
    /// cancel, then the deadline), and one whose instance already ended is cleanup only.
    package static let oneTerminalPerRequest = FlowRules(rawValue: 1 << 2)
    /// MF-3: a failed final check settles in its own step, framework code only.
    package static let settleOnFailedCheck = FlowRules(rawValue: 1 << 3)
    /// MF-3: new requests and waits are filed at the commit, not as part 1 asks for them.
    package static let stageUntilCommit = FlowRules(rawValue: 1 << 4)
    /// MF-4: the step that drops a pending `.inputTurn` input owns that instance's end.
    package static let dropStepOwnsInputTurn = FlowRules(rawValue: 1 << 5)
    /// MF-5: a definition's `resultOrder` is honored (a handler routes a failure first).
    package static let resultOrderPerKind = FlowRules(rawValue: 1 << 6)
    /// Should 2: a cross-core act checks the scope's fence as well as the generation.
    package static let scopeAtAct = FlowRules(rawValue: 1 << 7)

    package static let all: FlowRules = [
        .liveCallerCancel, .wakeThroughSeam, .oneTerminalPerRequest, .settleOnFailedCheck,
        .stageUntilCommit, .dropStepOwnsInputTurn, .resultOrderPerKind, .scopeAtAct,
    ]
}

/// One instance: plain data, in the host's table.
package struct FlowRecord<M: FlowHost>: Sendable {
    package var definition: Int
    package var generation: Generation?
    /// The link the instance is at.
    package var link: Int
    package var caller: InputID?
    package var value: M.FlowValue
    package var scope: FlowScope?
    /// The current gate's runs, and whether it waited before this run.
    package var runs: Int = 0
    package var waited: Bool = false
    package var inFlight: RequestID?
    package var waitKey: M.BarrierKey?
    package var resumeQueued = false
    /// Rev 0.3.3's carried snapshot (`ReleasedWait.cancelled`), read only with MF-1's rule off.
    package var releasedCancelled = false
    package var waitRefused = false
    package var inputTurn: UInt64?
    package var holds: [String] = []
    /// A failed final check consumed this instance's only event: the land's end ends it.
    package var awaitingEnd = false
}

/// The engine's table, held by the host machine as plain data.
package struct FlowTable<M: FlowHost>: Sendable {
    package var rules: FlowRules = .all
    package var nextInstance: UInt64 = 0
    package var nextFiling: UInt64 = 0
    package var nextInputTurn: UInt64 = 0
    package var records: [FlowInstanceID: FlowRecord<M>] = [:]
    package var inFlight: [RequestID: FlowSeam] = [:]
    /// Requests whose instance ended while their worker still runs: each leaves at its late result.
    package var retiring: Set<FlowSeam> = []
    package var latest: [FlowScope: FlowInstanceID] = [:]
    package var inputTurns: [UInt64: FlowInstanceID] = [:]
    /// Set by a failed final check: from then on no exit body runs.
    package var landFailure: String?
    /// Witnesses the tests read.
    package var endedTwice = 0
    package var waitEndedForAFlow = 0
    package var lateUnmatched = 0
    package var exitLog: [String] = []
    package var holdsReleased: [String] = []
    package var commits = 0
    package var settlements = 0

    package init(rules: FlowRules = .all) { self.rules = rules }

    package var isEmpty: Bool { records.isEmpty && retiring.isEmpty && inFlight.isEmpty }
}

/// A machine that hosts flows. Its barrier waits are the flows' (payload: the instance).
package protocol FlowHost: TurnMachine where BarrierPayload == FlowInstanceID {
    associatedtype FlowValue: Sendable
    associatedtype FlowRequest: Sendable
    var flows: FlowTable<Self> { get set }
    static func flowDefinitions(_ behavior: Behavior) -> [FlowDefinition<Self>]
    static func flowKey(_ instance: FlowInstanceID) -> Key
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input
    static func flowEffect(_ seam: FlowSeam, _ request: FlowRequest) -> Effect
    static func flowReply(_ value: FlowValue) -> Reply
    /// The drain predicate (seam check 2).
    func flowIsDraining() -> Bool
    /// An `.ignoresCancel` caller's set-once flag, written outside the core.
    func flowCallerFlag(_ caller: InputID, _ behavior: Behavior) -> Bool
    /// The final fail-stop check (§4.8, part 2): the land's failure, if it failed.
    func flowFinalCheck(_ behavior: Behavior) -> String?
    /// Framework bookkeeping only (§4.8): frees a hold.
    mutating func flowReleaseHold(_ hold: String, of instance: FlowInstanceID)
    /// Appends a `.inputTurn` link's result as the land's input `sequence`.
    mutating func flowAppendInputTurn(_ sequence: UInt64)
}

/// What one engine step asked for in part 1, done in part 3 (or settled).
package struct FlowStaging<M: FlowHost> {
    var replies: [(InputID, Result<M.Reply, any Error>)] = []
    var begun: [FlowInstanceID] = []
    var writes: [FlowInstanceID: FlowRecord<M>] = [:]
    var removed: [(FlowInstanceID, FlowRecord<M>)] = []
    var requests: [(FlowInstanceID, Int, M.FlowRequest, Duration?)] = []
    var waits: [(FlowInstanceID, InputID, M.BarrierKey, Duration?)] = []
    var rewaits: [FlowInstanceID] = []
    var claims: [(FlowScope, FlowInstanceID)] = []
    var provisionalHolds: [(FlowInstanceID, String)] = []
    var inputTurns: [(UInt64, FlowInstanceID)] = []
    var resumes: [FlowInstanceID] = []
    /// Events this step consumed, for a settlement: a request's result, an input turn.
    var consumedRequests: [(RequestID, FlowInstanceID)] = []
    var consumedInputTurns: [(UInt64, FlowInstanceID)] = []
    var consumedResumes: [FlowInstanceID] = []
    /// The walk's: every flow wait is taken at the commit. A wake's: its key's.
    var takeAllWaits = false
    var takeWaitKeys: [M.BarrierKey] = []
    var isEndStep = false
}

enum FlowExitKind {
    case drain, superseded, cancelled
    case failure(any Error)
    case done
    /// The framework's own answer: no exit body runs.
    case framework(any Error)

    var label: String {
        switch self {
        case .drain: "drain"
        case .superseded: "superseded"
        case .cancelled: "cancelled"
        case .failure(let error): "failure(\(error))"
        case .done: "done"
        case .framework(let error): "framework(\(error))"
        }
    }
}

// MARK: - Entry points: each is one engine step in three parts (§4.8)

extension FlowHost {
    var flowRules: FlowRules { flows.rules }

    /// Begins `definition` for `caller` (nil: a trigger) with `value`, in the host's step.
    package mutating func flowBegin(_ definition: Int, caller: InputID?, value: FlowValue, _ turn: inout Turn<Self>) {
        var staging = FlowStaging<Self>()
        flows.nextInstance += 1
        let id = FlowInstanceID(raw: flows.nextInstance)
        var record = FlowRecord<Self>(definition: definition, link: 0, caller: caller, value: value)
        staging.begun.append(id)
        if !flowRules.contains(.stageUntilCommit) {
            // Rev 0.3.3: the key starts now, so part 1 can file at once.
            turn.start(Self.flowKey(id))
            record.generation = turn.generation(of: Self.flowKey(id))
        }
        advance(&record, id, &staging, &turn)
        finishStep(&staging, &turn)
    }

    /// The host's release of barrier keys: each released flow wait's instance resumes in a later
    /// step (§4.8: what a commit wakes runs in a later step).
    package mutating func flowRelease(where matches: (BarrierKey) -> Bool, _ turn: inout Turn<Self>) {
        let released = turn.release(where: matches)
        for wait in released {
            guard var record = flows.records[wait.payload] else { continue }
            record.waitKey = nil
            record.resumeQueued = true
            record.releasedCancelled = wait.cancelled
            flows.records[wait.payload] = record
            turn.queue(Self.flowResumeInput(wait.payload), behind: Self.flowKey(wait.payload))
        }
    }

    /// A queued resume: the seam, then the gate runs again.
    package mutating func flowResume(_ id: FlowInstanceID, _ turn: inout Turn<Self>) {
        guard var record = flows.records[id], record.resumeQueued else { return }
        var staging = FlowStaging<Self>()
        record.resumeQueued = false
        staging.consumedResumes.append(id)
        if record.waitRefused {
            exit(record, id, .cancelled, &staging, &turn)
        } else if let kind = seamExit(record, id, failure: nil, &turn) {
            exit(record, id, kind, &staging, &turn)
        } else {
            advance(&record, id, &staging, &turn)
        }
        finishStep(&staging, &turn)
    }

    /// An `.ignoresCancel` caller's wake, sent after its flag was set (§4.5).
    package mutating func flowCallerWake(_ caller: InputID, _ turn: inout Turn<Self>) {
        guard flowCallerFlag(caller, turn.behavior),
              let found = flows.records.first(where: { $0.value.caller == caller && $0.value.waitKey != nil }),
              let key = found.value.waitKey else { return }
        let (id, record) = (found.key, found.value)
        var staging = FlowStaging<Self>()
        // The wake releases the key's waits; the cancelled caller's instance ends, the others
        // wait again (`wakeCancelledCallers`).
        let others = flows.records.filter { $0.key != id && $0.value.waitKey == key }.map(\.key).sorted()
        staging.takeWaitKeys = [key]
        staging.rewaits = others
        let kind: FlowExitKind
        if flowRules.contains(.wakeThroughSeam) {
            kind = seamExit(record, id, failure: nil, &turn) ?? .cancelled
        } else {
            kind = .cancelled
        }
        exit(record, id, kind, &staging, &turn)
        finishStep(&staging, &turn)
    }

    /// A `.prepare` link's result, in its completion's step.
    package mutating func flowResult(_ seam: FlowSeam, _ result: Result<FlowValue, any Error>, _ turn: inout Turn<Self>) {
        guard var record = flows.records[seam.instance], record.generation == seam.generation,
              let request = record.inFlight, flows.inFlight[request] == seam else {
            flows.lateUnmatched += 1
            return
        }
        var staging = FlowStaging<Self>()
        staging.consumedRequests.append((request, seam.instance))
        record.inFlight = nil
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        let failure: (any Error)? = if case .failure(let error) = result { error } else { nil }
        if let kind = seamExit(record, seam.instance, failure: failure, order: order(of: definition), &turn) {
            exit(record, seam.instance, kind, &staging, &turn)
        } else if case .success(let value) = result {
            guard case .prepare(_, _, let runsIn, _, let validate, let apply) = definition.links[record.link] else {
                preconditionFailure("#954 probe: a result for a link that files none")
            }
            switch runsIn {
            case .completion:
                if decide(&record, seam.instance, value, validate, apply, supersedes: nil, takesHold: nil, &staging, &turn) {
                    record.link += 1
                    advance(&record, seam.instance, &staging, &turn)
                }
            case .inputTurn:
                record.value = value
                flows.nextInputTurn += 1
                staging.inputTurns.append((flows.nextInputTurn, seam.instance))
                staging.writes[seam.instance] = record
            }
        }
        finishStep(&staging, &turn)
    }

    /// The land's input turn that takes an appended `.inputTurn` result.
    package mutating func flowInputTurn(_ sequence: UInt64, _ turn: inout Turn<Self>) {
        guard let id = flows.inputTurns[sequence], var record = flows.records[id] else { return }
        var staging = FlowStaging<Self>()
        staging.consumedInputTurns.append((sequence, id))
        record.inputTurn = nil
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        if let kind = seamExit(record, id, failure: nil, &turn) {
            exit(record, id, kind, &staging, &turn)
        } else if case .prepare(_, _, _, _, let validate, let apply) = definition.links[record.link] {
            if decide(&record, id, record.value, validate, apply, supersedes: nil, takesHold: nil, &staging, &turn) {
                record.link += 1
                advance(&record, id, &staging, &turn)
            }
        }
        finishStep(&staging, &turn)
    }

    /// The land dropped the appended input `sequence` before its turn (the drain).
    package mutating func flowInputDropped(_ sequence: UInt64, _ turn: inout Turn<Self>) {
        guard flowRules.contains(.dropStepOwnsInputTurn) else { return }
        guard let id = flows.inputTurns[sequence], let record = flows.records[id] else { return }
        var staging = FlowStaging<Self>()
        staging.consumedInputTurns.append((sequence, id))
        exit(record, id, .framework(FlowError.landClosed), &staging, &turn)
        finishStep(&staging, &turn)
    }

    /// `handleAbandoned`'s forward. True: the request was a flow's.
    @discardableResult
    package mutating func flowAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>) -> Bool {
        guard let seam = flows.inFlight[request] else { return false }
        let rule = flowRules.contains(.oneTerminalPerRequest)
        guard var record = flows.records[seam.instance], record.inFlight == request else {
            // The instance already ended (the end's walk, an exit): cleanup only.
            flows.inFlight.removeValue(forKey: request)
            flows.retiring.insert(seam)
            if !rule, why == .deadline { flows.endedTwice += 1 }
            return true
        }
        guard why == .deadline else {
            // `.keyEnded`: the instance's own end closed it; `.cancelled` the engine never asks.
            flows.inFlight.removeValue(forKey: request)
            flows.retiring.insert(seam)
            return true
        }
        var staging = FlowStaging<Self>()
        staging.consumedRequests.append((request, seam.instance))
        record.inFlight = nil
        flows.inFlight.removeValue(forKey: request)
        flows.retiring.insert(seam)
        let deadline = FlowError.deadline(link: seam.link)
        let kind: FlowExitKind = rule ? (seamExit(record, seam.instance, failure: deadline, &turn) ?? .failure(deadline)) : .failure(deadline)
        exit(record, seam.instance, kind, &staging, &turn)
        finishStep(&staging, &turn)
        return true
    }

    /// `handleLateResult`'s forward: a worker of a closed request returned.
    package mutating func flowLateResult(_ seam: FlowSeam) {
        if flows.retiring.remove(seam) == nil { flows.lateUnmatched += 1 }
    }

    /// `handleWaitEnded`'s forward. A flow's wait ends by its timeout or a withdraw here; the
    /// end's walk takes every flow wait, so `.ended` and `.answered` never come for one (§4.6).
    package mutating func flowWaitEnded(_ ended: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>) {
        guard let record = flows.records[ended.payload] else { return }
        switch why {
        case .ended, .answered:
            flows.waitEndedForAFlow += 1
            turn.reply(to: ended.caller, .failure(why.error ?? TurnError.closed))
        case .withdrawn, .timedOut:
            var staging = FlowStaging<Self>()
            var parked = record
            parked.waitKey = nil
            let timeout: FlowExitKind = .failure(FlowError.deadline(link: record.link))
            let kind: FlowExitKind = why == .withdrawn ? .cancelled
                : (flowRules.contains(.oneTerminalPerRequest) ? (seamExit(parked, ended.payload, failure: nil, &turn) ?? timeout) : timeout)
            exit(parked, ended.payload, kind, &staging, &turn)
            finishStep(&staging, &turn)
        }
    }

    /// Ends the core and walks the table (§4.6): every instance ends in this step.
    package mutating func flowEndAll(_ turn: inout Turn<Self>) {
        turn.endAll()
        var staging = FlowStaging<Self>()
        staging.isEndStep = true
        staging.takeAllWaits = true
        for id in flows.records.keys.sorted() {
            guard let record = flows.records[id] else { continue }
            if record.inputTurn != nil {
                // Rev 0.3.3: the walk answers a dropped `.inputTurn` input's caller.
                exit(record, id, .framework(FlowError.landClosed), &staging, &turn)
            } else {
                exit(record, id, .drain, &staging, &turn)
            }
        }
        finishStep(&staging, &turn)
    }

    /// `flowEndAll` from a mail's step (a land failure that ends the core).
    package mutating func flowEndAll(_ mail: inout MailTurn<Self>) { flowEndAll(&mail.turn) }

    /// The fence at a cross-core act (D20): read between steps.
    package func flowSeamIsCurrent(_ seam: FlowSeam) -> Bool {
        guard let record = flows.records[seam.instance], record.generation == seam.generation,
              let request = record.inFlight, flows.inFlight[request] == seam else { return false }
        if flowRules.contains(.scopeAtAct), let scope = record.scope {
            return flows.latest[scope] == seam.instance
        }
        return true
    }
}

// MARK: - Part 1: links, seams and exits (user code runs here)

extension FlowHost {
    func order(of definition: FlowDefinition<Self>) -> FlowResultOrder {
        flowRules.contains(.resultOrderPerKind) ? definition.resultOrder : .cancelFirst
    }

    /// The caller's cancel, read at the seam that acts on it.
    func callerCancelled(_ record: FlowRecord<Self>, _ turn: inout Turn<Self>) -> Bool {
        guard let caller = record.caller else { return false }
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        if let commit = definition.commitLink, record.link > commit { return false }
        if flowCallerFlag(caller, turn.behavior) { return true }
        return flowRules.contains(.liveCallerCancel) ? !turn.callerWaits(caller) : record.releasedCancelled
    }

    /// The seam checks in one order (§4.2): drain, superseded, then the cancel and a failed
    /// result in the definition's order. Nil: the seam passes.
    func seamExit(_ record: FlowRecord<Self>, _ id: FlowInstanceID, failure: (any Error)?,
                  order: FlowResultOrder = .cancelFirst, _ turn: inout Turn<Self>) -> FlowExitKind? {
        if flowIsDraining() { return .drain }
        if let scope = record.scope, flows.latest[scope] != id { return .superseded }
        switch order {
        case .cancelFirst:
            if callerCancelled(record, &turn) { return .cancelled }
            if let failure { return .failure(failure) }
        case .failureFirst:
            if let failure { return .failure(failure) }
            if callerCancelled(record, &turn) { return .cancelled }
        }
        return nil
    }

    /// The one dispatcher for both validated link forms (should 1): `validate` then `apply`, back
    /// to back. It takes no `Turn`, so nothing can be filed, armed or queued between the two.
    /// False: refused, and the instance has exited.
    mutating func decide(
        _ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ input: FlowValue,
        _ validate: (Self, FlowValue) -> FlowVerdict<FlowValue>,
        _ apply: (inout Self, FlowValue, FlowValue) -> FlowValue,
        supersedes: ((FlowValue) -> FlowScope)?, takesHold: String?,
        _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>
    ) -> Bool {
        if let supersedes, record.scope == nil {
            let scope = supersedes(input)
            record.scope = scope
            staging.claims.append((scope, id))
        }
        switch validate(self, input) {
        case .accept(let plan):
            record.value = apply(&self, input, plan)
            if let takesHold { staging.provisionalHolds.append((id, takesHold)) }
            return true
        case .refuse(let error):
            exit(record, id, .failure(error), &staging, &turn)
            return false
        }
    }

    /// Runs the instance's links from `record.link` until it parks or ends.
    mutating func advance(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID,
                          _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        while record.link < definition.links.count {
            switch definition.links[record.link] {
            case .apply(_, let apply):
                record.value = apply(&self, record.value)
                record.link += 1
            case .validate(_, let supersedes, let takesHold, let validate, let apply):
                guard decide(&record, id, record.value, validate, apply, supersedes: supersedes, takesHold: takesHold, &staging, &turn) else { return }
                record.link += 1
            case .gate(_, let maxRuns, let body):
                record.runs += 1
                if record.runs > maxRuns {
                    exit(record, id, .failure(FlowError.gateBound(link: record.link)), &staging, &turn)
                    return
                }
                switch body(self, record.value, record.waited) {
                case .open(let value):
                    record.value = value
                    record.runs = 0
                    record.waited = false
                    record.link += 1
                case .wait(let key, let timeout):
                    guard let caller = record.caller else {
                        preconditionFailure("#954 probe: a gate's wait in a flow with no caller")
                    }
                    record.waitKey = key
                    record.waited = true
                    if flowRules.contains(.stageUntilCommit) {
                        staging.waits.append((id, caller, key, timeout))
                    } else {
                        fileWait(&record, id, caller, key, timeout, &turn)
                    }
                    staging.writes[id] = record
                    return
                }
            case .prepare(_, let deadline, _, let prepare, _, _):
                let request = prepare(self, record.value)
                if flowRules.contains(.stageUntilCommit) {
                    staging.requests.append((id, record.link, request, deadline))
                } else {
                    fileRequest(&record, id, record.link, request, deadline, &turn)
                }
                staging.writes[id] = record
                return
            }
        }
        exit(record, id, .done, &staging, &turn)
    }

    /// An instance ends: its exit's answer, its holds, its fence and its key (§4.6).
    mutating func exit(_ record: FlowRecord<Self>, _ id: FlowInstanceID, _ kind: FlowExitKind,
                       _ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        if staging.removed.contains(where: { $0.0 == id }) {
            flows.endedTwice += 1
            return
        }
        let definition = Self.flowDefinitions(turn.behavior)[record.definition]
        let answer: FlowExit<FlowValue>
        if let failure = flows.landFailure {
            answer = .failed(FlowError.landFailed(failure))
        } else {
            switch kind {
            case .drain: answer = definition.onDrain(self, record.link)
            case .superseded: answer = definition.onSuperseded(self, record.link)
            case .cancelled: answer = definition.onCancelled(self, record.link)
            case .failure(let error): answer = definition.onFailure(self, record.link, error)
            case .done: answer = .done(record.value)
            case .framework(let error): answer = .failed(error)
            }
        }
        flows.exitLog.append("\(id) \(flows.landFailure == nil ? kind.label : "framework(landFailed)")")
        if let caller = record.caller {
            switch answer {
            case .done(let value): staging.replies.append((caller, .success(Self.flowReply(value))))
            case .refused(let error), .failed(let error): staging.replies.append((caller, .failure(error)))
            }
        }
        staging.writes.removeValue(forKey: id)
        staging.removed.append((id, record))
    }
}

// MARK: - Parts 2 and 3: the final check, then the commit or the settlement

extension FlowHost {
    mutating func finishStep(_ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        if let failure = flowFinalCheck(turn.behavior) {
            settle(&staging, failure, &turn)
        } else {
            commit(&staging, &turn)
        }
    }

    mutating func fileRequest(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ link: Int,
                              _ request: FlowRequest, _ deadline: Duration?, _ turn: inout Turn<Self>) {
        guard let generation = record.generation else { return }
        flows.nextFiling += 1
        let seam = FlowSeam(instance: id, generation: generation, link: link, filing: flows.nextFiling)
        guard let filed = turn.request(Self.flowEffect(seam, request), for: Self.flowKey(id), deadline: deadline) else { return }
        record.inFlight = filed
        flows.inFlight[filed] = seam
    }

    mutating func fileWait(_ record: inout FlowRecord<Self>, _ id: FlowInstanceID, _ caller: InputID,
                           _ key: BarrierKey, _ timeout: Duration?, _ turn: inout Turn<Self>) {
        switch turn.wait(caller, on: key, holding: id, timeout: timeout) {
        case .waiting:
            break
        case .refused, .expired:
            // Mapped in the resume's step (§4.5's table): the exit is user code.
            record.waitKey = nil
            record.waitRefused = true
            record.resumeQueued = true
            turn.queue(Self.flowResumeInput(id), behind: Self.flowKey(id))
        }
    }

    /// Part 3: framework code only.
    mutating func commit(_ staging: inout FlowStaging<Self>, _ turn: inout Turn<Self>) {
        flows.commits += 1
        for id in staging.begun where flowRules.contains(.stageUntilCommit) {
            turn.start(Self.flowKey(id))
        }
        for (id, var record) in staging.writes {
            if record.generation == nil { record.generation = turn.generation(of: Self.flowKey(id)) }
            staging.writes[id] = record
        }
        for (scope, id) in staging.claims { flows.latest[scope] = id }
        for (id, hold) in staging.provisionalHolds where staging.writes[id] != nil {
            staging.writes[id]?.holds.append(hold)
        }
        for (request, _) in staging.consumedRequests { flows.inFlight.removeValue(forKey: request) }
        for (sequence, _) in staging.consumedInputTurns { flows.inputTurns.removeValue(forKey: sequence) }
        // The walk takes every flow wait; a wake takes its key's (and parks the others again).
        if staging.takeAllWaits {
            _ = turn.release(where: { _ in true })
        } else if !staging.takeWaitKeys.isEmpty {
            let keys = staging.takeWaitKeys
            _ = turn.release(where: { keys.contains($0) })
        }
        for (id, record) in staging.removed {
            // Holds: the record's, and the ones this step's applies took for it.
            for hold in record.holds + staging.provisionalHolds.filter({ $0.0 == id }).map(\.1) {
                flowReleaseHold(hold, of: id)
                flows.holdsReleased.append("\(id) \(hold)")
            }
            if let scope = record.scope, flows.latest[scope] == id { flows.latest.removeValue(forKey: scope) }
            // MF-2: the walk is the request's terminal transition. Rev 0.3.3 left the request
            // in flight for its `.keyEnded` abandonment to move.
            if let request = record.inFlight, flowRules.contains(.oneTerminalPerRequest) || !staging.isEndStep,
               let seam = flows.inFlight.removeValue(forKey: request) {
                flows.retiring.insert(seam)
            }
            if let sequence = record.inputTurn { flows.inputTurns.removeValue(forKey: sequence) }
            flows.records.removeValue(forKey: id)
            turn.end(Self.flowKey(id))
        }
        for (id, record) in staging.writes { flows.records[id] = record }
        for (id, link, request, deadline) in staging.requests {
            guard var record = flows.records[id] else { continue }
            fileRequest(&record, id, link, request, deadline, &turn)
            flows.records[id] = record
        }
        for (id, caller, key, timeout) in staging.waits {
            guard var record = flows.records[id] else { continue }
            fileWait(&record, id, caller, key, timeout, &turn)
            flows.records[id] = record
        }
        for id in staging.rewaits {
            guard var record = flows.records[id], let caller = record.caller, let key = record.waitKey else { continue }
            fileWait(&record, id, caller, key, nil, &turn)
            flows.records[id] = record
        }
        for (sequence, id) in staging.inputTurns {
            flows.inputTurns[sequence] = id
            flows.records[id]?.inputTurn = sequence
            flowAppendInputTurn(sequence)
        }
        for id in staging.resumes { turn.queue(Self.flowResumeInput(id), behind: Self.flowKey(id)) }
        for (caller, answer) in staging.replies { turn.reply(to: caller, answer) }
    }

    /// A failed final check (§4.8): nothing commits, and no exit body runs from here on.
    mutating func settle(_ staging: inout FlowStaging<Self>, _ failure: String, _ turn: inout Turn<Self>) {
        flows.settlements += 1
        flows.landFailure = failure
        // The provisional holds reached no record: released here.
        for (id, hold) in staging.provisionalHolds {
            flowReleaseHold(hold, of: id)
            flows.holdsReleased.append("\(id) \(hold)")
        }
        guard flowRules.contains(.settleOnFailedCheck) else { return }
        // MF-3: the events this step consumed won't come again, so each instance waits for the
        // land's end, with no request, input turn or resume left on record.
        for (request, id) in staging.consumedRequests {
            flows.inFlight.removeValue(forKey: request)
            flows.records[id]?.inFlight = nil
            flows.records[id]?.awaitingEnd = true
        }
        for (sequence, id) in staging.consumedInputTurns {
            flows.inputTurns.removeValue(forKey: sequence)
            flows.records[id]?.inputTurn = nil
            flows.records[id]?.awaitingEnd = true
        }
        for id in staging.consumedResumes { flows.records[id]?.awaitingEnd = true }
        // An instance begun in this step has no record to wait in: it ends here, with the
        // framework's answer, and a key it started in part 1 (rule off) ends with it.
        for id in staging.begun where flows.records[id] == nil {
            let caller = staging.writes[id]?.caller ?? staging.removed.first(where: { $0.0 == id })?.1.caller
            if let caller { turn.reply(to: caller, .failure(FlowError.landFailed(failure))) }
            flows.exitLog.append("\(id) framework(landFailed)")
            turn.end(Self.flowKey(id))
        }
        guard staging.isEndStep else { return }
        // The end step itself: every instance ends with the framework's answer, its waits are
        // taken, so the driver ends none of them `.ended`.
        _ = turn.release(where: { _ in true })
        for id in flows.records.keys.sorted() {
            guard let record = flows.records.removeValue(forKey: id) else { continue }
            flows.exitLog.append("\(id) framework(landFailed)")
            if let caller = record.caller { turn.reply(to: caller, .failure(FlowError.landFailed(failure))) }
            for hold in record.holds {
                flowReleaseHold(hold, of: id)
                flows.holdsReleased.append("\(id) \(hold)")
            }
            if let scope = record.scope, flows.latest[scope] == id { flows.latest.removeValue(forKey: scope) }
            if let request = record.inFlight, let seam = flows.inFlight.removeValue(forKey: request) {
                flows.retiring.insert(seam)
            }
            if let sequence = record.inputTurn { flows.inputTurns.removeValue(forKey: sequence) }
        }
    }
}

// The table and its record are plain data when the carried value is; written by hand in this
// module (the probe), with no field checks.
extension FlowTable: PlainData { package static func _plainDataCheck() {} }

extension TurnActor where M: FlowHost {
    /// A worker's act on this actor for `seam` (D20): the body runs only while the seam is current.
    package func flowAct(_ seam: FlowSeam, _ body: () -> Void) -> Bool {
        guard core.read({ $0.flowSeamIsCurrent(seam) }) else { return false }
        body()
        return true
    }
}
