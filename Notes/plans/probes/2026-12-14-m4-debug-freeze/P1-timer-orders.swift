// Probe P1 for the M4 plan (Notes/plans/2026-12-14-m4-debug-freeze-on-core.md): the core's key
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
        a.clock.release(through: 5)
        // Nothing to step at 5: the replaced entry is stale.
        let at5 = await a.log
        a.clock.release(through: 9)
        await f.reach("timer wake #1")
        // The wake opens before its step logs: wait for the log.
        _ = await pollWithinTurnHangBound { !(await a.log).isEmpty }
        let at9 = await a.log
        print("PROBE m4-p1-a at5=\(at5) at9=\(at9) stale=\(f.count(of: "stale timer"))")
        #expect(at5.isEmpty)
        #expect(at9 == ["tick 1 at 9"])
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
        #expect(!log.contains("tick 1 at 5"))
    }

    @Test("c: a request whose key is ended and started again: the old worker's result is late (handleLateResult); only the new request's result steps")
    func endedAndRestartedKey() async {
        let f = Fixture()
        let a = DeadlineActor(fixture: f)
        // Both workers wait at "work 1" (not cancellable), so both return once it opens.
        await a.send(.request(1, seconds: nil))
        await a.send(.end(1))
        await a.send(.request(1, seconds: nil))
        f.open("work 1")
        let settled = await pollWithinTurnHangBound {
            let log = await a.log
            return log.contains("completed 1") && log.contains("stale 1")
        }
        let log = await a.log
        print("PROBE m4-p1-c abandoned=\(log.filter { $0.hasPrefix("abandoned 1") }) completed=\(log.filter { $0 == "completed 1" }.count) stale=\(log.filter { $0 == "stale 1" }.count) settled=\(settled)")
        #expect(settled)
        #expect(log.filter { $0 == "completed 1" }.count == 1)
        #expect(log.filter { $0 == "stale 1" }.count == 1)
    }
}
