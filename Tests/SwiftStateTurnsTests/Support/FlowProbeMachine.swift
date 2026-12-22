import Foundation
import SwiftStateTree
@testable import SwiftStateTurns

/// A flow's request in the probe, as its ask (5d-pre item 4): `probeRun` waits at `gate`, then
/// returns `value`, or fails with `ProbeFailure` when `fails`. `acts`: before returning it acts
/// through its `FlowWorker` (D20).
@PlainData
struct ProbeRequest: FlowValue {
    var gate: String
    var value: Int
    var fails: Bool = false
    var acts: Bool = false
    /// With `acts`: the act waits behind a test's hold first ("act hold" opens, "act release"
    /// lets it go). Debug builds only; a release build's act has no hold.
    var holdsAct: Bool = false
    /// The worker returns no input (#1207): `.always` at once after its gate, `.afterARefusedAct`
    /// when its act was refused (with `acts`), breaking the worker's contract either way.
    var returnsNil: ProbeNilResult = .never
    /// The host answers with `value`, an `Int`, in place of the link's `run`: a result of
    /// another type than the link resolves, which only a host's input can carry (the engine's
    /// `FlowError.mismatch` guard).
    var hostAnswers: Bool = false
    /// With `acts`: a second act after the return hold (#1266: a later stale act after a write).
    var actsTwice: Bool = false
    /// The host's `perform` drops `flowRun`'s result and returns no input (#1266, #1207's path).
    var hostDropsResult: Bool = false
    /// The worker throws a `FlowError.generationEnded` of its own (another flow's), with no
    /// refused act (#1266: an ordinary failure).
    var rethrowsGenerationEnded: Bool = false
    /// The host's `perform` waits at "before <gate>" (opening "perform <gate>") before it calls
    /// `flowRun`: the window between the launch and the run (#1321's R1, F1's take window).
    var holdsBeforeRun: Bool = false
}


