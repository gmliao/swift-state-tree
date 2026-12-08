import Foundation
import SwiftStateTurns
import Testing

// `TurnWork.effects` (#1136): untracked effects (`turn.run`) in flight, counted from the step that
// calls `run` to the worker's return. A test's settle needs it before it asserts: a machine that
// runs its work through `run` (the keeper's resolvers and action jobs) is otherwise read as quiet
// while a worker is still out.

@Suite("TurnWork.effects counts untracked effects in flight (#1136)", .timeLimit(.minutes(1)))
struct UntrackedEffectCountTests {
    /// Starts a waiter on `.effects`; it opens "quiet" when it returns.
    private func waiter<A: CountingActor>(_ a: A) -> Task<Bool, Never> {
        Task {
            let reached = await a.quiet()
            a.fixture.open("quiet \(reached)")
            return reached
        }
    }

    private func counted<A: CountingActor>(_ type: A.Type) async {
        let f = Fixture()
        let a = A(fixture: f)
        await a.go(.run("a", returns: true, chain: false))
        await a.go(.run("b", returns: false, chain: false))
        // From the step that called `run`: no wait for the workers to start.
        #expect(await a.effects() == 2)
        #expect(await a.requestsAndFollowUps() == 0, "an untracked effect is no request, follow-up or timer")
        #expect(await a.quietByDefault(), "the default kinds don't wait for it")
        f.open("release a")
        // Checked at the end of the segment that stepped a's result.
        guard await bounded({ await a.quiet(atMost: 1) }) else {
            Issue.record("a's return never lowered the count")
            return
        }
        #expect(await a.lines() == ["done a"])
        #expect(await a.effects() == 1)
        let quiet = waiter(a)
        guard await f.reach("entered b") else { return }
        #expect(!f.isOpen("quiet true"), "the waiter returned with b still out")
        // b returns no input: nothing steps, and the waiter is still settled.
        f.open("release b")
        guard await f.reach("quiet true") else { return }
        #expect(await quiet.value)
        #expect(await a.effects() == 0)
    }

    @Test("counted from the run call to the worker's return, with or without a result")
    func countedWithoutMailbox() async { await counted(CountActor.self) }

    @Test("counted the same on a machine with a mailbox, where a nil result runs no segment")
    func countedWithMailbox() async { await counted(MailCountActor.self) }

    private func chained<A: CountingActor>(_ type: A.Type) async {
        let f = Fixture()
        let a = A(fixture: f)
        await a.go(.run("a", returns: true, chain: true))
        let quiet = waiter(a)
        guard await f.reach("entered a") else { return }
        // a's result steps and runs a2 in that step: the count goes 1 → 1, never 0.
        f.open("release a")
        guard await f.reach("entered a2") else { return }
        #expect(await a.effects() == 1)
        #expect(await a.effects() == 1)
        #expect(!f.isOpen("quiet true"), "the waiter saw a gap between a's return and a2's run")
        f.open("release a2")
        guard await f.reach("quiet true") else { return }
        #expect(await quiet.value)
    }

    @Test("a result whose step runs the next effect shows a waiter no gap")
    func chainedWithoutMailbox() async { await chained(CountActor.self) }

    @Test("a result whose step runs the next effect shows a waiter no gap, with a mailbox")
    func chainedWithMailbox() async { await chained(MailCountActor.self) }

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

    private func ended<A: CountingActor>(_ type: A.Type, returns: Bool) async {
        let f = Fixture()
        let a = A(fixture: f)
        await a.go(.run("a", returns: returns, chain: false))
        guard await f.reach("entered a") else { return }
        await a.go(.endAll)
        // `endAll` doesn't cancel an untracked worker: it is still out, and still counted.
        #expect(await a.effects() == 1)
        let quiet = waiter(a)
        #expect(await a.effects() == 1)
        #expect(!f.isOpen("quiet true"))
        f.open("release a")
        guard await f.reach("quiet true") else { return }
        #expect(await quiet.value)
        #expect(await a.effects() == 0)
    }

    @Test("after endAll a waiter returns when the worker still out returns", arguments: [false, true])
    func endedWithoutMailbox(returns: Bool) async { await ended(CountActor.self, returns: returns) }

    @Test("after endAll a waiter returns when the worker still out returns, with a mailbox", arguments: [false, true])
    func endedWithMailbox(returns: Bool) async { await ended(MailCountActor.self, returns: returns) }
}
