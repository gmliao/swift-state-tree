// Probe P13 (a) and (b) of `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` (#546 B2,
// rev 15, §4.5's retirement rule): throwaway, not for merge.
//
// B2's every core request has a `perform` that hops once to an actor method, `act`, which reads
// its key's current generation and refuses a stale act; `perform` then returns a non-nil input,
// so a chain retires at its terminal input, through `handleLateResult` for an abandoned request
// (TurnActor.swift:452-456 steps a late result only `if let input`). Two claims are read, not run:
//   (a) a request whose key ends (or restarts) in the step that filed it still runs its worker,
//       and the worker's input reaches `handleLateResult`;
//   (b) a worker cancelled before its hop to `act` (or while parked inside `act`, the hold's
//       position) still makes the hop and returns its input.
// The machine below has B2's shape: `perform` -> `await self.act(...)`, which reads the key's
// generation through a query between steps (the stand-in for B1's `TurnCore.generation(of:)`)
// and compares it with the generation the request was filed under.
//
// Kept here as run in job 1083-p13 (passed 7/7 on both pools; plan, Probes P13). To run: copy into
// Tests/SwiftStateTurnsTests/ on a throwaway branch.
// Run (cloud, Linux, Swift 6.4.3, debug, default pool; once more under `taskset -c 0`):
//   swift build --build-tests
//   swift test --skip-build --filter AdapterActLateResultProbe
// Expected: 7 tests pass, and each prints one line, in any order:
//   P13 a-end log=["abandoned a1 keyEnded", "late a1 refusedStale cancelled=true"] workers=0 requests=0
//   P13 a-restart log=["abandoned a2 keyEnded", "late a2 refusedStale cancelled=true"] workers=0 requests=0
//   P13 b-cancel-before-hop log=["abandoned b1 cancelled", "late b1 acted cancelled=true"] workers=0 requests=0
//   P13 b-end-before-hop log=["abandoned b2 keyEnded", "late b2 refusedStale cancelled=true"] workers=0 requests=0
//   P13 b-cancel-inside-act log=["abandoned b3 cancelled", "late b3 acted cancelled=true"] workers=0 requests=0
//   P13 b-end-inside-act log=["abandoned b4 keyEnded", "late b4 refusedStale cancelled=true"] workers=0 requests=0
//   P13 control log=["completed c acted cancelled=false"] workers=0 requests=0
// A cancel keeps the key live, so the act after it is current ("acted"); an end makes it stale
// ("refusedStale"). Inside `act` the generation is read after the park, as B2's hold comes
// before its fence. Report every printed line verbatim, and for a failure the issue text. If a
// case hangs, the hang bound records which gate never opened: report that gate's name. Fix only
// compile errors unrelated to the claims (access levels, imports), and report each fix.

import Foundation
import SwiftStateTurns
import Testing

@PlainData
struct P13Machine: TurnMachine {
    enum Park: Sendable, Equatable { case none, beforeHop, insideAct }

    enum Input: Sendable {
        case start(String)
        /// A request under key `label`, with its worker parked where `park` says.
        case file(String, park: Park)
        /// (a) A request under `label`, then its key ends in the same step.
        case fileThenEnd(String)
        /// (a) A request under `label`, then its key restarts (a new generation) in the same step.
        case fileThenRestart(String)
        case cancel(String)
        case end(String)
        /// The worker's input: what `act` did.
        case acted(String, outcome: String)
    }

    enum Effect: Sendable {
        case act(String, generation: Generation, park: Park)
        /// Opens the fixture event `line` (a step's note, seen after the step).
        case note(String)
    }

    enum Query: Sendable { case generation(String) }
    typealias Key = String
    typealias Output = String
    typealias Reply = Int
    typealias Answer = Generation?

    var open: [RequestID: String] = [:]
    var log: [String] = []

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .control }

    mutating func handle(_ input: Input, _ turn: inout Turn<P13Machine>) {
        switch input {
        case let .start(key):
            _ = turn.start(key)
        case let .file(label, park):
            file(label, park: park, &turn)
        case let .fileThenEnd(label):
            file(label, park: .none, &turn)
            turn.end(label)
        case let .fileThenRestart(label):
            file(label, park: .none, &turn)
            _ = turn.start(label)
        case let .cancel(label):
            for (id, owner) in open where owner == label { turn.cancel(id) }
        case let .end(key):
            turn.end(key)
        case let .acted(label, outcome):
            open = open.filter { $0.value != label }
            note("completed \(label) \(outcome)", &turn)
        }
    }

    mutating func file(_ label: String, park: Park, _ turn: inout Turn<P13Machine>) {
        guard let generation = turn.generation(of: label),
              let id = turn.request(.act(label, generation: generation, park: park), for: label) else {
            note("not filed \(label)", &turn)
            return
        }
        open[id] = label
    }

    mutating func note(_ line: String, _ turn: inout Turn<P13Machine>) {
        log.append(line)
        turn.run(.note(line))
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<P13Machine>) {
        note("abandoned \(open.removeValue(forKey: request) ?? "?") \(why)", &turn)
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<P13Machine>) {
        if case let .acted(label, outcome) = input { note("late \(label) \(outcome)", &turn) }
    }

    mutating func answer(_ query: Query, _ turn: inout Turn<P13Machine>) -> Generation? {
        switch query {
        case let .generation(key): return turn.generation(of: key)
        }
    }
}

