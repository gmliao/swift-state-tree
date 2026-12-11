// `@testable`: only the engine builds a flow's wait (`FlowWait`'s flow side is internal), and
// `.fileFlowWait` builds one as a host can't, for the cases of the engine's own tripwire.
@testable import SwiftStateTurns

// D36 (#954 step 3b): a host with a barrier waiter of its own next to a flow's. The machine alone
// is in this file (its steps start no work and share nothing); its flags, its actor and the cases
// are in FlowHostWaiterTests.swift.

/// What the host's own waiter holds.
let hostWaiterTicket = 1001

@PlainData
@TurnMachine
struct HostWaiterMachine: FlowHost {
    enum Input: Sendable {
        /// A normal call: begins the one-gate flow, which waits on "k".
        case begin
        /// A normal call: begins the flow whose gate waits on "k" for five seconds at most.
        case beginTimed
        /// A normal call: the host's own waiter on `key`, with a budget in seconds if given.
        case park(key: String, timeoutSeconds: Int64? = nil)
        /// A normal call that waits on `key` holding the flow side for the instance on record,
        /// with a budget in seconds if given: a wait no host can file (this file builds it
        /// through `@testable`), for the engine's tripwire.
        case fileFlowWait(key: String, timeoutSeconds: Int64? = nil)
        case flowRelease
        case flowEnd
        /// The core's plain `endAll`, without the engine's walk (control 2).
        case coreEnd
        case wake(InputID)
        /// The host releases its own waiters on `key` (`flowHostRelease`) and answers them.
        case hostRelease(key: String)
        /// The host releases `key` with the core's `release(where:)` and answers its own waiters:
        /// the wrong call on a key a flow waits on, since it takes the flow's waiter too.
        case hostReleaseByKeyAlone(key: String)
        case resume(FlowInstanceID)
        case noop
    }

    typealias Effect = Int
    typealias Output = Int
    typealias Key = String
    typealias Reply = Int
    typealias BarrierKey = String
    typealias HostWait = Int
    typealias BarrierPayload = FlowWait<Int>
    typealias Behavior = HostWaiterFlags

    var flows: FlowTable<HostWaiterMachine> = FlowTable()
    var log: [String] = []
    var host: InputID?

    func inputPolicy(for input: Input) -> InputPolicy<String> {
        switch input {
        case .begin, .beginTimed, .park, .fileFlowWait: .normal(waitsFor: nil, belongsTo: nil)
        default: .control
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<HostWaiterMachine>) {
        switch input {
        case .begin:
            flowBegin(0, caller: turn.input, value: 7, &turn)
        case .beginTimed:
            flowBegin(1, caller: turn.input, value: 7, &turn)
        case .park(let key, let seconds):
            host = turn.input
            _ = turn.wait(turn.input!, on: key, holding: .host(hostWaiterTicket), timeout: seconds.map { .seconds($0) })
        case .fileFlowWait(let key, let seconds):
            host = turn.input
            if let instance = flows.records.keys.first {
                _ = turn.wait(turn.input!, on: key, holding: .flow(instance), timeout: seconds.map { .seconds($0) })
            }
        case .flowRelease:
            flowRelease(where: { $0 == "k" }, &turn)
        case .flowEnd:
            flowEndAll(&turn)
        case .coreEnd:
            turn.endAll()
        case .wake(let caller):
            flowCallerWake(caller, &turn)
        case .hostRelease(let key):
            answerOwn(flowHostRelease(where: { $0 == key }, &turn), &turn)
        case .hostReleaseByKeyAlone(let key):
            answerOwn(turn.release(where: { $0 == key }), &turn)
        case .resume:
            flowRoute(input, &turn)
        case .noop:
            break
        }
    }

    /// Answers the host's own waiters among `released`; a flow's, if the release took one, is dropped.
    mutating func answerOwn(_ released: [ReleasedWait<HostWaiterMachine>], _ turn: inout Turn<HostWaiterMachine>) {
        for wait in released {
            guard let ticket = wait.payload.host else { continue }
            log.append("host \(ticket) released")
            turn.reply(to: wait.caller, .success(ticket))
        }
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<HostWaiterMachine>, _ why: WaitEnd, _ turn: inout Turn<HostWaiterMachine>) {
        // Counted for the test, whichever side the wait was: "wait ended #n".
        defer { turn.behavior.event("wait ended") }
        if flowWaitEnded(ended, why, &turn) { return }
        guard let ticket = ended.payload.host else { return }
        log.append("host \(ticket) \(why)")
        if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
    }

    static func flowDefinitions(_: HostWaiterFlags) -> [FlowDefinition<HostWaiterMachine>] {
        func flow(_ name: String, timeout: Duration?) -> FlowDefinition<HostWaiterMachine> {
            let gate: FlowLink<HostWaiterMachine> = .gate("g", maxRuns: 2) { _, value, wake in
                wake.isFirst ? .wait("k", timeout: timeout) : .open(value)
            }
            return FlowDefinition(name: name, links: [gate], commitLink: 0,
                                  onDrain: { _, _ in .refused(TurnError.closed) },
                                  onSuperseded: { _, _ in .refused(TurnError.closed) },
                                  onCancelled: { _, _ in .failed(CancellationError()) },
                                  onFailure: { _, _, error in .failed(error) })
        }
        return [flow("d36", timeout: nil), flow("d36 timed", timeout: .seconds(5))]
    }
    static func flowKey(_ instance: FlowInstanceID) -> String { "\(instance)" }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .noop }
    static func flowEffect(_: FlowSeam, _ call: FlowCall) -> Int { call.ask as? Int ?? 0 }
    static func flowEvent(of input: Input) -> FlowEvent? {
        if case let .resume(id) = input { .resume(id) } else { nil }
    }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining(_: Behavior) -> Bool { false }
    func flowFinalCheck(_ behavior: HostWaiterFlags) -> String? { behavior.landFailure }
    func flowCallerFlag(_ caller: InputID, _ behavior: HostWaiterFlags) -> Bool { behavior.isCancelled(caller) }
    mutating func flowReleaseAcquired(_: String, of _: FlowInstanceID, call _: any FlowValue) {}
    mutating func flowAppendInputTurn(_: UInt64) {}
    mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}
