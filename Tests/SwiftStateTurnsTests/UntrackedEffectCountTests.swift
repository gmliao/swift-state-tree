import Foundation
import SwiftStateTurns
import Testing

// `TurnWork.effects` (#1136): untracked effects (`turn.run`) in flight, counted from the step that
// calls `run` to the worker's return. A test's settle needs it before it asserts: a machine that
// runs its work through `run` (the keeper's resolvers and action jobs) is otherwise read as quiet
// while a worker is still out.

@Suite("TurnWork.effects counts untracked effects in flight (#1136)", .timeLimit(.minutes(1)))
struct UntrackedEffectCountTests {
    /// Starts the `n`-th waiter on `.effects` and returns once it is registered in the core, so
    /// what the test does next can't run ahead of it. Nil: it never registered, and its task is
    /// cancelled. A caller cancels the returned task on every exit (a defer).
    private func waiter<A: CountingActor>(_ a: A, _ n: Int = 1) async -> Task<Bool, Never>? {
        let task = Task { await a.quiet() }
        guard await a.fixture.reach("registered #\(n)") else {
            task.cancel()
            return nil
        }
        return task
    }

    private func counted<A: CountingActor>(_ type: A.Type) async {
        let f = Fixture()
        let a = A(fixture: f)
        await a.go(.start("k"))
        await a.go(.run("a", returns: true, chain: false))
        await a.go(.run("b", returns: false, chain: false))
        // From the step that called `run`: each step's `flush` runs before its effect is launched,
        // and already reads it.
        #expect(await a.flushedCounts() == [1, 2])
        #expect(await a.effects() == 2)
        #expect(await a.requests() == 0, "an untracked effect is no request")
        #expect(await a.requestsAndFollowUps() == 0, "an untracked effect is no request, follow-up or timer")
        #expect(await a.quietByDefault(), "the default kinds don't wait for it")
        // Registered before the release, so the waiters' numbers don't depend on the scheduler.
        let lowered = Task { await a.quiet(atMost: 1) }
        guard await f.reach("registered #1") else { return }
        f.open("release a")
        // Answered at the end of the segment that stepped a's result.
        guard await firstOrBound(lowered) == .success(true) else {
            Issue.record("a's return never lowered the count")
            return
        }
        // b is still out, and a's own step no longer counted a.
        #expect(await a.lines() == ["done a at 1"])
        #expect(await a.effects() == 1)
        guard let quiet = await waiter(a, 2) else { return }
        defer { quiet.cancel() }
        guard await f.reach("entered b") else { return }
        #expect(await a.waiters() == 1, "the waiter was answered with b still out")
        // b returns no input: nothing steps, and the waiter is still settled.
        f.open("release b")
        guard let reached = await firstOrBound(quiet) else { return }
        #expect(reached == .success(true))
        #expect(await a.effects() == 0)
        #expect(await a.waiters() == 0)
    }

    @Test("counted from the run call to the worker's return, with or without a result")
    func countedWithoutMailbox() async { await counted(CountActor.self) }

    @Test("counted the same on a machine with a mailbox, where a nil result runs no segment")
    func countedWithMailbox() async { await counted(MailCountActor.self) }

    /// `beforeRelease` returns the lines it expects ahead of a's (a mail's, in the mail case).
    private func chained<A: CountingActor>(_ type: A.Type, beforeRelease: (A) async -> [String] = { _ in [] }) async {
        let f = Fixture()
        let a = A(fixture: f)
        // On every exit: whatever a helper task waits on is opened, so none stays parked.
        defer { f.open("release a"); f.open("release a2"); f.open("wake") }
        await a.go(.run("a", returns: true, chain: true))
        guard let quiet = await waiter(a) else { return }
        defer { quiet.cancel() }
        guard await f.reach("entered a") else { return }
        let ahead = await beforeRelease(a)
        // a's result steps and runs a2 in that step: a waiter sees the count go 1 → 1, never 0.
        // Inside that step a is no longer counted: 0 before its own run, 1 after.
        f.open("release a")
        guard await f.reach("entered a2") else { return }
        #expect(await a.lines() == ahead + ["done a at 0", "chained a2 at 1"])
        #expect(await a.effects() == 1)
        #expect(await a.waiters() == 1, "the waiter saw a gap between a's return and a2's run")
        f.open("release a2")
        f.open("wake")
        guard let reached = await firstOrBound(quiet) else { return }
        #expect(reached == .success(true))
        #expect(await a.waiters() == 0)
    }

    @Test("a result whose step runs the next effect shows a waiter no gap")
    func chainedWithoutMailbox() async { await chained(CountActor.self) }

    @Test("a result whose step runs the next effect shows a waiter no gap, with a mailbox")
    func chainedWithMailbox() async { await chained(MailCountActor.self) }

    /// The entry of a's return takes the mailbox first, and that mail's segment checks the
    /// waiters at its end, before a's result has stepped: a is still counted there.
    @Test("mail waiting when the worker returns shows a waiter no gap either")
    func chainedWithMailWaiting() async {
        await chained(MailCountActor.self) { a in
            // The mail is in the mailbox and its own wake is held back, so the entry of a's
            // return is what takes it.
            let f = a.fixture
            Task { _ = await a.postForTesting("m", afterAppend: { f.open("posted"); await f.wait("wake") }) }
            _ = await f.reach("posted")
            return ["mail m"]
        }
    }

    @Test("a keyed read counts none: an untracked effect has no key")
    func keyedReadCountsNone() async {
        let f = Fixture()
        let a = CountActor(fixture: f)
        await a.go(.start("k"))
        await a.go(.run("a", returns: false, chain: false))
        #expect(await a.effects() == 1)
        #expect(await a.effects(of: "k") == 0)
        f.open("release a")
    }