/// When a probe worker returns no input instead of its result (#1207).
@PlainData
enum ProbeNilResult: Sendable {
    /// `afterAct`: after its act, accepted or refused (#1213).
    case never, always, afterARefusedAct, afterAct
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

@TurnKey
enum ProbeKey: Hashable, Sendable {
    case flow(FlowInstanceID)
    case land
}

struct ProbeBehavior: Sendable {
    let definitions: [FlowDefinition<FlowProbeMachine>]
    let board: ProbeBoard
    /// What `probeRun` uses (5d-pre item 4): its worker reaches these through the behavior.
    var fixture = Fixture()
    var returnHolds = HoldPoints<ProbeReturnPoint>()
    var acts = ProbeActLog()
}

enum ProbeMail: Sendable {
    case drain
    case end
    /// A land failure posted from outside the core (#1335 F5-0), noted on the board.
    case fail(String)
}

/// A core-level host for #954's engine: begins flows, releases barrier keys, drains (dropping
/// the land inputs appended for `.inputTurn` links), ticks (taking them) and ends.
@PlainData
@TurnMachine
struct FlowProbeMachine: FlowHost {
    enum Input: Sendable {
        /// A normal call: begins `definition` with `value`, the call's caller as its caller.
        case begin(definition: Int, value: Int)
        /// `begin` that parks behind `.land` while it is held (#1266: stamped at its admission).
        case beginHeld(definition: Int, value: Int)
        /// Holds `.land` with a `.block(gate)` request until the gate opens.
        case holdLand(String)
        /// Begins `definition` with `value`, then again with `value + 1` and no caller, in one step
        /// (#1266: only the first begin takes the input's stamp).
        case beginTwice(definition: Int, value: Int)
        /// Begins `definition` with a value of any type (#1266: a wrong call type gets no stamp).
        case beginAny(definition: Int, value: String)
        /// A begin as a control input: it still steps after `.end` (the core takes control inputs
        /// after `endAll`), so a test can begin a flow on an ended core.
        case beginControl(definition: Int, value: Int)
        /// A begin of definition 0 whose caller is marked cancelled first (#1181).
        case beginCancelled(Int)
        /// #1679: emits `output` for `.land`, then begins `definition` with `value` for the call's
        /// caller, in one step.
        case emitThenBegin(output: Int, definition: Int, value: Int)
        /// A flow with no caller (a trigger): nobody is answered.
        case trigger(definition: Int, value: Int)
        /// #1736: a conversation's request: a flow with no caller that owes the reply for `token`.
        case converse(definition: Int, value: Int, token: UInt64)
        /// Arms a timer on the land key whose input is a trigger of definition 0 with 7, due at
        /// 1 s: a trigger begun from a timer's step, which no host intake check sees (#1208).
        case armTrigger
        /// A typed flow's begin through its start (`FlowSet.add`): a caller's, and a trigger's.
        case call(FlowStart<FlowProbeMachine, FlowCaller, Int>, value: Int)
        case fire(FlowStart<FlowProbeMachine, FlowTrigger, Int>, value: Int)
        /// #1736: a typed trigger's begin for a conversation's request, owing the reply for `token`.
        case fireReply(FlowStart<FlowProbeMachine, FlowTrigger, Int>, value: Int, token: UInt64)
        /// #1746: a caller's typed start begun for a conversation (the typed token begin).
        case converseCall(FlowStart<FlowProbeMachine, FlowCaller, Int>, value: Int, token: UInt64)
        case resume(FlowInstanceID)
        /// The instance's timer armed for the instant.
        case timer(FlowInstanceID, at: TurnInstant)
        case result(FlowSeam, Result<any FlowValue, any Error>)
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
        /// The host answers a caller itself, around the engine: a parked caller's wait then ends
        /// `.answered`, which the engine counts (`waitEndedForAFlow`).
        case answer(InputID, Int)
        /// Moves the engine's seam witness out of the model to the board, in a step of its own
        /// (a debug build's witness; a release build's step does nothing).
        case takeSeams
        /// A test's own step (#1213): the host files, ends or posts what the body says.
        case hostStep(@Sendable (inout FlowProbeMachine, inout Turn<FlowProbeMachine>) -> Void)
    }

    enum Effect: Sendable {
        case flow(FlowSeam, FlowCall)
        case block(String)
        /// A host's own request, not a flow's: its worker waits at the gate, then returns nil.
        case hostNil(String)
    }

    typealias Output = Int
    typealias Key = ProbeKey
    typealias Reply = Int
    typealias BarrierKey = String
    typealias BarrierPayload = FlowWait<Never>
    typealias Behavior = ProbeBehavior
    typealias Mail = ProbeMail
    typealias FlowAccess = ProbeAccess
    /// #1637, #546 B3-1c 0a: a step round's owed commands, recorded by the probe actor's
    /// `runOwed` (`FlowProbeActor.owedHandOffs`).
    typealias Owed = String

    var flows: FlowTable<FlowProbeMachine>
    var draining: Bool = false
    var pendingLand: [UInt64] = []
    /// The reservation a link's apply takes (`acquires: "reservation"`); every release lowers it.
    var reservations: Int = 0
    /// The host's generation a fenced flow reads (#1266).
    var epoch: UInt64 = 0
    /// What the commit links wrote (a join's insert).
    var committed: [Int] = []
    var log: [String] = []
    /// Whether each hold release ran in a step's part 3 (`FlowTripwire.isCommitting`, #1239).
    var releasesInPartThree: [Bool] = []
    /// The begin value each release forward received (#1266), as text.
    var releaseCalls: [String] = []
    /// Each abandonment the host stepped, and whether the flow engine took it ("flow") or left it
    /// to the host ("host").
    var abandonments: [String] = []

    init(rules: FlowRules, mutations: FlowMutations) { flows = FlowTable(rules: rules, mutations: mutations) }

