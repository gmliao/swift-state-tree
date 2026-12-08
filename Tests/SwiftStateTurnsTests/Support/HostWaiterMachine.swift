import SwiftStateTurns

// D36 (#954 step 3b): a host with a barrier waiter of its own next to a flow's. The machine alone
// is in this file (its steps start no work and share nothing); its flags, its actor and the cases
// are in FlowHostWaiterTests.swift.

/// The instance the host's own waiter holds: one no flow owns.
let hostWaiterInstance = FlowInstanceID(raw: 1001)

@PlainData
@TurnMachine
struct HostWaiterMachine: FlowHost {
    enum Input: Sendable {
        /// A normal call: begins the one-gate flow, which waits on "k".
        case begin
        /// A normal call: the host's own waiter on `key`.
        case park(key: String)
        case flowRelease
        case flowEnd
        /// The core's plain `endAll`, without the engine's walk (control 2).
        case coreEnd
        case wake(InputID)
        /// The host releases its own waiters on `key` and answers them.
        case hostRelease(key: String)
        case resume(FlowInstanceID)
        case noop
    }

    typealias Effect = Int
    typealias Output = Int
    typealias Key = String
    typealias Reply = Int
    typealias BarrierKey = String
    typealias BarrierPayload = FlowInstanceID
    typealias Behavior = HostWaiterFlags
    typealias FlowRequest = Int

    var flows: FlowTable<HostWaiterMachine> = FlowTable()
    var log: [String] = []
    var host: InputID?

    func inputPolicy(for input: Input) -> InputPolicy<String> {
        switch input {
        case .begin, .park: .normal(waitsFor: nil, belongsTo: nil)
        default: .control
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<HostWaiterMachine>) {
        switch input {
        case .begin:
            flowBegin(0, caller: turn.input, value: 7, &turn)
        case .park(let key):
            host = turn.input
            _ = turn.wait(turn.input!, on: key, holding: hostWaiterInstance)
        case .flowRelease:
            flowRelease(where: { $0 == "k" }, &turn)
        case .flowEnd:
            flowEndAll(&turn)
        case .coreEnd:
            turn.endAll()
        case .wake(let caller):
            flowCallerWake(caller, &turn)
        case .hostRelease(let key):
            for wait in turn.release(where: { $0 == key }) where flows.records[wait.payload] == nil {
                log.append("host \(wait.payload) released")
                turn.reply(to: wait.caller, .success(Int(wait.payload.raw)))
            }
        case .resume(let id):
            flowResume(id, &turn)
        case .noop:
            break
        }
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<HostWaiterMachine>, _ why: WaitEnd, _ turn: inout Turn<HostWaiterMachine>) {
        guard flows.records[ended.payload] == nil else {
            flowWaitEnded(ended, why, &turn)
            return
        }
        log.append("host \(ended.payload) \(why)")
        if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
    }

    static func flowDefinitions(_: HostWaiterFlags) -> [FlowDefinition<HostWaiterMachine>] {
        let gate: FlowLink<HostWaiterMachine> = .gate("g", maxRuns: 2) { _, value, wake in
            wake.isFirst ? .wait("k", timeout: nil) : .open(value)
        }
        return [FlowDefinition(name: "d36", links: [gate], commitLink: 0,
                               onDrain: { _, _ in .refused(TurnError.closed) },
                               onSuperseded: { _, _ in .refused(TurnError.closed) },
                               onCancelled: { _, _ in .failed(CancellationError()) },
                               onFailure: { _, _, error in .failed(error) })]
    }
    static func flowKey(_ instance: FlowInstanceID) -> String { "\(instance)" }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .noop }
    static func flowEffect(_: FlowSeam, _ request: Int) -> Int { request }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining() -> Bool { false }
    func flowFinalCheck(_ behavior: HostWaiterFlags) -> String? { behavior.landFailure }
    func flowCallerFlag(_ caller: InputID, _ behavior: HostWaiterFlags) -> Bool { behavior.isCancelled(caller) }
    mutating func flowReleaseHold(_: String, of _: FlowInstanceID) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}
