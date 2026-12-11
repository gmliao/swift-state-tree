// `@testable`: the cases' steps read the core's own state (`turn.core`) inside a step.
@testable import SwiftStateTurns

// #1157: a flow host that takes mail, for the order the driver alone makes: a mail's step runs
// between a wait's removal and its queued hook. The machine alone is in this file; its actor
// and the cases are in FlowPartThreeTests.swift.

/// The definitions, and the test's hook for an ended wait (`MailStepHooks`, in the tests' file).
struct MailStepBehavior: Sendable {
    let definitions: [FlowDefinition<MailStepFlowMachine>]
    let hooks: MailStepHooks
}

/// Flow 0 parks its caller on the key it is begun with; flow 1 is a trigger's with no link. A
/// `.step` input and a mail both run the test's closure as the step.
@PlainData
@TurnMachine
struct MailStepFlowMachine: FlowHost {
    typealias Step = @Sendable (inout MailStepFlowMachine, inout Turn<MailStepFlowMachine>) -> Void
    enum Input: Sendable {
        case step(Step)
        case begin(Int)
        case resume(FlowInstanceID)
        case timer(FlowInstanceID, TurnInstant)
    }

    typealias Effect = Never
    typealias Output = Never
    typealias Mail = Step
    typealias Key = FlowInstanceID
    typealias Reply = Int
    typealias BarrierKey = FlowBarrierKey
    typealias BarrierPayload = FlowWait<Never>
    typealias Behavior = MailStepBehavior

    var flows: FlowTable<MailStepFlowMachine> = FlowTable()
    /// What the lost-wait check read in each of a mail's two begins, and the losses it had
    /// counted by the mail's end.
    var looksInMail: [Int] = []
    var lossesInMail: Int = 0
    /// True: the final check fails with "mail failure".
    var failsCheck: Bool = false
    /// What a mail posted from a hook saw: the journal's ready entries, what is still held for
    /// the other caller, and what the lost-wait check read in that mail's begin.
    var seenFromAHook: [Int] = []

    static func definitions() -> [FlowDefinition<MailStepFlowMachine>] {
        func definition(_ name: String, _ links: [FlowLink<MailStepFlowMachine>], caller: Bool) -> FlowDefinition<MailStepFlowMachine> {
            FlowDefinition(name: name, links: links, call: FlowTypeCheck(Int.self), hasCaller: caller,
                           onDrain: { _, _ in .failed(TurnError.closed) },
                           onSuperseded: { _, _ in .failed(TurnError.closed) },
                           onCancelled: { _, _ in .failed(CancellationError()) },
                           onFailure: { _, _, error in .failed(error) })
        }
        return [
            definition("wait", [
                .gate("park", maxRuns: 2) { _, value, wake in
                    guard let key = value as? Int, wake.isFirst else { return .open(value) }
                    return .wait(FlowBarrierKey(raw: key), timeout: nil)
                },
            ], caller: true),
            definition("unrelated", [], caller: false),
        ]
    }

    func inputPolicy(for _: Input) -> InputPolicy<FlowInstanceID> { .control }

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .step(let step): step(&self, &turn)
        case .begin(let key): flowBegin(0, caller: turn.input, value: key, &turn)
        case .resume, .timer: flowRoute(input, &turn)
        }
    }

    mutating func handleMail(_ mail: Mail, _ turn: inout MailTurn<Self>) { mail(&self, &turn.turn) }

    mutating func handleWaitEnded(_ wait: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>) {
        _ = flowWaitEnded(wait, why, &turn)
        // The test's own act at a hook (it may post a mail, which steps before the next hook).
        turn.behavior.hooks.waitEnded(wait.caller)
    }

    static func flowDefinitions(_ behavior: Behavior) -> [FlowDefinition<Self>] { behavior.definitions }
    static func flowKey(_ instance: FlowInstanceID) -> FlowInstanceID { instance }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at) }
    static func flowEffect(_: FlowSeam, _: FlowCall) -> Never { preconditionFailure("the mail-step flows file no request") }
    static func flowEvent(of input: Input) -> FlowEvent? {
        switch input {
        case let .resume(id): .resume(id)
        case let .timer(id, at): .timer(id, at: at)
        default: nil
        }
    }
    static func flowReply(_ value: any FlowValue) -> Int { value as? Int ?? -999 }
    func flowIsDraining(_: Behavior) -> Bool { false }
    func flowCallerFlag(_: InputID, _: Behavior) -> Bool { false }
    func flowFinalCheck(_: Behavior) -> String? { failsCheck ? "mail failure" : nil }
    mutating func flowReleaseAcquired(_: String, of _: FlowInstanceID, call _: any FlowValue) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}
