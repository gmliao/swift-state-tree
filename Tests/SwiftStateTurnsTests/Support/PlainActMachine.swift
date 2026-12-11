import SwiftStateTurns

// #1227 round 2 (MF1): a flow host whose workers use only the plain act, so its access is the
// default, `Never`, and its actor writes no `withAccess`. The machine alone is in this file (its
// steps start no work and share nothing); its behavior, actor and cases are in
// FlowPlainActHostTests.swift.

@PlainData
@TurnMachine
struct PlainActMachine: FlowHost {
    enum Input: Sendable {
        /// A normal call: begins `definition` with `value`, the call's caller as its caller.
        case begin(definition: Int, value: Int)
        case result(FlowSeam, Result<any FlowValue, any Error>)
        case resume(FlowInstanceID)
        case noop
    }

    enum Effect: Sendable {
        case flow(FlowSeam, FlowCall)
    }

    typealias Output = Int
    typealias Key = FlowInstanceID
    typealias Reply = Int
    typealias BarrierKey = String
    typealias BarrierPayload = FlowWait<Never>
    typealias Behavior = PlainActBehavior

    var flows: FlowTable<PlainActMachine> = FlowTable()
    var committed: [Int] = []

    func inputPolicy(for input: Input) -> InputPolicy<FlowInstanceID> {
        switch input {
        case .begin: .normal(waitsFor: nil, belongsTo: nil)
        default: .control
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<PlainActMachine>) {
        switch input {
        case .begin(let definition, let value): flowBegin(definition, caller: turn.input, value: value, &turn)
        case .result, .resume: flowRoute(input, &turn)
        case .noop: break
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<PlainActMachine>) {
        _ = flowAbandoned(request, why, &turn)
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<PlainActMachine>) {
        flowRouteLate(input)
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<PlainActMachine>, _ why: WaitEnd, _ turn: inout Turn<PlainActMachine>) {
        _ = flowWaitEnded(ended, why, &turn)
    }

    static func flowDefinitions(_ behavior: PlainActBehavior) -> [FlowDefinition<PlainActMachine>] { behavior.definitions }
    static func flowKey(_ instance: FlowInstanceID) -> FlowInstanceID { instance }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .noop }
    static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect { .flow(seam, call) }
    static func flowEvent(of input: Input) -> FlowEvent? {
        switch input {
        case let .result(seam, result): .result(seam, result)
        case let .resume(id): .resume(id)
        default: nil
        }
    }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: Behavior) -> Bool { false }
    func flowFinalCheck(_: PlainActBehavior) -> String? { nil }
    func flowCallerFlag(_: InputID, _: PlainActBehavior) -> Bool { false }
    mutating func flowReleaseAcquired(_: String, of _: FlowInstanceID, call _: any FlowValue) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}
