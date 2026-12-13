import Testing
@testable import SwiftStateTurns

/// `KeyedTimers` and its call sites (Review on #1186): what each rewritten line must leave in the
/// table, the staged list and the stale count.
struct KeyedTimersTests {
    @Test("Taking a staged batch drains it, even when its only ticket was cancelled")
    func takeStagedClearsBatch() {
        var timers = KeyedTimers<Int>()
        let ticket = timers.arm(1, at: .seconds(5))
        #expect(timers.cancel(ticket) == 1)
        #expect(timers.takeStaged().map(\.ticket) == [ticket])
        #expect(timers.takeStaged().isEmpty)
    }

    @Test("removeAll drops both the live tickets and the staged ones")
    func removeAllClearsStaging() {
        var timers = KeyedTimers<Int>()
        let ticket = timers.arm(1, at: .seconds(5))
        timers.removeAll()
        #expect(timers.owner(ofRaw: ticket.raw) == nil)
        #expect(timers.takeStaged().isEmpty)
    }

    @Test("Two timers armed in one step for one instant fire in arm order")
    func equalInstantTimersFireInArmOrder() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.onTickArm(1, labels: [4, 3], seconds: [6, 6]))
        await actor.send(.arm(1, seconds: 5))
        actor.clock.release(through: 5)
        await fixture.reach("timer wake #1")
        // The gate opens at the wake's start, and a release moves the clock's `now` at once: read the
        // log first (it queues behind the wake's job) so tick 1 has fired at 5, not 6 (#614).
        let first = await actor.log
        #expect(first == ["tick 1 at 5"], "\(first)")
        actor.clock.release(through: 6)
        await fixture.reach("timer wake #2")
        let log = await actor.log
        #expect(log == ["tick 1 at 5", "tick 4 at 6", "tick 3 at 6"], "\(log)")
    }

    @Test("A machine timer's ticket and a barrier timeout's with the same raw value are told apart by their kind")
    func heapKindsIsolateRawTickets() {
        let core = TurnCore(DeadlineMachine(), queueLimit: 16, maxReleasesPerBatch: 16, clock: SystemTurnClock())
        let instant = TurnInstant.seconds(5)
        let timer = core.rt.keyTimers.arm(5, at: instant)
        let timeout = core.rt.barrierTimers.arm(InputID(raw: 9), at: instant)
        #expect(timer.raw == timeout.raw)
        let machineEntry = DeadlineEntry(instant: instant.nanoseconds, order: 0, ticket: timer.raw, kind: .timer)
        let barrierEntry = DeadlineEntry(instant: instant.nanoseconds, order: 1, ticket: timeout.raw, kind: .barrier)
        let requestEntry = DeadlineEntry(instant: instant.nanoseconds, order: 2, ticket: timer.raw, kind: .request)
        #expect(core.deadlineIsLive(machineEntry))
        #expect(core.deadlineIsLive(barrierEntry))
        #expect(!core.deadlineIsLive(requestEntry))
        core.rt.keyTimers.cancel(timer)
        #expect(!core.deadlineIsLive(machineEntry))
        #expect(core.deadlineIsLive(barrierEntry))
        core.rt.barrierTimers.cancel(timeout)
        #expect(!core.deadlineIsLive(barrierEntry))
    }

    @Test("A fired timer leaves the table: no entry stays per fire")
    func firedTicketLeavesTheTable() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.arm(1, seconds: 5))
        #expect(await actor.keyTimerOwners == 1)
        actor.clock.release(through: 5)
        await fixture.reach("timer wake #1")
        #expect(await actor.log == ["tick 1 at 5"])
        #expect(await actor.keyTimerOwners == 0)
    }

    @Test("A timer armed in the step that ends everything is never armed, and the table is empty")
    func armThenEndAllLeavesNothing() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.armThenTeardown(1, seconds: 5))
        #expect(await actor.keyTimerOwners == 0)
        #expect(await actor.timer().live == 0)
        #expect(await actor.timer().entries == 0)
    }

    @Test("Replacing or dropping an armed machine timer counts its heap entry stale")
    func replacedAndDroppedTimersCountStale() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.arm(1, seconds: 5))
        #expect(await actor.staleDeadlines == 0)
        await actor.send(.arm(1, seconds: 6))
        #expect(await actor.staleDeadlines == 1)
        await actor.send(.end(1))
        #expect(await actor.staleDeadlines == 2)
        #expect(await actor.keyTimerOwners == 0)
    }

    /// F6d n6 (plan `2026-12-13-f6d-loops-on-core-timers.md` §6.1, P2 with P6), one level below the
    /// keeper: key 3 is due in the wake where key 4's fire re-arms it at that same instant, as the
    /// keeper's `.tickRecordTaken` re-arms `.loops` at a sync already due. The re-arm drops the due
    /// fire; the timer fires once, at the next wake, with the clock unmoved: late, never lost, never
    /// twice. The keeper can't force the record's step into the wake its sync is due in (the
    /// record's turn comes back from the host), so the row lives here.
    @Test("F6d n6: a timer re-armed at its own due instant by a fire of the same wake fires once, at the next wake")
    func reArmedInItsDueWakeFiresOnceNextWake() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.send(.onTickArm(4, labels: [3], seconds: [6]))
        await actor.send(.arm(4, seconds: 6))
        await actor.send(.arm(3, seconds: 6))
        // The re-arm's sleep is for an instant already past, so it wakes at once: hold that
        // second wake at 6 before its hop, so the log below is wake #1's alone.
        actor.clock.holdAfterWake(6, skipping: 1)
        actor.clock.release(through: 6)
        await fixture.reach("timer wake #1")
        let first = await actor.log
        #expect(first == ["tick 4 at 6"], "the replaced fire stepped in its old wake: \(first)")
        fixture.open("resume deadline 6")
        await fixture.reach("timer wake #2")
        let second = await actor.log
        #expect(second == ["tick 4 at 6", "tick 3 at 6"], "\(second)")
        // No third wake: the re-armed timer fired once.
        await actor.send(.arm(9, seconds: 100))
        #expect(await actor.log == second)
    }

    @Test("A timer hook can replace another field of the hooks value while it runs")
    func hookCanReplaceAnotherHook() async {
        let fixture = Fixture()
        let actor = DeadlineActor(fixture: fixture)
        await actor.verifyHookWrite(fixture)
        #expect(fixture.trace == ["original wake hook", "replacement hook"])
    }
}

extension DeadlineActor {
    fileprivate var keyTimerOwners: Int { core.rt.keyTimers.owners.count }
    fileprivate var staleDeadlines: Int { core.rt.staleDeadlines }

    fileprivate func verifyHookWrite(_ fixture: Fixture) {
        // Copy the core reference, not the hook or the hooks value.
        let core = self.core
        core.hooks.onTimerWakeForTesting = { [unowned core] superseded in
            fixture.record(superseded ? "wrong wake" : "original wake hook")
            core.hooks.onQuiescenceRegistrationForTesting = { fixture.record("replacement hook") }
        }
        _ = timerWoke(.seconds(0), generation: core.sleeperGeneration, incarnation: core.incarnation)
        core.hooks.onQuiescenceRegistrationForTesting?()
    }
}
