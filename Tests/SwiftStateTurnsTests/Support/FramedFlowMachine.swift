// `@testable`: the typed flow's start is rebuilt at its index in the host's list.
@testable import SwiftStateTurns

/// The framed host's frame (plan §7.5): what its links write besides the model.
@PlainData
struct FramedFrame: Sendable, Equatable {
    var log: [String] = []
}

/// A request of the framed host's `.prepare` link: its seam and its ask.
struct FramedCall: Sendable {
    let seam: FlowSeam
    let ask: Int
}

/// A flow host with a frame (#954 plan §7.5): its links' closures get the frame, `borrowing`
/// before the decision and `inout` in `apply`. The host keeps the frame out of the engine's
/// reach (`hostFrame`, copied out around each entry, as the keeper moves its side), and after a
/// settled entry it truncates the frame's log to the mark it took before the entry.
@PlainData
@TurnMachine
struct FramedFlowMachine: FlowHost {
    enum Input: Sendable {
        /// Begins flow 0 (a validate link), flow 1 (a prepare link), flow 2 (a resolve link then
        /// a commit link), flow 3 (flow 2 replying through the host) or flow 4 (flow 3 with a
        /// link after its commit point) with `value`. Flow 5 is a `.prepare` commit link replying
        /// through the host (its handoff comes from the result's entry); flow 6 is a request then
        /// a commit, replying through the host, whose `onFailure` maps a failure to `.done(0)`.
        case begin(Int, value: Int)
        /// Begins the typed flow (`FramedBehavior.typedStart`) through the typed `flowBegin`.
        case beginTyped(value: Int)
        /// #1746 §6.2: begins `definition` for a conversation's request (no caller, `token`).
        case converse(Int, value: Int, token: UInt64)
        /// Begins flow 7, the host's teardown (a request, then a commit link), through
        /// `flowBeginTeardown` (F5-core).
        case beginTeardown(value: Int)
        case result(FlowSeam, Int)
        /// The request's worker failed (a negative ask).
        case resultFailed(FlowSeam)
        /// The final check fails from now on: the next step settles.
        case failChecks
        case end
    }

    typealias Behavior = FramedBehavior
    typealias Key = ProbeKey
    typealias Effect = FramedCall
    typealias Output = Never
    typealias Reply = Int
    typealias BarrierKey = Never
    typealias BarrierPayload = FlowWait<Never>
    typealias Frame = FramedFrame
    /// #1746 §6.2: the engine's owed replies to conversations, "reply <token> …".
    typealias Owed = String

