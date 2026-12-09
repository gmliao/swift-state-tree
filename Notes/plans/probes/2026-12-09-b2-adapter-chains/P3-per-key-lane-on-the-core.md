# P3: the core's per-key hold as a per-session lane

Throwaway, not for merge. The file below was added as `Tests/SwiftStateTurnsTests/ZZLaneProbe.swift` (it uses the test target's `Fixture` and `TestClock`), run with `swift test --skip-build --filter ZZLaneProbeTests`, and deleted right after the run.

The machine's key is `.session(Int)`.
- `.hold(s)` starts the key and files a request holding `.untilWorkerReturns(.session(s), 600 s)`; its worker waits at a fixture gate.
- `.work(s, n)` is `.normal(waitsFor: .session(s))`; `.ctl` is `.control`. `queueLimit` is 2.

The run:
1. Hold session 1 and send two works for it.
2. Send a work for session 2.
3. Send a third work for session 1 and wait for its answer.
4. Send a control input for session 1.
5. Open the worker's gate.

**Result.** Session 1's two works parked and stepped in send order right after the worker's result released the hold; session 2's work stepped at once; the third parked work was refused with `queueFull`; the control input stepped and answered while session 1 was held.

The limit is checked against `rt.parkedCount`, one count for all keys (`TurnActor.swift`, `Runtime.swift`): a backlog on one session can get another session's parked input refused.

## The file

```swift
// THROWAWAY PROBE (B3-prep P3) — local only, never committed.
// Does the core's existing per-key hold work as a per-session lane?

import SwiftStateTurns
import Testing

@PlainData
@TurnMachine
struct LaneProbe {
    enum Input: Sendable {
        case hold(session: Int)        // starts a slow request that holds .session(s)
        case work(session: Int, n: Int) // normal, waits for .session(s)
        case ctl(session: Int, n: Int)  // control
        case done(session: Int)
    }
    enum Effect: Sendable { case slow(session: Int) }
    @TurnKey
    enum Key: Hashable, Sendable { case session(Int) }
    typealias Output = Never
    typealias Reply = Int

    var log: [String] = []

    func inputPolicy(for input: Input) -> InputPolicy<Key> {
        switch input {
        case .work(let s, _): .normal(waitsFor: .session(s), belongsTo: nil)
        case .ctl: .control
        case .hold, .done: .normal(waitsFor: nil, belongsTo: nil)
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<LaneProbe>) {
        switch input {
        case .hold(let s):
            turn.start(.session(s))
            let hold = Hold.untilWorkerReturns(Key.session(s), deadline: .seconds(600))
            let id = turn.request(.slow(session: s), for: .session(s), holding: hold)
            log.append("step hold(\(s)) request=\(id.map { "\($0)" } ?? "nil")")
        case .work(let s, let n):
            log.append("step work(\(s),\(n))")
            if let caller = turn.input { turn.reply(to: caller, .success(n)) }
        case .ctl(let s, let n):
            log.append("step ctl(\(s),\(n))")
            if let caller = turn.input { turn.reply(to: caller, .success(n)) }
        case .done(let s):
            log.append("step done(\(s))")
        }
    }
}

actor LaneProbeActor: TurnActor {
    let core: TurnCore<LaneProbe>
    nonisolated let fixture: Fixture

    init(fixture: Fixture, queueLimit: Int) {
        self.fixture = fixture
        core = TurnCore(LaneProbe(), queueLimit: queueLimit, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: LaneProbe.Effect) async -> LaneProbe.Input? {
        switch effect {
        case .slow(let s):
            fixture.open("at slow\(s)")
            await fixture.wait("slow\(s)")
            return .done(session: s)
        }
    }

    func flush(_ outputs: consuming [Never]) {}
    var log: [String] { core.read { $0.log } }
    var stats: TurnStats { core.stats }
}

@Suite("ZZ lane probe (throwaway)", .timeLimit(.minutes(1)))
struct ZZLaneProbeTests {
    @Test("P3: per-key FIFO behind an untilWorkerReturns hold; other keys pass; queueFull; control")
    func laneProbe() async throws {
        let f = Fixture()
        let a = LaneProbeActor(fixture: f, queueLimit: 2)
        await a.send(.hold(session: 1))
        try #require(await f.reach("at slow1"))
        print("P3 stats after hold: \(await a.stats)")
        await a.send(.work(session: 1, n: 1))
        await a.send(.work(session: 1, n: 2))
        print("P3 log after two parked: \(await a.log)")
        await a.send(.work(session: 2, n: 1))
        print("P3 log after other key: \(await a.log)")
        do {
            let r = try await a.sendAndWait(.work(session: 1, n: 3), cancellation: .cancelsCall)
            print("P3 third parked answered \(r)")
        } catch {
            print("P3 third parked (queueLimit 2) refused: \(error)")
        }
        do {
            let r = try await a.sendAndWait(.ctl(session: 1, n: 9), cancellation: .cancelsCall)
            print("P3 control on held key answered \(r)")
        } catch {
            print("P3 control refused: \(error)")
        }
        print("P3 log before release: \(await a.log)")
        print("P3 stats before release: \(await a.stats)")
        f.open("slow1")
        // The worker's result releases the hold; the parked inputs step after it.
        for _ in 0..<200 {
            if await a.log.count >= 7 { break }
            await Task.yield()
        }
        print("P3 log after release: \(await a.log)")
        print("P3 stats after release: \(await a.stats)")
    }
}
```
