import SwiftStateTurns

/// What the no-barrier host reads from outside: a way to cancel the call that is stepping.
struct NoBarrierBehavior: Sendable {
    let cancelTheCall: @Sendable () -> Void
}

/// A flow host with no barrier key (`BarrierKey == Never`): its core has no barriers, and its
/// begin and acts still read a cancel before the cancel's hop (#1205).
@PlainData
@TurnMachine
struct NoBarrierFlowMachine: FlowHost {
    enum Input: Sendable {
        case synchronousBegin
        case asynchronousBegin
        case result(FlowSeam)
        case end
    }

    typealias Behavior = NoBarrierBehavior
    typealias Key = ProbeKey
    typealias Effect = FlowSeam
    typealias Output = Never
    typealias Reply = Int
    typealias BarrierKey = Never
    typealias BarrierPayload = FlowWait<Never>

    var flows: FlowTable<NoBarrierFlowMachine> = FlowTable()
    var effects: Int = 0

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .synchronousBegin:
            // The behavior cancels the call from inside this step, after its waiter is installed:
            // the cancel's hop can't enter the actor while the step runs.
            turn.behavior.cancelTheCall()
            flowBegin(0, caller: turn.input, value: 7, &turn)
        case .asynchronousBegin:
            flowBegin(1, caller: turn.input, value: 7, &turn)
        case .result:
            flowRoute(input, &turn)
        case .end:
            flowEndAll(&turn)
        }
    }

    static func flowDefinitions(_: NoBarrierBehavior) -> [FlowDefinition<Self>] {
        let apply: FlowLink<Self> = .apply("write") { model, value in model.effects += 1; return value }
        let work: FlowLink<Self> = .prepare("work", deadline: nil, runsIn: .completion,
            prepare: { _, _ in 7 },
            run: { ask, _ in ask }, decision: FlowDecision(validate: { _, value in .accept(value) }, apply: { _, value, _ in value }))
        return [apply, work].map { link in
            FlowDefinition(name: "no barriers", links: [link], commitLink: 0,
                onDrain: { _, _ in .refused(ProbeRefusal.landShuttingDown) },
                onSuperseded: { _, _ in .refused(ProbeRefusal.superseded) },
                onCancelled: { _, _ in .failed(CancellationError()) },
                onFailure: { _, _, error in .failed(error) })
        }
    }

    static func flowKey(_ instance: FlowInstanceID) -> Key { .flow(instance) }
    static func flowResumeInput(_: FlowInstanceID) -> Input { .end }
    static func flowTimerInput(_: FlowInstanceID, at _: TurnInstant) -> Input { .end }
    static func flowEffect(_ seam: FlowSeam, _: FlowCall) -> FlowSeam { seam }
    static func flowEvent(of input: Input) -> FlowEvent? {
        if case let .result(seam) = input { .result(seam, .success(7)) } else { nil }
    }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: Behavior) -> Bool { false }
    func flowCallerFlag(_: InputID, _: NoBarrierBehavior) -> Bool { false }
    func flowFinalCheck(_: NoBarrierBehavior) -> String? { nil }
    mutating func flowReleaseAcquired(_: String, of _: FlowInstanceID, call _: any FlowValue) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}