actor P13Actor: TurnActor {
    let core: TurnCore<P13Machine>
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        core = TurnCore(P13Machine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: P13Machine.Effect) async -> P13Machine.Input? {
        switch effect {
        case let .act(label, generation, park):
            if park == .beforeHop {
                let released = await fixture.waitUnlessCancelled("release before-hop \(label)")
                fixture.open("before-hop \(label) released=\(released) cancelled=\(Task.isCancelled)")
            }
            // B2's one hop onto the actor; never skipped, whatever the cancellation.
            let outcome = await act(label, filedUnder: generation, parkInside: park == .insideAct)
            fixture.open("returned \(label) \(outcome)")
            return .acted(label, outcome: outcome)
        case let .note(line):
            fixture.open(line)
            return nil
        }
    }

    /// B2's `act(_:ifCurrent:)`: the hold first, then the generation read between steps and the
    /// act in the same segment (here no keeper; the outcome names what it would have done).
    func act(_ label: String, filedUnder generation: Generation, parkInside: Bool) async -> String {
        fixture.open("act entered \(label) cancelled=\(Task.isCancelled)")
        if parkInside {
            let released = await fixture.waitUnlessCancelled("release inside \(label)")
            fixture.open("inside \(label) released=\(released)")
        }
        let current = query(.generation(label))
        let verdict = current == generation ? "acted" : "refusedStale"
        return "\(verdict) cancelled=\(Task.isCancelled)"
    }

    func flush(_ outputs: consuming [String]) {}

    var log: [String] { core.read { $0.log } }
    var workers: Int { core.workersForTesting }
    var openRequests: Int { pendingWork(.requests) }
}

@Suite("Probe P13 (#546 B2): an abandoned request's worker still hops to act and returns its input", .timeLimit(.minutes(1)))
struct AdapterActLateResultProbe {
    /// Waits for `last` (the case's final note), then prints and checks the log and the handles.
    private func finish(_ name: String, _ a: P13Actor, _ f: Fixture, last: String, expected: [String], sourceLocation: SourceLocation = #_sourceLocation) async {
        guard await f.reach(last, sourceLocation: sourceLocation) else { return }
        let log = await a.log
        let workers = await a.workers, requests = await a.openRequests
        print("P13 \(name) log=\(log) workers=\(workers) requests=\(requests)")
        #expect(log == expected, "\(log)", sourceLocation: sourceLocation)
        #expect(workers == 0 && requests == 0, "handles \(workers), requests \(requests)", sourceLocation: sourceLocation)
    }

    @Test("(a) A request whose key ends in its filing step still runs its worker, which hops to act and reaches handleLateResult")
    func endedInTheFilingStep() async {
        let f = Fixture()
        let a = P13Actor(fixture: f)
        await a.send(.start("a1"))
        await a.send(.fileThenEnd("a1"))
        guard await f.reach("act entered a1 cancelled=true") else { return }
        await finish("a-end", a, f, last: "late a1 refusedStale cancelled=true",
                     expected: ["abandoned a1 keyEnded", "late a1 refusedStale cancelled=true"])
    }

    @Test("(a) A request whose key restarts in its filing step still runs its worker; its act is stale against the new generation")
    func restartedInTheFilingStep() async {
        let f = Fixture()
        let a = P13Actor(fixture: f)
        await a.send(.start("a2"))
        await a.send(.fileThenRestart("a2"))
        guard await f.reach("act entered a2 cancelled=true") else { return }
        await finish("a-restart", a, f, last: "late a2 refusedStale cancelled=true",
                     expected: ["abandoned a2 keyEnded", "late a2 refusedStale cancelled=true"])
    }

    @Test("(b) A worker cancelled before its hop still hops to act and returns its input", arguments: ["cancel", "end"])
    func cancelledBeforeTheHop(path: String) async {
        let label = path == "cancel" ? "b1" : "b2"
        let f = Fixture()
        let a = P13Actor(fixture: f)
        await a.send(.start(label))
        await a.send(.file(label, park: .beforeHop))
        // Registered first, so the abandon provably wakes the parked worker before its hop.
        guard await f.reach("registered release before-hop \(label)") else { return }
        await a.send(path == "cancel" ? .cancel(label) : .end(label))
        guard await f.reach("before-hop \(label) released=false cancelled=true"),
              await f.reach("act entered \(label) cancelled=true") else { return }
        let outcome = path == "cancel" ? "acted cancelled=true" : "refusedStale cancelled=true"
        await finish(path == "cancel" ? "b-cancel-before-hop" : "b-end-before-hop", a, f, last: "late \(label) \(outcome)",
                     expected: ["abandoned \(label) \(path == "cancel" ? "cancelled" : "keyEnded")", "late \(label) \(outcome)"])
    }

    @Test("(b) A worker cancelled while parked inside act (the hold's position) still returns its input, read after the park", arguments: ["cancel", "end"])
    func cancelledInsideAct(path: String) async {
        let label = path == "cancel" ? "b3" : "b4"
        let f = Fixture()
        let a = P13Actor(fixture: f)
        await a.send(.start(label))
        await a.send(.file(label, park: .insideAct))
        guard await f.reach("registered release inside \(label)") else { return }
        await a.send(path == "cancel" ? .cancel(label) : .end(label))
        guard await f.reach("inside \(label) released=false") else { return }
        let outcome = path == "cancel" ? "acted cancelled=true" : "refusedStale cancelled=true"
        await finish(path == "cancel" ? "b-cancel-inside-act" : "b-end-inside-act", a, f, last: "late \(label) \(outcome)",
                     expected: ["abandoned \(label) \(path == "cancel" ? "cancelled" : "keyEnded")", "late \(label) \(outcome)"])
    }

    @Test("Control: an unabandoned request's act is current and completes through handle")
    func control() async {
        let f = Fixture()
        let a = P13Actor(fixture: f)
        await a.send(.start("c"))
        await a.send(.file("c", park: .none))
        await finish("control", a, f, last: "completed c acted cancelled=false",
                     expected: ["completed c acted cancelled=false"])
    }
}