    @Test("a step reads the count, its own run included")
    func readInsideAStep() async {
        let f = Fixture()
        let a = CountActor(fixture: f)
        await a.go(.read(running: nil))
        await a.go(.read(running: "a"))
        await a.go(.read(running: nil))
        #expect(await a.lines() == ["count 0", "count 1", "count 1"])
        guard await f.reach("entered a") else { return }
        let lowered = Task { await a.quiet() }
        guard await f.reach("registered #1") else { return }
        f.open("release a")
        #expect(await firstOrBound(lowered) == .success(true))
        await a.go(.read(running: nil))
        #expect(await a.lines().last == "count 0")
    }

    private func tracked<A: CountingActor>(_ type: A.Type) async {
        let f = Fixture()
        let a = A(fixture: f)
        await a.go(.start("k"))
        await a.go(.run("a", returns: false, chain: false))
        await a.go(.request("r", returns: true))
        #expect(await a.effects() == 1)
        #expect(await a.requests() == 1)
        f.open("release r")
        guard await bounded({ await a.requestsQuiet() }) else {
            Issue.record("r never completed")
            return
        }
        #expect(await a.lines() == ["done r at 1"])
        #expect(await a.effects() == 1, "a tracked request's return lowered the untracked count")
        f.open("release a")
    }

    @Test("a tracked request's completion leaves the count alone")
    func trackedWithoutMailbox() async { await tracked(CountActor.self) }

    @Test("a tracked request's completion leaves the count alone, with a mailbox")
    func trackedWithMailbox() async { await tracked(MailCountActor.self) }

    /// On a machine with a mailbox, a closed request's late nil is no entry either: it comes
    /// through the same path as an untracked effect's nil, with an id.
    @Test("a closed tracked request's worker that returns nothing leaves the count alone, with a mailbox")
    func closedTrackedNilReturn() async {
        let f = Fixture()
        let a = MailCountActor(fixture: f)
        defer { f.open("release a"); f.open("release r") }
        await a.go(.start("k"))
        await a.go(.run("a", returns: false, chain: false))
        await a.go(.request("r", returns: false))
        guard await f.reach("entered a"), await f.reach("entered r") else { return }
        // Closes r; a is untracked, still out and still counted.
        await a.go(.endAll)
        #expect(await a.requests() == 0)
        f.open("release r")
        guard await f.reach("idle completion #1") else { return }
        #expect(await a.effects() == 1, "a tracked request's late nil lowered the untracked count")
    }

    #if DEBUG
    /// Without a mailbox a nil return is an entry, and its segment releases what a capped batch
    /// left parked before the waiters are checked. A check of the waiters at the return itself
    /// would read 0 between a's return and the run of the input already due.
    @Test("a nil return ahead of a capped batch's continuation shows a waiter no gap")
    func nilReturnBeforeTheContinuation() async {
        let f = Fixture()
        let a = CountActor(fixture: f, maxReleasesPerBatch: 1)
        defer { for gate in ["release a", "release h", "release p2", "continuation go"] { f.open(gate) } }
        await a.holdContinuations()
        await a.go(.start("k"))
        await a.go(.run("a", returns: false, chain: false))
        await a.go(.hold("h"))
        await a.go(.parked("p1", runs: false))
        await a.go(.parked("p2", runs: true))
        guard let quiet = await waiter(a) else { return }
        defer { quiet.cancel() }
        guard await f.reach("entered a"), await f.reach("entered h") else { return }
        // h's return releases the hold: its segment releases p1 and leaves p2 at the cap, for the
        // continuation job, which is held at its start.
        f.open("release h")
        guard await f.reach("continuation #1") else { return }
        #expect(await a.lines() == ["parked p1"])
        // a returns nothing before the continuation runs. Its entry's segment releases p2, whose
        // step runs the next effect: the count goes 1 → 1 for the waiter.
        f.open("release a")
        guard await f.reach("entered p2") else { return }
        #expect(await a.lines() == ["parked p1", "parked p2"])
        #expect(await a.effects() == 1)
        #expect(await a.waiters() == 1, "the waiter saw a gap between a's return and p2's run")
        f.open("continuation go")
        f.open("release p2")
        guard let reached = await firstOrBound(quiet) else { return }
        #expect(reached == .success(true))
        #expect(await a.waiters() == 0)
    }
    #endif

    private func ended<A: CountingActor>(_ type: A.Type, returns: Bool) async {
        let f = Fixture()
        let a = A(fixture: f)
        await a.go(.run("a", returns: returns, chain: false))
        guard await f.reach("entered a") else { return }
        await a.go(.endAll)
        // `endAll` doesn't cancel an untracked worker: it is still out, and still counted.
        #expect(await a.effects() == 1)
        guard let quiet = await waiter(a) else { return }
        defer { quiet.cancel() }
        #expect(await a.waiters() == 1)
        f.open("release a")
        guard let reached = await firstOrBound(quiet) else { return }
        #expect(reached == .success(true))
        #expect(await a.effects() == 0)
    }

    @Test("after endAll a waiter returns when the worker still out returns", arguments: [false, true])
    func endedWithoutMailbox(returns: Bool) async { await ended(CountActor.self, returns: returns) }

    @Test("after endAll a waiter returns when the worker still out returns, with a mailbox", arguments: [false, true])
    func endedWithMailbox(returns: Bool) async { await ended(MailCountActor.self, returns: returns) }
}
