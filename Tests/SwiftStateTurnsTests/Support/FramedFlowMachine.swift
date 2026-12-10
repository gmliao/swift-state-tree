import SwiftStateTurns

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
        /// link after its commit point) with `value`.
        case begin(Int, value: Int)
        case result(FlowSeam, Int)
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

    var flows: FlowTable<FramedFlowMachine> = FlowTable()
    var hostFrame: FramedFrame = FramedFrame()
    var checksFail: Bool = false
    /// The entries whose step settled, as the host read them (`flows.stepSettled`).
    var settledEntries: [String] = []
    /// The replies the engine handed to the host (`repliesThroughHost`), in order, as the host
    /// answered them: a value, or -1 for a refusal.
    var handedOff: [Int] = []

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .begin(let definition, let value):
            var result = FlowEntryResult()
            inFrame("begin") { m, frame in result = m.flowBegin(definition, caller: turn.input, value: value, &frame, &turn) }
            // The host's drain (plan §7.5): it answers each handoff in the entry's own step.
            for handoff in result.handoffs {
                switch handoff.reply {
                case .done(let value):
                    handedOff.append(value as! Int)
                    turn.reply(to: handoff.caller, .success(value as! Int))
                case .refused(let error), .failed(let error):
                    handedOff.append(-1)
                    turn.reply(to: handoff.caller, .failure(error))
                }
            }
        case .result(let seam, let value):
            inFrame("result") { m, frame in m.flowResult(seam, .success(value), &frame, &turn) }
        case .failChecks:
            checksFail = true
        case .end:
            flowEndAll(&turn)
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
        func definition(_ links: [FlowLink<Self>], commitLink: Int = 0, repliesThroughHost: Bool = false) -> FlowDefinition<Self> {
            FlowDefinition(name: "framed", links: links, commitLink: commitLink, repliesThroughHost: repliesThroughHost,
                onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
                onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
                onCancelled: { _, _ in .failed(CancellationError()) },
                onFailure: { _, _, error in .failed(error) })
        }
        return [
            definition([decide]),
            definition([work]),
            definition([resolve, commit], commitLink: 1),
            definition([resolve, commit], commitLink: 1, repliesThroughHost: true),
            definition([resolve, commit, decide], commitLink: 1, repliesThroughHost: true),
        ]
    }

    static func flowKey(_ instance: FlowInstanceID) -> Key { .flow(instance) }
    static func flowResumeInput(_: FlowInstanceID) -> Input { .end }
    static func flowTimerInput(_: FlowInstanceID, at _: TurnInstant) -> Input { .end }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> FramedCall { FramedCall(seam: seam, ask: call.ask as! Int) }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: Behavior) -> Bool { false }
    func flowCallerFlag(_: InputID, _: FramedBehavior) -> Bool { false }
    func flowFinalCheck(_: FramedBehavior) -> String? { checksFail ? "the framed host's check failed" : nil }
    mutating func flowReleaseAcquired(_: String, of _: FlowInstanceID) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}

struct FramedBehavior: Sendable {
    let definitions = FramedFlowMachine.makeDefinitions()
}
