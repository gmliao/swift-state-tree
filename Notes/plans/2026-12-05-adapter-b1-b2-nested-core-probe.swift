// Probe P3 of Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md (#546).
//
// Question: the keeper's turn core calls the adapter's sync phase synchronously from inside
// its step (`KeeperModel+Drivers.swift:161`, `LandKeeper.swift:8036`, through `callOut`), on
// the executor the two share (`TransportAdapter.unownedExecutor` is the keeper's). Once the
// adapter is a `TurnActor` (B1) and its commit is a `query` (B2), that call is a query on one
// core from inside another core's step. Does it work, and in what order?
//   (a) no trap: each core's step guards are its own (`TurnCore.swift:536`, :639-640, :703-705);
//   (b) the inner core's outputs are flushed before `query` returns, so the outer step sees
//       the inner actor's fields already updated (`TurnActor.query`'s doc: "Called outside a
//       batch, what the answer's step produced has left the core when this returns");
//   (c) a request the answer files runs, and its completion comes back to the inner core as an
//       input, after the outer step;
//   (d) a timer the answer arms fires on the inner core's clock.
//
// Run: copy into Tests/SwiftStateTurnsTests/ on a throwaway probe branch, then
//   swift test --filter NestedCoreQueryProbe
// (it uses that target's `Fixture` and `TestClock`). Not part of the repository's tests.

import SwiftStateTurns
import Testing

actor NestedProbeHost {}

@PlainData
struct NestedInnerMachine: TurnMachine {
    var commits: Int = 0

    enum Input: Sendable {
        case done(Int)
        case tick(Int)
    }

    enum Effect: Sendable {
        case work(Int)
    }

    @PlainData
    enum Key: Hashable, Sendable {
        case land
    }

    enum Query: Sendable {
        case commit(Int)
    }

    typealias Answer = Int
    typealias Output = String
    typealias Reply = Int

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        switch input {
        case .done(let n): turn.emit("done \(n)", for: .land)
        case .tick(let n): turn.emit("tick \(n)", for: .land)
        }
    }

    mutating func answer(_ query: Query, _ turn: inout Turn<Self>) -> Int {
        guard case .commit(let n) = query else { return 0 }
        if !turn.isLive(.land) { _ = turn.start(.land) }
        commits += 1
        turn.emit("committed \(n)", for: .land)
        _ = turn.request(.work(n), for: .land)
        turn.timer(at: turn.now + .seconds(1), for: .land, .tick(n))
        return n * 10
    }
}

actor NestedInnerActor: TurnActor {
    let core: TurnCore<NestedInnerMachine>
    nonisolated let fixture: Fixture
    nonisolated let host: NestedProbeHost
    private(set) var flushedCount = 0

    nonisolated var unownedExecutor: UnownedSerialExecutor { host.unownedExecutor }

    init(host: NestedProbeHost, fixture: Fixture, clock: TestClock) {
        self.host = host
        self.fixture = fixture
        self.core = TurnCore(NestedInnerMachine(), queueLimit: 64, maxReleasesPerBatch: 8, clock: clock)
    }

    @concurrent nonisolated func perform(_ effect: NestedInnerMachine.Effect) async -> NestedInnerMachine.Input? {
        guard case .work(let n) = effect else { return nil }
        fixture.record("inner perform \(n)")
        return .done(n)
    }

    func flush(_ outputs: consuming [String]) {
        for output in outputs {
            flushedCount += 1
            fixture.record("inner flush \(output)")
            fixture.open("inner " + output)
        }
    }
}

struct NestedOuterBehavior: Sendable {
    let callInner: @Sendable (Int) -> String
}

@PlainData
struct NestedOuterMachine: TurnMachine {
    var drives: Int = 0

    enum Input: Sendable {
        case drive(Int)
    }

    enum Effect: Sendable {}

    @PlainData
    enum Key: Hashable, Sendable {
        case room
    }

    typealias Output = String
    typealias Reply = Int
    typealias Behavior = NestedOuterBehavior

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    mutating func handle(_ input: Input, _ turn: inout Turn<Self>) {
        guard case .drive(let n) = input else { return }
        if !turn.isLive(.room) { _ = turn.start(.room) }
        drives += 1
        // The synchronous call out, inside this core's step, as the keeper's sync phase is.
        let seen = turn.behavior.callInner(n)
        turn.emit("outer saw \(seen)", for: .room)
    }
}

actor NestedOuterActor: TurnActor {
    let core: TurnCore<NestedOuterMachine>
    nonisolated let fixture: Fixture
    nonisolated let host: NestedProbeHost

    nonisolated var unownedExecutor: UnownedSerialExecutor { host.unownedExecutor }

    init(host: NestedProbeHost, fixture: Fixture, clock: TestClock, inner: NestedInnerActor) {
        self.host = host
        self.fixture = fixture
        let behavior = NestedOuterBehavior(callInner: { n in
            inner.assumeIsolated { inner in
                let answer = inner.query(.commit(n))
                // (b): the inner flush has run if its count moved inside this call.
                return "answer=\(answer) innerFlushed=\(inner.flushedCount)"
            }
        })
        self.core = TurnCore(machine: NestedOuterMachine(), behavior: behavior, queueLimit: 64, maxReleasesPerBatch: 8, clock: clock)
    }

    @concurrent nonisolated func perform(_ effect: NestedOuterMachine.Effect) async -> NestedOuterMachine.Input? {}

    func flush(_ outputs: consuming [String]) {
        for output in outputs {
            fixture.record("outer flush \(output)")
            fixture.open("outer flushed")
        }
    }
}

@Suite("Probe: a turn core's query from inside another core's step on a shared executor (#546 P3)")
struct NestedCoreQueryProbe {
    @Test("Order of the inner core's flush, request and timer against the outer step")
    func nestedQuery() async {
        let fixture = Fixture()
        let clock = TestClock(fixture: fixture)
        let host = NestedProbeHost()
        let inner = NestedInnerActor(host: host, fixture: fixture, clock: clock)
        let outer = NestedOuterActor(host: host, fixture: fixture, clock: clock, inner: inner)

        await outer.send(.drive(1))
        await fixture.wait("outer flushed")
        await fixture.wait("inner done 1")
        clock.advance(to: 1)
        await fixture.wait("inner tick 1")

        // Printed for the plan's Probes section, then checked.
        print("P3 trace:", fixture.trace)
        #expect(fixture.trace.first == "inner flush committed 1", "(b) the inner flush runs inside the outer step")
        #expect(fixture.trace.contains("outer flush outer saw answer=10 innerFlushed=1"), "(b) the outer step sees the inner flush")
        #expect(fixture.trace.contains("inner perform 1"), "(c) the inner request ran")
        #expect(fixture.trace.contains("inner flush done 1"), "(c) its completion came back as an inner input")
        #expect(fixture.trace.contains("inner flush tick 1"), "(d) the inner timer fired")
    }
}
