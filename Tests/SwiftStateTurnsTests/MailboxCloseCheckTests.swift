// #1093: a post that a running span will take schedules no wake; the span's closing check wakes
// for mail left (plan `Notes/plans/2026-12-05-mailbox-scheduled-state.md`, rev 1.4).

import Foundation
import SwiftStateTurns
import Testing

#if DEBUG
// The seams these set are called in debug builds only, so the helpers exist only there: a
// release-built test can't call them and silently get no hold (#1112 r2).
extension MailboxActor {
    /// Holds every edge wake at its job start, after its count: each opens "edge #n", then
    /// waits for "edge go". Debug builds only call the seam.
    func holdEdgeWakes() {
        let fixture = self.fixture
        core.hooks.onEdgeWakeHoldForTesting = {
            fixture.openCounted("edge")
            return { await fixture.wait("edge go") }
        }
    }

    /// Runs `body` once, at the next segment's pre-close seam (after its last check, before its
    /// closing check). Debug builds only call the seam.
    func atNextClose(_ body: @escaping @Sendable () -> Void) {
        let once = OneShot()
        once.set(body)
        core.hooks.onBeforeCloseCheckForTesting = { once.take()?() }
    }
}
#endif

@Suite("Turn core: a post the running span will take needs no wake (#1093)", .timeLimit(.minutes(1)))
struct MailboxCloseCheckTests {
    #if DEBUG
    // Debug only: the edge wake's hold is a debug-only seam, so in a release build nothing holds
    // the seed and its wake races the remainder wakes.

    /// The chain's first mail is posted by the send's flush, before the segment's first removal,
    /// so it makes the one edge wake (the seed, plan §3.1). Held, it can't race the remainder
    /// wakes; every other mail is taken by a segment of 8: the send's, then one remainder wake
    /// per spent budget.
    @Test("A self-posting chain makes one edge wake, its seed, and one remainder wake per spent budget", arguments: [64, 65])
    func selfPostingChainCounts(n: Int) async throws {
        let a = await MailboxActor.started(mailboxCapacity: 8)
        await a.holdEdgeWakes()
        await a.send(.script([.postChain("c", from: 1, through: n)]))
        await a.fixture.reach("flushed end c")
        // The seed's task starts off the actor: its arrival is reached, not assumed.
        await a.fixture.reach("edge #1")
        let starts = await a.ownJobStarts
        // Counted where `post` schedules them, so a wake that hasn't started yet counts too.
        #expect(a.mailbox?.edgeWakesOwnedForTesting == 1, "a self-post made its own wake")
        // And at job start: a wake `post` started without `append` granting it.
        #expect(starts.edgeWakes == 1, "an edge wake started that no append granted")
        #expect(starts.remainderWakes == (n + 7) / 8 - 1)
        #expect(await a.stats.emptyMailboxWakes == 0)
        // The seed's wake then finds the mailbox empty.
        a.fixture.open("edge go")
        await a.fixture.reach("wake #\((n + 7) / 8)")
        #expect(await a.stats.emptyMailboxWakes == 1)
        #expect(a.mailbox?.edgeWakesOwnedForTesting == 1)
        #expect(await a.ownJobStarts.edgeWakes == 1)
    }

    /// Test (a): a post after the segment's last check and before its close, with budget left. The
    /// post sees the span checking and schedules nothing; the close must find the mail and wake
    /// for it. The seed is held, so no other wake can take the mail.
    @Test("A post between the segment's last check and its close is woken for by the close, budget unspent")
    func postBeforeTheClose() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 8)
        await a.holdEdgeWakes()
        await a.atNextClose { [a] in _ = a.post(MailNote("M2", then: [.note("M2 stepped")])) }
        await a.send(.script([.postChain("c", from: 1, through: 1)]))
        await a.fixture.reach("flushed M2 stepped")
        // The seed arrived and is held short of its entry ("edge go" is closed), so it took no mail.
        await a.fixture.reach("edge #1")
        let starts = await a.ownJobStarts
        #expect(starts.remainderWakes == 1, "M2 stepped without the close's wake")
        #expect(a.mailbox?.edgeWakesOwnedForTesting == 1, "M2 made a wake of its own: its post didn't see the span checking")
        #expect(starts.edgeWakes == 1, "an edge wake started that no append granted")
        #expect(!a.fixture.isOpen("wake #2"), "the seed's wake ran first")
        a.fixture.open("edge go")
        await a.fixture.reach("wake #2")
    }
    #endif

    /// Test (b): a post held before its append while a span that removed mail closes. It then
    /// finds no span checking, and schedules its own wake.
    @Test("A post held before its append while a span closes schedules its own wake")
    func postAfterTheClose() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 8)
        let late = Task {
            await a.postForTesting(MailNote("B", then: [.note("B stepped")]), beforeAppend: { await a.fixture.wait("append go") })
        }
        // A span that removes mail (`c1`) and closes.
        await a.send(.script([.postChain("c", from: 1, through: 1)]))
        await a.fixture.reach("flushed end c")
        // The seed's wake (for `c1`, which the span took) runs and finds the mailbox empty, so only
        // B's own wake can take B. "wake #1" opens at the top of that entry: the hop below lets it
        // finish before B appends.
        await a.fixture.reach("wake #1")
        #expect(await a.stats.emptyMailboxWakes == 1, "the seed's wake took mail")
        a.fixture.open("append go")
        #expect(await late.value)
        await a.fixture.reach("flushed B stepped")
        #expect(await a.ownJobStarts.edgeWakes == 2, "B stepped without a wake of its own")
        #expect(a.mailbox?.checkingForTesting == false)
    }

    /// Test (e): a replay never removes physical mail, so its epilogue keeps the spent-budget test.
    /// A replayed flush that posts physical mail starts no remainder wake, and the record is
    /// consumed whole.
    @Test("A replay of a self-posting chain starts no remainder wake and consumes its record")
    func replayStartsNoRemainderWake() async throws {
        let live = await MailboxActor.started(mailboxCapacity: 8)
        await live.send(.script([.postChain("c", from: 1, through: 20)]))
        await live.fixture.reach("flushed end c")
        _ = await live.log
        let record = live.records.entries
        #expect(record.count == 20)
        let replay = await MailboxActor.started(mailboxCapacity: 8, replay: record)
        // Counted where the epilogue schedules it, not when its task starts.
        await replay.holdRemainderWakes()
        await replay.send(.script([.postChain("c", from: 1, through: 20)]))
        await replay.finishReplay()
        let liveLog = await live.log
        #expect(await replay.log == liveLog)
        #expect(replay.records.diverged.isEmpty, "\(replay.records.diverged)")
        #expect(!replay.fixture.isOpen("remainder #1"), "a replay segment scheduled a wake for physical mail")
    }
}
