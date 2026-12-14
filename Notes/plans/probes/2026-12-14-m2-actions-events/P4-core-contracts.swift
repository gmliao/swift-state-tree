// P4 (M2 plan rev 1, Codex r0 M5): executable probes of the turn core's contracts M2 rests on.
// Copied to Tests/SwiftStateTurnsTests/ProbeM2CoreContracts.swift by P4-core-contracts.sh, run
// with `swift test --filter ProbeM2CoreContracts`, then removed. Each test prints one PROBE
// line with the facts; its #expect is the plan's reading, so a ✘ means the plan reads wrong.
import Foundation
import SwiftStateTurns
import Testing

@PlainData
@TurnMachine
struct ProbeM2Machine {
    enum Input: Sendable {
        /// Ends every key.
        case endAll
        /// `start(key)` then `request(.work)` under it; logs what each returned.
        case startAndRequest(String, returnsNil: Bool)
        /// Requests `.work` under `key`, holding "db" until its worker returns, then ends `key`
        /// in the same step.
        case requestThenEnd(String, returnsNil: Bool)
        /// Waits behind the "db" hold, then logs "behind `label`": it steps only once the held
        /// request's worker has returned and its completion ran (the hold is retired there).
        case behind(String)
        /// Ends `key`.
        case end(String)
        /// Holds its caller (a `sendAndWait`): stores the caller, no reply.
        case hold
        /// Replies to the held caller, if any.
        case replyHeld(Int)
        /// Runs untracked work whose result is `.replyHeld(value)`.
        case runThenReply(Int)
        /// A worker's result.
        case result(String)
    }

    enum Effect: Sendable {
        /// Parks at "release `label`" until opened or cancelled; then returns nil or `.result`.
        case work(String, returnsNil: Bool)
        /// Returns `.replyHeld(value)` at once.
        case reply(Int)
    }

    enum Query: Sendable { case none }
    typealias Key = String
    typealias Output = String
    typealias Reply = Int
    typealias Answer = Int

    var log: [String] = []
    var held: InputID? = nil
    var steps: Int = 0

    func inputPolicy(for input: Input) -> InputPolicy<Key> {
        switch input {
        case .hold: .normal(waitsFor: nil, belongsTo: nil)
        case .behind: .normal(waitsFor: "db", belongsTo: nil)
        default: .control
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<ProbeM2Machine>) {
        steps += 1
        switch input {
        case .endAll:
            turn.endAll()
            log.append("endAll held=\(held != nil)")
        case let .startAndRequest(key, returnsNil):
            let started = turn.start(key)
            let id = turn.request(.work(key, returnsNil: returnsNil), for: key)
            log.append("start(\(key))=\(started) request=\(id == nil ? "nil" : "id")")
        case let .requestThenEnd(key, returnsNil):
            _ = turn.start(key)
            let id = turn.request(.work(key, returnsNil: returnsNil), for: key, holding: .untilWorkerReturns("db", deadline: .seconds(60)))
            turn.end(key)
            log.append("requestThenEnd(\(key)) request=\(id == nil ? "nil" : "id")")
        case let .end(key):
            turn.end(key)
        case .hold:
            held = turn.input
            log.append("hold caller=\(held != nil)")
        case let .replyHeld(value):
            if let caller = held {
                turn.reply(to: caller, .success(value))
                held = nil
                log.append("replied \(value)")
            } else {
                log.append("no held caller for \(value)")
            }
        case let .runThenReply(value):
            turn.run(.reply(value))
        case let .behind(label):
            log.append("behind \(label)")
        case let .result(label):
            log.append("result \(label)")
        }
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<ProbeM2Machine>) {
        if case let .result(label) = input { log.append("late \(label)") }
    }

    mutating func answer(_ query: Query, _ turn: inout Turn<ProbeM2Machine>) -> Int { 0 }
}

actor ProbeM2Actor: TurnActor {
    let core: TurnCore<ProbeM2Machine>
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        core = TurnCore(ProbeM2Machine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: ProbeM2Machine.Effect) async -> ProbeM2Machine.Input? {
        switch effect {
        case let .work(label, returnsNil):
            fixture.open("entered \(label) cancelled=\(Task.isCancelled)")
            let released = await fixture.waitUnlessCancelled("release \(label)")
            fixture.open("returned \(label) cancelled=\(Task.isCancelled) released=\(released)")
            return returnsNil ? nil : .result(label)
        case let .reply(value):
            return .replyHeld(value)
        }
    }

    func flush(_ outputs: consuming [String]) {}

    var log: [String] { core.read { $0.log } }
    var steps: Int { core.read { $0.steps } }

}

@Suite("ProbeM2CoreContracts", .timeLimit(.minutes(1)))
struct ProbeM2CoreContracts {
    @Test("PROBE m2-a: after endAll, start returns false and request returns nil")
    func requestRefusedAfterEndAll() async {
        let f = Fixture()
        let a = ProbeM2Actor(fixture: f)
        await a.send(.endAll)
        await a.send(.startAndRequest("k", returnsNil: false))
        let log = await a.log
        print("PROBE m2-a log=\(log)")
        #expect(log.last == "start(k)=false request=nil")
    }