    func inputPolicy(for input: Input) -> InputPolicy<ProbeKey> {
        switch input {
        case .begin, .call, .emitThenBegin: return .normal(waitsFor: nil, belongsTo: nil)
        case .beginHeld: return .normal(waitsFor: .land, belongsTo: nil)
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
        case .beginHeld(let definition, let value):
            flowBegin(definition, caller: turn.input, value: value, &turn)
            turn.behavior.board.event("begun held")
        case let .emitThenBegin(output, definition, value):
            turn.emit(output, for: .land)
            flowBegin(definition, caller: turn.input, value: value, &turn)
        case .beginTwice(let definition, let value):
            flowBegin(definition, caller: turn.input, value: value, &turn)
            flowBegin(definition, caller: nil, value: value + 1, &turn)
        case .beginAny(let definition, let value):
            flowBegin(definition, caller: turn.input, value: value, &turn)
        case .holdLand(let gate):
            turn.start(.land)
            turn.request(.block(gate), for: .land, holding: .untilRequestCloses(.land, deadline: .seconds(1000)))
        case .beginCancelled(let value):
            guard let caller = turn.input else { return }
            turn.behavior.board.cancel(caller)
            flowBegin(0, caller: caller, value: value, &turn)
        case .trigger(let definition, let value):
            flowBegin(definition, caller: nil, value: value, &turn)
            turn.behavior.board.event("triggered")
        case .converse(let definition, let value, let token):
            flowBegin(definition, replyToken: token, value: value, &turn)
            turn.behavior.board.event("conversed")
        case .armTrigger:
            turn.start(.land)
            turn.timer(at: TurnInstant(nanoseconds: 1_000_000_000), for: .land, .trigger(definition: 0, value: 7))
        case .call(let start, let value):
            if let caller = turn.input { flowBegin(start, caller: caller, value: value, &turn) }
            turn.behavior.board.event("begun")
        case .fire(let start, let value):
            flowBegin(start, value: value, &turn)
        case .fireReply(let start, let value, let token):
            flowBegin(start, replyToken: token, value: value, &turn)
        case .converseCall(let start, let value, let token):
            flowBegin(start, replyToken: token, value: value, &turn)
        case .resume(let id):
            #if DEBUG
            // A raw cancellation sets the flag synchronously; only its actor hop clears it.
            if let caller = flows.records[id]?.caller, turn.callerCancelFlag(caller) {
                turn.behavior.board.event("resume with cancel flag")
            }
            #endif
            HostCallMeter.$current.withValue(turn.behavior.board.meter) {
                flowRoute(input, &turn)
            }
            turn.behavior.board.event("resumed")
        case .timer:
            flowRoute(input, &turn)
            turn.behavior.board.event("timer")
        case .result:
            flowRoute(input, &turn)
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
        case .answer(let caller, let value):
            turn.reply(to: caller, .success(value))
        case .takeSeams:
            #if DEBUG
            let taken = flows.takeSeamWitness()
            turn.behavior.board.addSeams(taken.passages, dropped: taken.dropped)
            #endif
        case .hostStep(let body):
            body(&self, &turn)
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<FlowProbeMachine>) {
        // #1625: observe the admission decision before flowAbandoned itself
        // removes the retiring entry. A nil in the live branch also abandons.
        if why == .keyEnded && turn.core.workers[request] == nil {
            turn.behavior.board.event("detached")
        }
        if why == .noResult && flows.retiring[request] != nil && !turn.core.rt.flowRetiring.contains(request) {
            turn.behavior.board.event("late nil")
        }
        let flowOwned = HostCallMeter.$current.withValue(turn.behavior.board.meter) {
            flowAbandoned(request, why, &turn)
        }
        abandonments.append("\(request): \(why) \(flowOwned ? "flow" : "host")")
        turn.behavior.board.event("abandoned \(why)")
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<FlowProbeMachine>) {
        flowRouteLate(input)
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
        case .fail(let reason): turn.behavior.board.fail(reason)
        }
    }