    var flows: FlowTable<FramedFlowMachine> = FlowTable()
    var hostFrame: FramedFrame = FramedFrame()
    var checksFail: Bool = false
    /// The entries whose step settled, as the host read them (`flows.stepSettled`).
    var settledEntries: [String] = []
    /// The replies the engine handed to the host (`repliesThroughHost`), in order, as the host
    /// answered them: a value, or -1 for a refusal.
    var handedOff: [Int] = []
    /// Handoffs whose caller the engine had already answered in the same step: an answer the
    /// caller would get twice (Review r1 on #1260). Zero on a correct engine.
    var doubleAnswers: Int = 0
    /// #1746 §6.2: the conversations the host answered from a handoff: "<token> <value>", or
    /// "<token> refused <reason>" / "<token> failed <reason>".
    var conversed: [String] = []

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .begin(let definition, let value):
            var result = FlowEntryResult()
            inFrame("begin") { m, frame in result = m.flowBegin(definition, caller: turn.input, value: value, &frame, &turn) }
            answer(result, &turn)
        case .beginTyped(let value):
            guard let caller = turn.input else { return }
            var result = FlowEntryResult()
            let start = turn.behavior.typedStart
            inFrame("begin") { m, frame in result = m.flowBegin(start, caller: caller, value: value, &frame, &turn) }
            answer(result, &turn)
        case let .converse(definition, value, token):
            var result = FlowEntryResult()
            inFrame("converse") { m, frame in result = m.flowBegin(definition, replyToken: token, value: value, &frame, &turn) }
            answer(result, &turn)
        case .beginTeardown(let value):
            inFrame("teardown") { m, frame in _ = m.flowBeginTeardown(7, value: value, &frame, &turn) }
        case .result, .resultFailed:
            var result = FlowEntryResult()
            inFrame("result") { m, frame in result = m.flowRoute(input, &frame, &turn) ?? FlowEntryResult() }
            answer(result, &turn)
        case .failChecks:
            checksFail = true
        case .end:
            flowEndAll(&turn)
        }
    }

    /// The host's drain (plan §7.5): it answers each handoff in the entry's own step, once.
    mutating func answer(_ result: FlowEntryResult, _ turn: inout Turn<Self>) {
        for handoff in result.handoffs {
            if case .conversation(let token) = handoff.target {
                // #1746 §6.2: the host owes a conversation's answer from its handoff.
                switch handoff.reply {
                case .done(let value): conversed.append("\(token) \(value as! Int)")
                case .refused(let error): conversed.append("\(token) refused \(error)")
                case .failed(let error): conversed.append("\(token) failed \(error)")
                }
                continue
            }
            if turn.core.rt.replies.contains(where: { $0.0 == handoff.caller }) { doubleAnswers += 1 }
            switch handoff.reply {
            case .done(let value):
                handedOff.append(value as! Int)
                turn.reply(to: handoff.caller, .success(value as! Int))
            case .refused(let error), .failed(let error):
                handedOff.append(-1)
                turn.reply(to: handoff.caller, .failure(error))
            }
        }
    }

    /// Runs one engine entry in the host's frame: moved out of the model for the entry, and
    /// truncated to the entry's mark when the entry settled.
    mutating func inFrame(_ name: String, _ entry: (inout Self, inout FramedFrame) -> Void) {
        var frame = hostFrame
        hostFrame = FramedFrame()
        let mark = frame.log.count
        entry(&self, &frame)
        if flows.stepSettled {
            frame.log.removeSubrange(mark...)
            settledEntries.append(name)
        }
        hostFrame = frame
    }

    static func flowDefinitions(_ behavior: FramedBehavior) -> [FlowDefinition<Self>] { behavior.definitions }

    static func makeDefinitions() -> [FlowDefinition<Self>] {
        // The decision reads the frame (`borrowing`) and `apply` writes it (`inout`).
        let decide: FlowLink<Self> = .validate(
            "decide", supersedes: nil, acquires: nil,
            decision: FlowDecision(
                validate: { _, frame, _ in .accept(frame.log.count) },
                apply: { _, frame, value, plan in
                    frame.log.append("applied \(value as! Int) after \(plan as! Int)")
                    return value
                }
            )
        )
        // `prepare` reads the frame; the decision on the result writes it.
        let work: FlowLink<Self> = .prepare(
            "work", deadline: nil, runsIn: .completion,
            prepare: { _, frame, value in (value as! Int) * 100 + frame.log.count },
            run: { ask, _ in ask },
            decision: FlowDecision(
                validate: { _, _, value in .accept(value) },
                apply: { _, frame, value, _ in
                    frame.log.append("resolved \(value as! Int)")
                    return value
                }
            )
        )
        // Plan §7.5 rev 0.5.18: a resolve link writes before the commit link decides, in one entry.
        let resolve: FlowLink<Self> = .validate(
            "resolve", supersedes: nil, acquires: nil,
            decision: FlowDecision(
                validate: { _, _, value in .accept(value) },
                apply: { _, frame, value, _ in
                    frame.log.append("resolved \(value as! Int)")
                    return value
                }
            )
        )
        let commit: FlowLink<Self> = .validate(
            "commit", supersedes: nil, acquires: nil,
            decision: FlowDecision(
                validate: { _, _, value in (value as! Int) < 0 ? .refuse(ProbeRefusal.superseded) : .accept(value) },
                apply: { _, frame, value, _ in
                    frame.log.append("committed \(value as! Int)")
                    return value
                }
            )
        )
        func definition(_ links: [FlowLink<Self>], commitLink: Int = 0, repliesThroughHost: Bool = false,
                        failureIsDone: Bool = false, teardown: Bool = false) -> FlowDefinition<Self> {
            FlowDefinition(name: "framed", links: links, refusesDuringDrain: teardown ? false : nil,
                passesDrainSeams: teardown, isTeardown: teardown, commitLink: commitLink, repliesThroughHost: repliesThroughHost,
                onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
                onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
                onCancelled: { _, _ in .failed(CancellationError()) },
                onFailure: { _, _, error in failureIsDone ? .done(0) : .failed(error) })
        }
        return [
            definition([decide]),
            definition([work]),
            definition([resolve, commit], commitLink: 1),
            definition([resolve, commit], commitLink: 1, repliesThroughHost: true),
            definition([resolve, commit, decide], commitLink: 1, repliesThroughHost: true),
            definition([work], commitLink: 0, repliesThroughHost: true),
            definition([work, commit], commitLink: 1, repliesThroughHost: true, failureIsDone: true),
            // F5-core: the host's teardown.
            definition([work, commit], commitLink: 1, teardown: true),
            // #1746 (Review): flow 3 whose commit also owes token 4's reply: the handoff for
            // token 4 would answer it a second time.
            definition([resolve, .apply("commit owes", apply: { _, frame, value in
                frame.log.append("committed owing \(value as! Int)")
                return FlowApplied(value, owes: ["reply 4 done"])
            })], commitLink: 1, repliesThroughHost: true),
        ]
    }

    /// A typed flow replying through the host (`repliesThroughHost()` in the builder).
    static func typedHandoff() -> TypedFlow<Self, FlowCaller, Int> {
        flow("typed", call: Int.self)
            .apply("commit", yields: Int.self, commits: .cancelContract) { _, frame, value in
                frame.log.append("typed \(value)")
                return value
            }
            .onDrain { _, _ in .refused(ProbeRefusal.landShuttingDown) }
            .unsuperseded()
            .onCancelled { _, _ in .failed(CancellationError()) }
            .onFailure { _, _, error in .failed(error) }
            .repliesThroughHost()
            .end()
    }

    static func flowKey(_ instance: FlowInstanceID) -> Key { .flow(instance) }
    static func flowResumeInput(_: FlowInstanceID) -> Input { .end }
    static func flowTimerInput(_: FlowInstanceID, at _: TurnInstant) -> Input { .end }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> FramedCall { FramedCall(seam: seam, ask: call.ask as! Int) }
    /// Resume and timer map to `.end`, the host's own input; a result carries its value, or a
    /// failure as `.resultFailed`.
    static func flowEvent(of input: Input) -> FlowEvent? {
        switch input {
        case let .result(seam, value): .result(seam, .success(value))
        case let .resultFailed(seam): .result(seam, .failure(ProbeRefusal.superseded))
        default: nil
        }
    }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: Behavior) -> Bool { false }
    func flowCallerFlag(_: InputID, _: FramedBehavior) -> Bool { false }
    func flowFinalCheck(_: FramedBehavior) -> String? { checksFail ? "the framed host's check failed" : nil }
    mutating func flowReleaseAcquired(_: String, of _: FlowInstanceID, call _: any FlowValue) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}