    @Test("PROBE m2-b: a request ended in its own step launches a pre-cancelled worker; a real result steps late, a nil doesn't step", arguments: [false, true])
    func preCancelledWorker(returnsNil: Bool) async {
        let f = Fixture()
        let a = ProbeM2Actor(fixture: f)
        let label = returnsNil ? "n" : "r"
        await a.send(.requestThenEnd(label, returnsNil: returnsNil))
        let entered = await f.reach("entered \(label) cancelled=true")
        let returned = await f.reach("returned \(label) cancelled=true released=false")
        // Rev 2.1 (Codex r2 M1): a request ended in its own step never gets a worker handle, so
        // the handle count isn't a barrier. The request holds "db" until its worker returns, and
        // `complete` retires that hold (before stepping a late result), so `.behind`, which waits
        // on "db", steps only after the completion ran, in both cases.
        await a.send(.behind(label))
        let completed = await pollWithinTurnHangBound { await a.log.contains("behind \(label)") }
        let log = await a.log
        print("PROBE m2-b returnsNil=\(returnsNil) enteredCancelled=\(entered) returned=\(returned) completed=\(completed) log=\(log)")
        #expect(entered && returned && completed)
        #expect(log.contains("late \(label)") == !returnsNil)
        // A late result steps in the completion, before the hold's waiter.
        if !returnsNil { #expect(log.firstIndex(of: "late \(label)")! < log.firstIndex(of: "behind \(label)")!) }
    }

    @Test("PROBE m2-c: a held caller is answered from a later control input, also from a run's result")
    func heldCallerAnsweredLater() async throws {
        let f = Fixture()
        let a = ProbeM2Actor(fixture: f)
        let waiting = Task { try await a.sendAndWait(.hold, cancellation: .ignoresCancel) }
        _ = await pollWithinTurnHangBound { await a.log.contains("hold caller=true") }
        await a.send(.runThenReply(7))
        let value = await raceHangBound(waiting)
        let log = await a.log
        print("PROBE m2-c value=\(String(describing: value)) log=\(log)")
        if case let .success(v)? = value { #expect(v == 7) } else { Issue.record("the held caller wasn't answered") }
    }

    @Test("PROBE m2-d: endAll doesn't answer a caller the machine holds; the machine must")
    func endAllLeavesHeldCaller() async throws {
        let f = Fixture()
        let a = ProbeM2Actor(fixture: f)
        let waiting = Task { try await a.sendAndWait(.hold, cancellation: .ignoresCancel) }
        _ = await pollWithinTurnHangBound { await a.log.contains("hold caller=true") }
        await a.send(.endAll)
        // After endAll, a control input still steps and can answer the held caller.
        await a.send(.replyHeld(9))
        let value = await raceHangBound(waiting)
        let log = await a.log
        print("PROBE m2-d value=\(String(describing: value)) log=\(log)")
        if case let .success(v)? = value { #expect(v == 9) } else { Issue.record("the held caller wasn't answered after endAll") }
    }
}