    /// #1335 F5-0: a board that takes failure mail before the final check notes each `.fail`;
    /// a board that doesn't leaves the mailbox to `handleMail`.
    static func flowTakeBeforeFinalCheck(_ turn: inout Turn<FlowProbeMachine>) {
        guard turn.behavior.board.takesFailureMail else { return }
        for mail in turn.takeMail() {
            guard case .fail(let reason) = mail else { preconditionFailure("F5-0's row posts only .fail") }
            turn.behavior.board.fail(reason)
        }
    }

    /// #1736: an owed "reply <token> <what>" is a conversation's reply.
    static func conversationReplyToken(of command: String) -> UInt64? {
        let words = command.split(separator: " ")
        guard words.count >= 2, words[0] == "reply" else { return nil }
        return UInt64(words[1])
    }

    /// #1736: the terminal reply, "reply <token> <end>".
    static func conversationTerminalReply(token: UInt64, end: ConversationEnd) -> String { "reply \(token) \(end)" }

    /// #1746: a conversation's answer, its instance's own outcome: "reply <token> answered <value>",
    /// or "refused" / "failed" with the reason. #1767: the two flows of c13, "Join" and "Leave",
    /// put their name after the token, as a host with two answering flows would; the other rows'
    /// answers stay as they were.
    static func conversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> String {
        let named = flow == "Join" || flow == "Leave" ? " \(flow)" : ""
        switch answer {
        case .done(let value): return "reply \(token)\(named) answered \(value)"
        case .refused(let error): return "reply \(token)\(named) refused \(error)"
        case .failed(let error): return "reply \(token)\(named) failed \(error)"
        }
    }

    /// #1266: the begin inputs name their definition, so the core stamps them at admission.
    func flowBeginTarget(for input: Input) -> (definition: Int, value: any FlowValue)? {
        switch input {
        case .begin(let definition, let value), .beginHeld(let definition, let value), .emitThenBegin(_, let definition, let value),
             .beginControl(let definition, let value), .trigger(let definition, let value),
             .beginTwice(let definition, let value):
            (definition, value)
        case .beginAny(let definition, let value): (definition, value)
        case .beginCancelled(let value): (0, value)
        case .call(let start, let value): (start.index, value)
        case .fire(let start, let value): (start.index, value)
        default: nil
        }
    }

    static func flowDefinitions(_ behavior: ProbeBehavior) -> [FlowDefinition<FlowProbeMachine>] {
        HostCallMeter.current?.update { $0.definitions += 1 }
        return behavior.definitions
    }
    static func flowKey(_ instance: FlowInstanceID) -> ProbeKey { .flow(instance) }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at: at) }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect { .flow(seam, call) }
    static func flowEvent(of input: Input) -> FlowEvent? {
        switch input {
        case let .resume(id): .resume(id)
        case let .timer(id, at): .timer(id, at: at)
        case let .result(seam, result): .result(seam, result)
        default: nil
        }
    }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: Behavior) -> Bool {
        HostCallMeter.current?.update { $0.drains += 1 }
        return draining
    }
    func flowCallerFlag(_ caller: InputID, _ behavior: ProbeBehavior) -> Bool {
        HostCallMeter.current?.update { $0.flags += 1 }
        return behavior.board.isCancelled(caller)
    }
    func flowFinalCheck(_ behavior: ProbeBehavior) -> String? { behavior.board.landFailure }
    mutating func flowReleaseAcquired(_ hold: String, of instance: FlowInstanceID, call: any FlowValue) {
        reservations -= 1
        releaseCalls.append("\(instance) \(call)")
        log.append("release \(hold) \(instance)")
        releasesInPartThree.append(FlowTripwire.isCommitting)
    }
    mutating func flowAppendInputTurn(_ sequence: UInt64) { pendingLand.append(sequence) }
    mutating func flowTakePendingInputTurns() -> [UInt64] {
        defer { pendingLand = [] }
        return pendingLand
    }
}

/// #1736: the probe replies in conversations (`.converse`, `.fireReply`).
extension FlowProbeMachine: ConversationReplier {}
