// #954 P13 (plan 2026-12-05-chain-api.md, rev 0.3.9, D36): a host waiter on a flow's barrier key.
// A test file for the engine at 933184b7 (step 1a), where `FlowHost` pins the payload to
// `FlowInstanceID`: dropped into Tests/SwiftStateTurnsTests/ and run with
// `swift test --filter D36ProbeTests` (the cloud reviewer, Swift 6.4.3, x86_64 Linux, debug).
// It is kept as it ran; step 3b's FlowHostWaiterTests is the same test on the merged API.
import Foundation; import SwiftStateTurns
import Testing

// D36 probe (throwaway): a host waiter on a flow's barrier key. The pin forces its payload to a
// FlowInstanceID, so it holds f1001, which no flow instance owns.
final class D36Flags: @unchecked Sendable { private let lock = NSLock(); private var set: Set<InputID> = []
    func cancel(_ id: InputID) { lock.withLock { _ = set.insert(id) } }; func has(_ id: InputID) -> Bool { lock.withLock { set.contains(id) } } }
@PlainData
struct D36Machine: FlowHost {
    enum Input: Sendable { case begin, park, flowRelease, end, wake(InputID), hostRelease, resume(FlowInstanceID), noop }
    typealias Effect = Int; typealias Output = Int; typealias Key = String; typealias Reply = Int; typealias FlowValue = Int
    typealias BarrierKey = String; typealias BarrierPayload = FlowInstanceID; typealias Behavior = D36Flags; typealias FlowRequest = Int
    var flows: FlowTable<D36Machine> = FlowTable(); var log: [String] = []; var host: InputID?
    func inputPolicy(for input: Input) -> InputPolicy<String> { if case .begin = input { .normal(waitsFor: nil, belongsTo: nil) } else if case .park = input { .normal(waitsFor: nil, belongsTo: nil) } else { .control } }
    mutating func handle(_ input: Input, _ turn: inout Turn<D36Machine>) {
        switch input {
        case .begin: flowBegin(0, caller: turn.input, value: 7, &turn)
        case .park: host = turn.input; _ = turn.wait(turn.input!, on: "k", holding: FlowInstanceID(raw: 1001))
        case .flowRelease: flowRelease(where: { $0 == "k" }, &turn)
        case .end: flowEndAll(&turn)
        case .wake(let caller): flowCallerWake(caller, &turn)
        case .hostRelease: for w in turn.release(where: { $0 == "k" }) where flows.records[w.payload] == nil {
            log.append("host \(w.payload) released"); turn.reply(to: w.caller, .success(Int(w.payload.raw))) }
        case .resume(let id): flowResume(id, &turn)
        case .noop: break
        }
    }
    mutating func handleWaitEnded(_ ended: ReleasedWait<D36Machine>, _ why: WaitEnd, _ turn: inout Turn<D36Machine>) {
        guard flows.records[ended.payload] == nil else { return flowWaitEnded(ended, why, &turn) }
        log.append("host \(ended.payload) \(why)"); if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
    }
    static func flowDefinitions(_: D36Flags) -> [FlowDefinition<D36Machine>] {
        let gate: FlowLink<D36Machine> = .gate("g", maxRuns: 2) { _, v, waited in waited ? .open(v) : .wait("k", timeout: nil) }
        return [FlowDefinition(name: "d36", links: [gate], commitLink: 0, onDrain: { _, _ in .refused(TurnError.closed) }, onSuperseded: { _, _ in .refused(TurnError.closed) },
                               onCancelled: { _, _ in .failed(CancellationError()) }, onFailure: { _, _, e in .failed(e) })]
    }
    static func flowKey(_ i: FlowInstanceID) -> String { "\(i)" }; static func flowResumeInput(_ i: FlowInstanceID) -> Input { .resume(i) }
    static func flowEffect(_: FlowSeam, _ r: Int) -> Int { r }; static func flowReply(_ v: Int) -> Int { v }
    func flowIsDraining() -> Bool { false }; func flowFinalCheck(_: D36Flags) -> String? { nil }
    func flowCallerFlag(_ c: InputID, _ b: D36Flags) -> Bool { b.has(c) }; mutating func flowReleaseHold(_: String, of _: FlowInstanceID) {}
    mutating func flowAppendInputTurn(_: UInt64) {}; mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}
actor D36Actor: TurnActor {
    let core: TurnCore<D36Machine>; nonisolated let fixture: Fixture, flags: D36Flags
    init() { let f = Fixture(), g = D36Flags(); (fixture, flags) = (f, g)
        core = TurnCore(machine: D36Machine(), behavior: g, queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: f))
        core.onDiagnostic = { f.observe($0) }
    }
    @concurrent nonisolated func perform(_: Int) async -> D36Machine.Input? { nil }; func flush(_: consuming [Int]) {}
    var state: ([FlowInstanceID], [String], InputID?) { (core.barrierPayloadsForTesting, core.read { $0.log }, core.read { $0.flows.records.first?.value.caller }) }
    var hostUnanswered: Bool { core.read { $0.host }.map(core.hasWaiterForTesting) ?? false }
}
enum D36Hazard: String, CaseIterable, Sendable { case flowRelease, flowEnd, wake }
@Suite("D36 probe: the flow engine takes a host's waiter on a shared key", .timeLimit(.minutes(1)))
struct D36ProbeTests {
    @Test("a host waiter survives the engine's take and gets its own outcome once", arguments: D36Hazard.allCases)
    func hostWaiter(_ hazard: D36Hazard) async throws {
        let actor = D36Actor()
        let flow = Task { try await actor.sendAndWait(.begin, cancellation: .ignoresCancel) }
        guard await actor.fixture.reach("barrier wait #1") else { return }
        let host = Task { try await actor.sendAndWait(.park, cancellation: .cancelsCall) }
        guard await actor.fixture.reach("barrier wait #2") else { return }
        let caller = try #require(await actor.state.2)
        switch hazard {
        case .flowRelease: await actor.send(.flowRelease)
        case .flowEnd: await actor.send(.end)
        case .wake: actor.flags.cancel(caller); await actor.send(.wake(caller))
        }
        if hazard != .flowEnd { // the waiter should still be registered; then the host releases it itself
            let registered = await actor.state.0; #expect(registered == [FlowInstanceID(raw: 1001)], "host waiter gone after \(hazard)")
            await actor.send(.hostRelease) }
        _ = await raceHangBound(flow); await actor.send(.noop)
        let (log, unanswered) = (await actor.state.1, await actor.hostUnanswered)
        #expect(log == [hazard == .flowEnd ? "host f1001 ended" : "host f1001 released"], "host payload's outcomes after \(hazard)")
        #expect(unanswered == false, "the host caller still holds its continuation after \(hazard)")
        host.cancel() // cleanup: an unanswered host caller answers "cancelled" here instead of hanging
        let answer = await raceHangBound(host).map(outcome)
        #expect(answer == (hazard == .flowEnd ? "closed" : "success 1001"))
    }
}
