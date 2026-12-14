// Probe P1 for the M4 plan (Notes/plans/2026-12-14-m4-debug-freeze-on-core.md, rev 1): the core's key
// timer under the orders the auto-resume timer needs. Copied into
// Tests/SwiftStateTurnsTests/ProbeM4TimerOrders.swift for the run, then removed; the .sh runs it.
// Rows the existing DeadlineTimerTests don't pin: a later replacement (a restart that extends the
// deadline); a replacement, an end or a supersede while the old fire's wake is held after the
// clock woke (the fire "on its way"); and a request under a key that is ended and started again
// (a release and a refreeze): the old worker's result is late, never the new generation's.

import Testing
import SwiftStateTurns

@Suite("Probe M4 P1: the key timer's orders for a restartable auto-resume", .timeLimit(.minutes(1)))
struct ProbeM4TimerOrders {
    @Test("a: a later replacement (the restart) drops the earlier fire; only the later one steps")
    func laterReplacement() async {
        let f = Fixture()
        let a = DeadlineActor(fixture: f)
        await a.send(.arm(1, seconds: 5))
        await f.reach("sleeping deadline 5 #1")
        await a.send(.arm(1, seconds: 9))
        // A marker at 6 (Codex S3 on #1565): once it has stepped, the wake at 5 was handled.
        await a.send(.arm(2, seconds: 6))
        a.clock.release(through: 6)
        _ = await pollWithinTurnHangBound { (await a.log).contains("tick 2 at 6") }
        let at6 = await a.log
        a.clock.release(through: 9)
        _ = await pollWithinTurnHangBound { (await a.log).count == 2 }
        let at9 = await a.log
        print("PROBE m4-p1-a at6=\(at6) at9=\(at9) stale=\(f.count(of: "stale timer"))")
        #expect(at6 == ["tick 2 at 6"])
        #expect(at9 == ["tick 2 at 6", "tick 1 at 9"])
    }

    enum Closer: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case replace, end, supersede
        var testDescription: String { rawValue }
    }

    @Test("b: a replacement, an end or a supersede while the old fire's wake is held after the clock woke: the old fire never steps", arguments: Closer.allCases)
    func closedWhileItsWakeIsHeld(_ closer: Closer) async {
        let f = Fixture()
        let a = DeadlineActor(fixture: f)
        await a.send(.arm(1, seconds: 5))
        // A marker after it: the timer task handles the held wake at 5 before it sleeps for 7.
        await a.send(.arm(2, seconds: 7))
        await f.reach("sleeping deadline 5 #1")
        a.clock.holdAfterWake(5)
        a.clock.release(through: 5)
        await f.reach("woke deadline 5")
        // The wake is held between the clock's return and the core's step: the fire is on its way.
        switch closer {
        case .replace: await a.send(.arm(1, seconds: 3600))
        case .end: await a.send(.end(1))
        case .supersede: await a.send(.supersede(1))
        }
        f.open("resume deadline 5")
        a.clock.release(through: 7)
        let settled = await bounded {
            while !(await a.log).contains("tick 2 at 7") { await Task.yield() }
            return true
        }
        let log = await a.log
        print("PROBE m4-p1-b closer=\(closer.rawValue) log=\(log) settled=\(settled) stale=\(f.count(of: "stale timer")) wakes=\(await a.timer().wakes)")
        #expect(settled)
        // Exactly the marker (Codex S3): no fire of key 1 at any instant.
        #expect(log == ["tick 2 at 7"])
    }

    @Test("c: a request whose key is ended and started again: the old worker's result (tag 1) is late; only the new request's (tag 2) steps")
    func endedAndRestartedKey() async {
        let f = Fixture()
        let a = ProbeM4RequestActor(fixture: f)
        await a.send(.request(tag: 1))
        await a.send(.end)
        await a.send(.request(tag: 2))
        // The new worker first, then the old one, each awaited: one order, distinct payloads
        // (Codex S2 on #1565).
        f.open("work 2")
        let newStepped = await pollWithinTurnHangBound { (await a.log).contains("completed 2") }
        f.open("work 1")
        let oldReturned = await pollWithinTurnHangBound { (await a.log).contains("late 1") }
        let log = await a.log
        print("PROBE m4-p1-c log=\(log) newStepped=\(newStepped) oldReturned=\(oldReturned)")
        #expect(log == ["abandoned keyEnded", "completed 2", "late 1"])
    }
}

/// P1 c's machine: requests under key 1, each tagged; a result names its tag.
@PlainData
@TurnMachine
struct ProbeM4RequestMachine {
    enum Input: Sendable {
        case request(tag: Int)
        case end
        case completed(tag: Int)
    }

    enum Effect: Sendable {
        case work(tag: Int)
    }

    typealias Output = Int
    typealias Key = Int
    typealias Reply = Int

    var log: [String] = []

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<ProbeM4RequestMachine>) {
        switch input {
        case .request(let tag):
            if !turn.isLive(1) { turn.start(1) }
            _ = turn.request(.work(tag: tag), for: 1, deadline: nil)
        case .end:
            turn.end(1)
        case .completed(let tag):
            log.append("completed \(tag)")
        }
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<ProbeM4RequestMachine>) {
        log.append("abandoned \(why)")
    }

    mutating func handleLateResult(_ input: Input, _ turn: inout Turn<ProbeM4RequestMachine>) {
        if case .completed(let tag) = input { log.append("late \(tag)") }
    }
}

actor ProbeM4RequestActor: TurnActor {
    let core: TurnCore<ProbeM4RequestMachine>
    nonisolated let fixture: Fixture

    init(fixture: Fixture) {
        self.fixture = fixture
        core = TurnCore(ProbeM4RequestMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: TestClock(fixture: fixture))
    }

    @concurrent nonisolated func perform(_ effect: ProbeM4RequestMachine.Effect) async -> ProbeM4RequestMachine.Input? {
        switch effect {
        case .work(let tag):
            await fixture.wait("work \(tag)")
            return .completed(tag: tag)
        }
    }

    func flush(_ outputs: consuming [Int]) {}

    var log: [String] { core.read { $0.log } }
}