struct FramedBehavior: Sendable {
    /// `makeDefinitions()`, then the typed flow, added through a `FlowSet` (`add` checks its
    /// build refusal) and started at its index here.
    let definitions: [FlowDefinition<FramedFlowMachine>]
    let typedStart: FlowStart<FramedFlowMachine, FlowCaller, Int>

    init() {
        var set = FlowSet<FramedFlowMachine>()
        let start = set.add(FramedFlowMachine.typedHandoff())
        let raw = FramedFlowMachine.makeDefinitions()
        definitions = raw + set.definitions
        typedStart = FlowStart(index: raw.count, name: start.name, owner: start.owner)
    }
}

/// #1746 §6.2: the framed host replies in conversations. Its definitions that reply through the
/// host hand a conversation's answer over; any reply the engine owes itself is recorded.
extension FramedFlowMachine: ConversationReplier {
    static func conversationReplyToken(of command: String) -> UInt64? {
        let parts = command.split(separator: " ")
        return parts.count >= 2 && parts[0] == "reply" ? UInt64(parts[1]) : nil
    }
    static func conversationTerminalReply(token: UInt64, end: ConversationEnd) -> String { "reply \(token) \(end)" }
    static func conversationAnswer(token: UInt64, flow _: String, _ answer: FlowExit<any FlowValue>) -> String {
        switch answer {
        case .done(let value): "reply \(token) answered \(value)"
        case .refused(let error), .failed(let error): "reply \(token) refused \(error)"
        }
    }
}
