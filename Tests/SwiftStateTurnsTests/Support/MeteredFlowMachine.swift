// `@testable`: a step of the cases reads the core's table inside the engine's own step
// (`turn.core`), before the driver publishes that step's replies.
@testable import SwiftStateTurns

// #1157 (D47, D48): a flow host whose every piece of host code reports to a meter
// (`HostCallMeter`, a task local the machine sets around one engine call): the barrier key's
// `==` and `hash`, the definitions, the drain predicate, the caller's flag and the final check.
// The machine alone is in this file; the meter, the actor and the cases are in
// FlowPartThreeTests.swift.

/// A barrier key whose `==` and `hash` count themselves, and count as late once the step's
/// final check has run.
@PlainData
struct MeteredKey: Hashable, Sendable {
    var raw: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
        HostCallMeter.current?.update {
            $0.comparisons += 1
            if $0.checks > 0 { $0.lateComparisons += 1 }
        }
        return lhs.raw == rhs.raw
    }

    func hash(into hasher: inout Hasher) {
        HostCallMeter.current?.update {
            $0.hashes += 1
            if $0.checks > 0 { $0.lateHashes += 1 }
        }
        hasher.combine(raw)
    }
}

// The one test escape from #1169's rule: counting the core's key calls needs a hand-written `==`
// and `hash`, which `@TurnKey` refuses. Its two operations agree (both read `raw` alone).
extension MeteredKey: TurnKey { static func _turnKeyCheck() {} } // lint-allow: turns-turn-key: a metered barrier key, its == and hash count calls (#1157)

struct MeteredFlowBehavior: Sendable {
    typealias Host = MeteredFlowMachine
    let fixture: Fixture
    let meter = HostCallMeter()
    let definitions: [FlowDefinition<Host>]
    let callerStart: FlowStart<Host, FlowCaller, Int>
    let triggerStart: FlowStart<Host, FlowTrigger, Int>

    init(_ fixture: Fixture) {
        self.fixture = fixture
        func definition(_ name: String, _ links: [FlowLink<Host>], caller: Bool) -> FlowDefinition<Host> {
            FlowDefinition(name: name, links: links, call: FlowTypeCheck(Int.self), hasCaller: caller,
                           onDrain: { _, _ in .failed(TurnError.closed) },
                           onSuperseded: { _, _ in .failed(TurnError.closed) },
                           onCancelled: { _, _ in .failed(CancellationError()) },
                           onFailure: { _, _, error in .failed(error) })
        }
        var set = FlowSet<Host>()
        callerStart = set.add(TypedFlow<Host, FlowCaller, Int>(definition: definition("park", [
            .gate("wait", maxRuns: 2) { _, value, wake in
                let timed = (value as? Int) == 5
                return wake.isFirst ? .wait(MeteredKey(raw: 1), timeout: timed ? .seconds(5) : nil) : .open(value)
            },
        ], caller: true)))
        triggerStart = set.add(TypedFlow<Host, FlowTrigger, Int>(definition: definition("unrelated", [], caller: false)))
        let prepare: FlowLink<Host> = .prepare("work", deadline: .seconds(10), runsIn: .inputTurn,
                                               prepare: { _, _ in 7 },
                                               decision: FlowDecision(validate: { _, value in .accept(value) },
                                                                      apply: { _, value, _ in value }))
        definitions = set.definitions + [definition("delivery", [prepare], caller: false)]
    }
}

/// Flow 0 parks a caller on key 1 (for five seconds when begun with 5), flow 1 is a trigger's
/// with no link, flow 2 files a request whose result is delivered as an input turn. A `.step`
/// runs the test's closure as the step; `.measured` runs it with the meter on.
@PlainData
@TurnMachine
struct MeteredFlowMachine: FlowHost {
    typealias Step = @Sendable (inout MeteredFlowMachine, inout Turn<MeteredFlowMachine>) -> Void
    enum Input: Sendable {
        case step(Step)
        case measured(Step)
        case resume(FlowInstanceID)
        case result(FlowSeam)
    }
    typealias Effect = FlowSeam
    typealias Output = Int
    typealias Key = FlowInstanceID
    typealias Reply = Int
    typealias BarrierKey = MeteredKey
    typealias BarrierPayload = FlowWait<Never>
    typealias FlowRequest = Int
    typealias Behavior = MeteredFlowBehavior

    var flows: FlowTable<MeteredFlowMachine> = FlowTable()
    var failsCheck: Bool = false
    /// False: `handleWaitEnded` doesn't forward to the engine, the mistake `FlowHost` names.
    var forwardsWaitEnded: Bool = true
    /// True: `handleWaitEnded` begins the trigger's flow before it forwards, an engine step
    /// that runs while the ended wait's caller is still settling.
    var beginsBeforeForwarding: Bool = false
    var cancelled: InputID?
    var pending: [UInt64] = []

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .step(let step): step(&self, &turn)
        case .measured(let step):
            HostCallMeter.$current.withValue(turn.behavior.meter) { step(&self, &turn) }
        case .resume(let instance): flowResume(instance, &turn)
        case .result(let seam):
            HostCallMeter.$current.withValue(flows.landFailure == nil ? nil : turn.behavior.meter) {
                flowResult(seam, .success(7), &turn)
            }
            turn.behavior.fixture.open("result stepped")
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<Self>) {
        HostCallMeter.$current.withValue(flows.landFailure == nil ? nil : turn.behavior.meter) {
            _ = flowAbandoned(request, why, &turn)
        }
        turn.behavior.fixture.open("abandonment stepped")
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<Self>) {
        if case .result(let seam) = input { flowLateResult(seam) }
        turn.behavior.fixture.open("late result stepped")
    }

    mutating func handleWaitEnded(_ ended: ReleasedWait<Self>, _ why: WaitEnd, _ turn: inout Turn<Self>) {
        HostCallMeter.$current.withValue(flows.landFailure == nil ? nil : turn.behavior.meter) {
            if beginsBeforeForwarding { flowBegin(1, caller: nil, value: 0, &turn) }
            if forwardsWaitEnded { _ = flowWaitEnded(ended, why, &turn) }
        }
        turn.behavior.fixture.open("wait hook stepped")
    }

    static func flowDefinitions(_ behavior: Behavior) -> [FlowDefinition<Self>] {
        HostCallMeter.current?.update { $0.definitions += 1 }
        return behavior.definitions
    }
    static func flowKey(_ instance: FlowInstanceID) -> Key { instance }
    static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .resume(instance) }
    static func flowEffect(_ seam: FlowSeam, _ request: Int) -> Effect { seam }
    static func flowReply(_ value: any FlowValue) -> Int { value as! Int }
    func flowIsDraining() -> Bool {
        HostCallMeter.current?.update { $0.drains += 1 }
        return false
    }
    func flowCallerFlag(_ caller: InputID, _ behavior: Behavior) -> Bool {
        HostCallMeter.current?.update { $0.flags += 1 }
        return caller == cancelled
    }
    func flowFinalCheck(_ behavior: Behavior) -> String? {
        HostCallMeter.current?.update { $0.checks += 1 }
        return failsCheck ? "first failure" : nil
    }
    mutating func flowReleaseHold(_: String, of _: FlowInstanceID) {}
    mutating func flowAppendInputTurn(_ sequence: UInt64) { pending.append(sequence) }
    mutating func flowTakePendingInputTurns() -> [UInt64] {
        defer { pending.removeAll() }
        return pending
    }
}
