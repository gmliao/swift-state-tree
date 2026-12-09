// The actor for the timer and wait-timeout benches; the machine is in TimerBenchMachine.swift.

import SwiftStateTurns

/// A clock whose sleep returns at once for an instant that has passed, and otherwise only when
/// its task is cancelled: a deadline armed for now fires, and no other one passes.
struct DueClock: TurnClock {
    var now: TurnInstant { TurnInstant(ContinuousClock.now) }

    func sleep(until instant: TurnInstant) async {
        if instant <= now { return }
        let gate = CancelGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { gate.wait($0) }
        } onCancel: {
            gate.cancel()
        }
    }
}

actor TimerBenchActor: TurnActor {
    let core = TurnCore(TimerBenchMachine(fired: 0, far: 0), queueLimit: 1 << 20, maxReleasesPerBatch: 1 << 20, clock: DueClock())

    @concurrent nonisolated func perform(_ effect: Never) async -> TimerBenchMachine.Input? {}

    func flush(_ outputs: consuming [Never]) {}

    func setUp() { send(.setup) }

    /// `timer-rearm`: `n` replacements of one key's timer at the same instant, in one actor
    /// job. Each leaves a stale heap entry; the heap is compacted as they pile up.
    func rearm(_ n: Int) -> Int {
        for _ in 0 ..< n { send(.rearm) }
        return core.read { $0.fired }
    }

    /// `sleeper-rearm`: `n` replacements, each a nanosecond earlier than the last, in one actor
    /// job. Each moves the earliest deadline, so each starts a new sleeper.
    func rearmEarlier(_ n: Int) -> Int {
        for _ in 0 ..< n { send(.rearmEarlier) }
        return core.read { $0.fired }
    }

    /// `timer-fire`: a timer armed for now, then the wait until the sleeper's wake has stepped it.
    func armAndFire() async -> Int {
        send(.armDue)
        await waitForQuiescence(.timers)
        return core.read { $0.fired }
    }

    /// `wait-timeout`: a call that waits on the barrier with a timeout due at once, answered
    /// by the timeout's step.
    func waitAndTimeOut() async -> Int {
        (try? await sendAndWait(.waitDue, cancellation: .ignoresCancel)) ?? 1
    }

    /// `wait-released`: `n` calls, each of which releases whoever waits and then waits
    /// itself with a timeout an hour away; a last release answers the one left. Per call: one
    /// wait registered with its timer, and one released with its timer's heap entry left stale.
    /// The calls run as a task group: their order doesn't matter, each step does the same work.
    nonisolated func swapWaits(_ n: Int) async -> Int {
        guard n > 0 else { return 0 }
        return await withTaskGroup(of: Int.self) { group in
            for _ in 0 ..< n {
                group.addTask { (try? await self.sendAndWait(.swap, cancellation: .ignoresCancel)) ?? 1 }
            }
            var sink = 0
            for _ in 0 ..< n - 1 { sink &+= await group.next() ?? 0 }
            await self.send(.release)
            sink &+= await group.next() ?? 0
            return sink
        }
    }
}
